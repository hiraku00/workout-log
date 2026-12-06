import Foundation
import SwiftData

/// dashboard との通信。テストでは差し替える。
protocol SyncTransport {
    func send(_ request: SyncRequestBody) async throws -> SyncResponseBody
}

enum SyncError: LocalizedError {
    case notConfigured
    case http(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured: "接続情報が未設定です"
        case .http(401), .http(403): "認証に失敗しました（トークンの期限切れかもしれません）"
        case .http(413): "一度に送る数が多すぎます"
        case .http(let status): "サーバーがエラーを返しました（\(status)）"
        case .invalidResponse: "サーバーの応答を読めませんでした"
        }
    }
}

struct URLSessionSyncTransport: SyncTransport {
    var credentials: DashboardCredentials
    var session: URLSession = .shared

    func send(_ body: SyncRequestBody) async throws -> SyncResponseBody {
        var request = URLRequest(url: credentials.baseURL.appending(path: "api/workouts/sync"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(credentials.clientId, forHTTPHeaderField: "CF-Access-Client-Id")
        request.setValue(credentials.clientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SyncError.invalidResponse }
        guard http.statusCode == 200 else { throw SyncError.http(http.statusCode) }
        guard let decoded = try? JSONDecoder().decode(SyncResponseBody.self, from: data) else { throw SyncError.invalidResponse }
        return decoded
    }
}

/// 端末の記録と dashboard をそろえる。送る物を選び、20件ずつ送り、返ってきた Web の修正を反映する。
/// 設計は dashboard の docs/workout-log-design.md §5・§6。
@MainActor
final class SyncEngine {
    static let batchSize = 20
    static let maxDeletes = 100
    private static let maxRounds = 50

    let context: ModelContext
    let transport: SyncTransport
    let appInfo: () -> SyncAppInfo
    private var isRunning = false

    init(context: ModelContext, transport: SyncTransport, appInfo: @escaping () -> SyncAppInfo) {
        self.context = context
        self.transport = transport
        self.appInfo = appInfo
    }

    struct Pending {
        var upserts: [(dto: SyncWorkoutDTO, baseRev: Int, hash: String)]
        var deletes: [SyncDeleteDTO]
        var total: Int { upserts.count + deletes.count }
    }

    // MARK: - 状態

    func meta() -> SyncMeta {
        if let existing = try? context.fetch(FetchDescriptor<SyncMeta>()).first { return existing }
        let created = SyncMeta()
        context.insert(created)
        return created
    }

    private func states() -> [UUID: WorkoutSyncState] {
        Dictionary(
            ((try? context.fetch(FetchDescriptor<WorkoutSyncState>())) ?? []).map { ($0.workoutID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
    }

    // MARK: - 送る物を選ぶ

    /// 端末で変わった記録（内容のハッシュが、最後にそろえたときと違う）と、アプリで削除した記録。
    /// 端末に「無い」ことからは削除を推し量らない。削除の操作をして墓標に入っている、かつ一度そろえた記録だけを送る。
    func pending() -> Pending {
        let states = states()
        let workouts = (try? context.fetch(FetchDescriptor<Workout>(sortBy: [SortDescriptor(\.date)]))) ?? []
        var upserts: [(dto: SyncWorkoutDTO, baseRev: Int, hash: String)] = []
        for workout in workouts {
            let state = states[workout.id]
            // まだ一度もそろえていない空のワークアウト（開いただけ）は送らない
            if state == nil && workout.workoutExercises.isEmpty { continue }
            let dto = SyncWorkoutDTO(workout: workout)
            let hash = dto.contentHash
            if let state, state.contentHash == hash { continue }
            upserts.append((dto, state?.baseRev ?? 0, hash))
        }
        let localIDs = Set(workouts.map(\.id))
        let deletes = states.values
            .filter { !localIDs.contains($0.workoutID) && $0.baseRev > 0 && DeletedWorkoutTombstones.contains($0.workoutID) }
            .map { SyncDeleteDTO(id: $0.workoutID.uuidString, baseRev: $0.baseRev) }
        return Pending(upserts: upserts, deletes: Array(deletes.prefix(Self.maxDeletes)))
    }

    // MARK: - 同期

    /// 成功すれば true。失敗の理由は meta().lastError に残す。同時に2つは走らない。
    @discardableResult
    func sync() async -> Bool {
        guard !isRunning else { return false }
        isRunning = true
        defer { isRunning = false }
        let meta = meta()
        meta.lastAttemptAt = .now
        do {
            var rounds = 0
            while rounds < Self.maxRounds {
                rounds += 1
                let pending = pending()
                let batch = Array(pending.upserts.prefix(Self.batchSize))
                let body = SyncRequestBody(
                    cursor: meta.cursor,
                    app: appInfo(),
                    templates: ((try? context.fetch(FetchDescriptor<ExerciseTemplate>())) ?? []).map(SyncTemplateDTO.init(template:)),
                    upserts: batch.map { SyncUpsertDTO(baseRev: $0.baseRev, workout: $0.dto) },
                    deletes: pending.deletes
                )
                let response = try await transport.send(body)
                apply(response, sent: batch, deletes: pending.deletes)
                meta.cursor = response.cursor
                try context.save()
                let moreToSend = pending.upserts.count > Self.batchSize
                if !response.more && !moreToSend { break }
            }
            meta.lastSuccessAt = .now
            meta.lastError = nil
            meta.consecutiveFailures = 0
            try? context.save()
            return true
        } catch {
            meta.lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            meta.consecutiveFailures += 1
            try? context.save()
            return false
        }
    }

    // MARK: - 返ってきた内容の反映

    private func apply(_ response: SyncResponseBody, sent: [(dto: SyncWorkoutDTO, baseRev: Int, hash: String)], deletes: [SyncDeleteDTO]) {
        var states = states()
        let sentHash = Dictionary(sent.compactMap { item in UUID(uuidString: item.dto.id).map { ($0, item.hash) } }, uniquingKeysWith: { first, _ in first })
        let deleteIDs = Set(deletes.compactMap { UUID(uuidString: $0.id) })
        let now = Date.now

        func setState(_ id: UUID, rev: Int, hash: String) {
            if let state = states[id] {
                state.baseRev = rev
                state.contentHash = hash
                state.syncedAt = now
            } else {
                let state = WorkoutSyncState(workoutID: id, baseRev: rev, contentHash: hash, syncedAt: now)
                context.insert(state)
                states[id] = state
            }
        }
        func removeState(_ id: UUID) {
            if let state = states.removeValue(forKey: id) { context.delete(state) }
        }
        func hashOfLocal(_ id: UUID) -> String? {
            RemoteApplier.findWorkout(id, in: context).map { SyncWorkoutDTO(workout: $0).contentHash }
        }

        for item in response.accepted {
            guard let id = UUID(uuidString: item.id) else { continue }
            if deleteIDs.contains(id) {
                removeState(id)
            } else if let hash = sentHash[id] {
                setState(id, rev: item.rev, hash: hash)
            }
        }

        // ぶつかった: Web の内容を残す（アプリの内容は dashboard の控えにある）
        for conflict in response.conflicts {
            guard let id = UUID(uuidString: conflict.id) else { continue }
            if conflict.deleted || conflict.workout == nil {
                RemoteApplier.delete(workoutID: id, in: context)
                DeletedWorkoutTombstones.record(id)
                removeState(id)
                continue
            }
            if let dto = conflict.workout, RemoteApplier.apply(dto, in: context) != nil {
                DeletedWorkoutTombstones.remove(id)
                try? context.save()
                setState(id, rev: conflict.rev, hash: hashOfLocal(id) ?? "")
            }
        }

        // Web で直した分。端末に未送信の変更がある記録と、入力中の記録は触らない（次の同期でぶつかりとして届く）
        for change in response.changes {
            guard let id = UUID(uuidString: change.id), !DeletedWorkoutTombstones.contains(id) else { continue }
            if let local = RemoteApplier.findWorkout(id, in: context) {
                if local.isActive { continue }
                let state = states[id]
                if state == nil || state?.contentHash != SyncWorkoutDTO(workout: local).contentHash { continue }
            }
            if RemoteApplier.apply(change.workout, in: context) != nil {
                try? context.save()
                setState(id, rev: change.rev, hash: hashOfLocal(id) ?? "")
            }
        }

        // Web で消した分。端末からも消し、Mac の自動復元で生き返らないよう墓標に入れる
        for removed in response.deleted {
            guard let id = UUID(uuidString: removed.id) else { continue }
            if let local = RemoteApplier.findWorkout(id, in: context), local.isActive { continue }
            RemoteApplier.delete(workoutID: id, in: context)
            DeletedWorkoutTombstones.record(id)
            removeState(id)
        }
    }
}
