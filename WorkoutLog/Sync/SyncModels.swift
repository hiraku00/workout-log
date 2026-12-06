import Foundation
import SwiftData

/// ワークアウトごとの「dashboardとそろえた状態」。記録本体のモデルには列を足さず、別に持つ。
/// データと一緒に端末から消えるので、データが失われた端末は次の同期で「まだそろえていない」記録として扱われる。
@Model
final class WorkoutSyncState {
    var workoutID: UUID = UUID()
    /// 最後にそろえたときのサーバー側の版（rev）
    var baseRev: Int = 0
    /// 最後に送った（または受け取った）内容のハッシュ。いまの内容と違えば「端末で変わった」
    var contentHash: String = ""
    var syncedAt: Date?

    init(workoutID: UUID, baseRev: Int = 0, contentHash: String = "", syncedAt: Date? = nil) {
        self.workoutID = workoutID
        self.baseRev = baseRev
        self.contentHash = contentHash
        self.syncedAt = syncedAt
    }
}

/// 同期全体の状態（1件だけ）。
@Model
final class SyncMeta {
    /// ここまで受け取った、という dashboard の通し番号
    var cursor: Int = 0
    var lastSuccessAt: Date?
    var lastAttemptAt: Date?
    var lastError: String?
    var consecutiveFailures: Int = 0

    init() {}
}
