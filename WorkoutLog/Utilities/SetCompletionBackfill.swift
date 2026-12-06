import Foundation
import SwiftData

/// `completedAt`導入前に記録したセットの完了日時を、SwiftDataの変更履歴から一度だけ補完する。
enum SetCompletionBackfill {
    static let doneKey = "didBackfillSetCompletedAt"

    static func runIfNeeded(modelContext: ModelContext, defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: doneKey) else { return }
        do {
            try run(modelContext: modelContext)
            defaults.set(true, forKey: doneKey)
        } catch {
            // 失敗した場合はフラグを立てず、次回起動時にやり直す
            print("セット完了日時の補完に失敗しました: \(error)")
        }
    }

    static func run(modelContext: ModelContext) throws {
        let transactions = try modelContext.fetchHistory(HistoryDescriptor<DefaultHistoryTransaction>())

        // 完了チェックが変化した日時をセットごとに集める
        var completionTimes: [PersistentIdentifier: [Date]] = [:]
        for transaction in transactions {
            for change in transaction.changes {
                guard case .update(let update) = change,
                      let setUpdate = update as? DefaultHistoryUpdate<ExerciseSet>,
                      setUpdate.updatedAttributes.contains(where: { "\($0)".hasSuffix("ExerciseSet.isCompleted") })
                else { continue }
                completionTimes[setUpdate.changedPersistentIdentifier, default: []].append(transaction.timestamp)
            }
        }

        let calendar = Calendar.current
        for set in try modelContext.fetch(FetchDescriptor<ExerciseSet>())
            where set.isCompleted && set.completedAt == nil {
            guard let day = set.workoutExercise?.workout?.date else { continue }
            // 当日中の操作だけを採用する（後日の入力や付け直しは実施時刻ではないため）
            set.completedAt = completionTimes[set.persistentModelID]?
                .filter { calendar.isDate($0, inSameDayAs: day) }
                .max()
        }
        try modelContext.save()
    }
}
