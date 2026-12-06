import SwiftData
import XCTest
@testable import WorkoutLog

@MainActor
final class DashboardSyncTests: XCTestCase {
    private var context: ModelContext!
    private var cleanup: [UUID] = []

    override func setUpWithError() throws {
        let container = try ModelContainer(
            for: Workout.self, WorkoutExercise.self, ExerciseSet.self, ExerciseTemplate.self, WorkoutSyncState.self, SyncMeta.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = ModelContext(container)
    }

    override func tearDown() {
        // 墓標は端末の UserDefaults にある。テストで足した分を残さない
        let key = "deletedWorkoutIDs"
        let ids = (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { id in !cleanup.contains { $0.uuidString == id } }
        UserDefaults.standard.set(ids, forKey: key)
    }

    // MARK: - 道具

    private final class FakeTransport: SyncTransport {
        var requests: [SyncRequestBody] = []
        var respond: (SyncRequestBody) -> SyncResponseBody = { request in
            // 既定: 送られた記録をすべて受け入れて rev 1 を返す
            SyncResponseBody(accepted: request.upserts.map { .init(id: $0.workout.id.lowercased(), rev: $0.baseRev + 1) }, conflicts: [], changes: [], deleted: [], cursor: 10, more: false)
        }
        func send(_ request: SyncRequestBody) async throws -> SyncResponseBody {
            requests.append(request)
            return respond(request)
        }
    }

    private func makeEngine(_ transport: SyncTransport) -> SyncEngine {
        SyncEngine(context: context, transport: transport, appInfo: { SyncAppInfo(version: "t", weightUnit: "kg", oneRMFormula: "epley") })
    }

    @discardableResult
    private func makeWorkout(day: Date = .now, weight: Double = 40, bodyweight: Bool = false) -> Workout {
        let workout = Workout(date: Calendar.current.startOfDay(for: day))
        context.insert(workout)
        let exercise = WorkoutExercise(order: 0)
        exercise.workout = workout
        context.insert(exercise)
        let set = ExerciseSet(order: 0, weight: bodyweight ? ExerciseSet.bodyweightValue : weight, reps: 10)
        set.workoutExercise = exercise
        set.setCompleted(true, at: day)
        context.insert(set)
        cleanup.append(workout.id)
        return workout
    }

    // MARK: - DTO

    func testDTOMapsBodyweightToNilAndKeepsDay() {
        let workout = makeWorkout(bodyweight: true)
        let dto = SyncWorkoutDTO(workout: workout)
        XCTAssertEqual(dto.exercises[0].sets[0].weightKg, nil)
        XCTAssertTrue(dto.exercises[0].sets[0].bodyweight)
        XCTAssertEqual(dto.day, SyncDay.string(from: workout.date))
        XCTAssertEqual(SyncDay.date(from: dto.day), workout.date)
    }

    func testContentHashIgnoresIDCaseAndChangesWithContent() {
        let workout = makeWorkout()
        var dto = SyncWorkoutDTO(workout: workout)
        let hash = dto.contentHash
        dto.id = dto.id.lowercased()
        XCTAssertEqual(dto.contentHash, hash)
        workout.sortedExercises[0].sortedSets[0].reps = 11
        XCTAssertNotEqual(SyncWorkoutDTO(workout: workout).contentHash, hash)
    }

    func testDatesParseWithAndWithoutFractionalSeconds() {
        XCTAssertNotNil(SyncDate.date(from: "2026-12-05T11:00:00.000Z"))
        XCTAssertNotNil(SyncDate.date(from: "2026-12-05T11:00:00Z"))
        XCTAssertNil(SyncDate.date(from: "x"))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(SyncDate.date(from: SyncDate.string(from: date))?.timeIntervalSince1970 ?? 0, date.timeIntervalSince1970, accuracy: 0.001)
    }

    // MARK: - 送る物

    func testOnlyChangedWorkoutsAreSentAndEmptyOnesAreNot() async {
        let workout = makeWorkout()
        context.insert(Workout(date: .now.addingTimeInterval(-86_400 * 3)))   // 種目が無い
        let transport = FakeTransport()
        let engine = makeEngine(transport)
        XCTAssertEqual(engine.pending().upserts.count, 1)

        let ok = await engine.sync()
        XCTAssertTrue(ok)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests[0].upserts[0].baseRev, 0)
        XCTAssertEqual(engine.pending().total, 0)

        _ = await engine.sync()   // 変わっていないので、送る物は無い
        XCTAssertEqual(transport.requests[1].upserts.count, 0)

        workout.sortedExercises[0].sortedSets[0].reps = 12
        XCTAssertEqual(engine.pending().upserts.first?.baseRev, 1)
    }

    func testBatchesOfTwentyAreSentOneAfterAnother() async {
        for offset in 0..<25 { makeWorkout(day: .now.addingTimeInterval(-86_400 * Double(offset))) }
        let transport = FakeTransport()
        let ok = await makeEngine(transport).sync()
        XCTAssertTrue(ok)
        XCTAssertEqual(transport.requests.map(\.upserts.count), [20, 5])
        XCTAssertEqual(try? context.fetch(FetchDescriptor<WorkoutSyncState>()).count, 25)
    }

    func testCursorIsKeptAndTemplatesAreSent() async {
        context.insert(ExerciseTemplate(name: "ベンチ", category: "胸", muscleGroup: "大胸筋"))
        let transport = FakeTransport()
        let engine = makeEngine(transport)
        _ = await engine.sync()
        XCTAssertEqual(transport.requests[0].templates.map(\.name), ["ベンチ"])
        XCTAssertEqual(engine.meta().cursor, 10)
        _ = await engine.sync()
        XCTAssertEqual(transport.requests[1].cursor, 10)
    }

    func testFailureIsRecordedAndNothingIsMarkedSynced() async {
        makeWorkout()
        struct Down: SyncTransport { func send(_ request: SyncRequestBody) async throws -> SyncResponseBody { throw SyncError.http(503) } }
        let engine = makeEngine(Down())
        let ok = await engine.sync()
        XCTAssertFalse(ok)
        XCTAssertNotNil(engine.meta().lastError)
        XCTAssertEqual(engine.meta().consecutiveFailures, 1)
        XCTAssertEqual(engine.pending().upserts.count, 1)
    }

    // MARK: - 受け取る

    func testConflictKeepsTheWebContentAndLiftsTheTombstone() async {
        let workout = makeWorkout(weight: 40)
        let transport = FakeTransport()
        let engine = makeEngine(transport)
        _ = await engine.sync()

        var server = SyncWorkoutDTO(workout: workout)
        server.exercises[0].sets[0].weightKg = 70
        server.name = "Webで直した"
        workout.sortedExercises[0].sortedSets[0].weight = 45
        DeletedWorkoutTombstones.record(workout.id)
        transport.respond = { _ in SyncResponseBody(accepted: [], conflicts: [.init(id: server.id, rev: 5, workout: server, deleted: false)], changes: [], deleted: [], cursor: 11, more: false) }
        _ = await engine.sync()

        XCTAssertEqual(workout.name, "Webで直した")
        XCTAssertEqual(workout.sortedExercises[0].sortedSets[0].weight, 70)
        XCTAssertFalse(DeletedWorkoutTombstones.contains(workout.id))
        XCTAssertEqual(engine.pending().total, 0)
    }

    func testWebChangesCreateOrReplaceButNotOverUnsentLocalEdits() async {
        let local = makeWorkout(weight: 40)
        let transport = FakeTransport()
        let engine = makeEngine(transport)
        _ = await engine.sync()

        // 端末で直したがまだ送っていない記録には、Web の内容を重ねない
        var forLocal = SyncWorkoutDTO(workout: local)
        forLocal.name = "Web"
        local.sortedExercises[0].sortedSets[0].reps = 99
        // サーバーにしか無い記録は作る
        let remoteID = UUID()
        var remote = SyncWorkoutDTO(workout: local)
        remote.id = remoteID.uuidString
        remote.exercises[0].id = UUID().uuidString
        remote.exercises[0].sets[0].id = UUID().uuidString
        remote.day = "2026-01-02"
        cleanup.append(remoteID)
        transport.respond = { _ in SyncResponseBody(accepted: [], conflicts: [], changes: [.init(id: forLocal.id, rev: 2, workout: forLocal), .init(id: remote.id, rev: 1, workout: remote)], deleted: [], cursor: 12, more: false) }
        _ = await engine.sync()

        XCTAssertEqual(local.name, "")
        XCTAssertEqual(local.sortedExercises[0].sortedSets[0].reps, 99)
        let created = RemoteApplier.findWorkout(remoteID, in: context)
        XCTAssertEqual(created?.date, SyncDay.date(from: "2026-01-02"))
        XCTAssertEqual(created?.sortedExercises.first?.sortedSets.count, 1)
    }

    func testWebDeleteRemovesTheWorkoutAndRemembersIt() async {
        let workout = makeWorkout()
        let id = workout.id
        let transport = FakeTransport()
        let engine = makeEngine(transport)
        _ = await engine.sync()
        transport.respond = { _ in SyncResponseBody(accepted: [], conflicts: [], changes: [], deleted: [.init(id: id.uuidString.lowercased(), rev: 3)], cursor: 13, more: false) }
        _ = await engine.sync()
        XCTAssertNil(RemoteApplier.findWorkout(id, in: context))
        XCTAssertTrue(DeletedWorkoutTombstones.contains(id))
        XCTAssertEqual(try? context.fetch(FetchDescriptor<WorkoutSyncState>()).count, 0)
    }

    func testWebChangeToAnActiveWorkoutIsLeftAlone() async {
        let workout = makeWorkout()
        let engine = makeEngine(FakeTransport())
        _ = await engine.sync()
        workout.isActive = true
        var dto = SyncWorkoutDTO(workout: workout)
        dto.name = "Web"
        dto.isActive = false
        let transport = FakeTransport()
        transport.respond = { _ in SyncResponseBody(accepted: [], conflicts: [], changes: [.init(id: dto.id, rev: 2, workout: dto)], deleted: [.init(id: dto.id, rev: 3)], cursor: 14, more: false) }
        _ = await makeEngine(transport).sync()
        XCTAssertNotNil(RemoteApplier.findWorkout(workout.id, in: context))
        XCTAssertEqual(workout.name, "")
    }

    // MARK: - 削除

    func testOnlyTombstonedAndSyncedWorkoutsAreSentAsDeletes() async {
        let synced = makeWorkout()
        let neverSynced = UUID()
        cleanup.append(neverSynced)
        let transport = FakeTransport()
        let engine = makeEngine(transport)
        _ = await engine.sync()
        // 端末で削除した（墓標あり）
        DeletedWorkoutTombstones.record(synced.id)
        context.delete(synced)
        // 墓標だけあって、一度もそろえていない記録は送らない。端末に「無い」だけの記録も送らない
        DeletedWorkoutTombstones.record(neverSynced)
        context.insert(WorkoutSyncState(workoutID: UUID(), baseRev: 4, contentHash: "x"))

        let pending = engine.pending()
        XCTAssertEqual(pending.deletes.map(\.id), [synced.id.uuidString])
        XCTAssertEqual(pending.deletes.first?.baseRev, 1)

        transport.respond = { request in
            SyncResponseBody(accepted: request.deletes.map { .init(id: $0.id.lowercased(), rev: $0.baseRev + 1) }, conflicts: [], changes: [], deleted: [], cursor: 11, more: false)
        }
        _ = await engine.sync()
        XCTAssertEqual(transport.requests.last?.deletes.count, 1)
        XCTAssertEqual(engine.pending().deletes.count, 0)
    }

    // MARK: - 取り込み

    func testRemoteApplierReplacesSetsInPlaceAndDropsMissingOnes() {
        let workout = makeWorkout()
        let exercise = workout.sortedExercises[0]
        let keptSet = exercise.sortedSets[0]
        let extra = ExerciseSet(order: 1, weight: 10, reps: 5)
        extra.workoutExercise = exercise
        context.insert(extra)

        var dto = SyncWorkoutDTO(workout: workout)
        dto.exercises[0].sets = [dto.exercises[0].sets[0]]
        dto.exercises[0].sets[0].weightKg = 55
        dto.exercises[0].sets.append(SyncSetDTO(id: UUID().uuidString, order: 1, weightKg: nil, bodyweight: true, reps: 8, done: false, completedAt: nil, comment: "新"))
        dto.exercises[0].notes = "メモ"
        RemoteApplier.apply(dto, in: context)
        try? context.save()

        XCTAssertEqual(exercise.sortedSets.count, 2)
        XCTAssertTrue(exercise.sortedSets[0] === keptSet)
        XCTAssertEqual(keptSet.weight, 55)
        XCTAssertTrue(exercise.sortedSets[1].isBodyweight)
        XCTAssertFalse(exercise.sortedSets[1].isCompleted)
        XCTAssertEqual(exercise.notes, "メモ")
        XCTAssertFalse(exercise.sets.contains { $0.id == extra.id })
    }

    func testConnectionFileIsParsedAndBadOnesAreRefused() {
        let good = #"{"baseURL":"https://example.com","clientId":"id.access","clientSecret":"s"}"#.data(using: .utf8)!
        XCTAssertEqual(DashboardConnectionImporter.parse(good)?.clientId, "id.access")
        XCTAssertNil(DashboardCredentials(baseURL: "http://example.com", clientId: "a", clientSecret: "b"))
        XCTAssertNil(DashboardCredentials(baseURL: "https://example.com", clientId: " ", clientSecret: "b"))
        XCTAssertNil(DashboardConnectionImporter.parse(Data("{}".utf8)))
    }
}
