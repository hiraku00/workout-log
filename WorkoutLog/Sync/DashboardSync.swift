import Foundation
import Observation
import SwiftData
import UIKit

/// 画面と起動処理から使う入口。接続情報を読み、SyncEngine を動かし、状態を画面へ出す。
@MainActor
@Observable
final class DashboardSync {
    static let shared = DashboardSync()

    private(set) var isRunning = false
    private(set) var isConfigured = false
    private(set) var lastSuccessAt: Date?
    private(set) var lastError: String?
    private(set) var pendingCount = 0
    private(set) var consecutiveFailures = 0

    private var context: ModelContext?
    private let store = DashboardCredentialStore()
    private var scheduled: Task<Void, Never>?

    func configure(container: ModelContainer) {
        context = container.mainContext
        reloadConnection()
        refreshStatus()
    }

    /// Mac が送り込んだ接続情報を Keychain へ移し、設定済みかを調べる
    func reloadConnection() {
        DashboardConnectionImporter.importPending(into: store)
        isConfigured = store.load() != nil
    }

    func saveConnection(baseURL: String, clientId: String, clientSecret: String) -> Bool {
        guard let credentials = DashboardCredentials(baseURL: baseURL, clientId: clientId, clientSecret: clientSecret),
              (try? store.save(credentials)) != nil else { return false }
        isConfigured = true
        return true
    }

    func clearConnection() {
        store.delete()
        isConfigured = false
    }

    private static func currentAppInfo() -> SyncAppInfo {
        let defaults = UserDefaults.standard
        return SyncAppInfo(
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            weightUnit: defaults.string(forKey: "weightUnit") == "lbs" ? "lbs" : "kg",
            oneRMFormula: defaults.string(forKey: "oneRMFormula") == "oConner" ? "oConner" : "epley"
        )
    }

    /// すぐ同期する。未設定・実行中なら何もしない。
    func syncNow() async {
        reloadConnection()
        guard let context, !isRunning, let credentials = store.load() else { return }
        isRunning = true
        let engine = SyncEngine(context: context, transport: URLSessionSyncTransport(credentials: credentials), appInfo: Self.currentAppInfo)
        await engine.sync()
        isRunning = false
        refreshStatus()
    }

    /// 少し待ってから同期する（ワークアウトを終えた直後など。続けて呼ばれたら1回にまとめる）
    func requestSync(after seconds: Double = 2) {
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    /// ホームに戻ったとき。OS が止める前に終わるよう、バックグラウンドタスクの中で送る。
    func syncInBackground() {
        var identifier = UIBackgroundTaskIdentifier.invalid
        identifier = UIApplication.shared.beginBackgroundTask(withName: "dashboard-sync") {
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
        Task { [weak self] in
            await self?.syncNow()
            if identifier != .invalid { UIApplication.shared.endBackgroundTask(identifier) }
        }
    }

    /// 画面に出す状態を読み直す（送っていない記録の数も数える）
    func refreshStatus() {
        guard let context else { return }
        let engine = SyncEngine(context: context, transport: NoTransport(), appInfo: Self.currentAppInfo)
        let meta = engine.meta()
        lastSuccessAt = meta.lastSuccessAt
        lastError = meta.lastError
        consecutiveFailures = meta.consecutiveFailures
        pendingCount = engine.pending().total
    }
}

private struct NoTransport: SyncTransport {
    func send(_ request: SyncRequestBody) async throws -> SyncResponseBody { throw SyncError.notConfigured }
}
