import CryptoKit
import Foundation

/// dashboard との同期で送り受けする形。型の正本は dashboard の app/lib/workout-model.ts と docs/api-reference.md。
/// 変えたら両方を同じ日に直す。

struct SyncSetDTO: Codable, Equatable {
    var id: String
    var order: Int
    /// kg。自重のセットは nil（アプリの -1 は外へ出さない）
    var weightKg: Double?
    var bodyweight: Bool
    var reps: Int
    var done: Bool
    var completedAt: String?
    var comment: String
}

struct SyncExerciseDTO: Codable, Equatable {
    var id: String
    var order: Int
    var templateId: String?
    var notes: String
    var sets: [SyncSetDTO]
}

struct SyncWorkoutDTO: Codable, Equatable {
    var id: String
    var day: String
    var name: String
    var notes: String
    var isActive: Bool
    var editedStartAt: String?
    var editedEndAt: String?
    var exercises: [SyncExerciseDTO]
}

struct SyncTemplateDTO: Codable, Equatable {
    var id: String
    var name: String
    var category: String
    var muscleGroup: String
    var isCustom: Bool
    var isArchived: Bool
}

struct SyncAppInfo: Codable, Equatable {
    var version: String
    var weightUnit: String
    var oneRMFormula: String
}

struct SyncUpsertDTO: Codable, Equatable {
    var baseRev: Int
    var workout: SyncWorkoutDTO
}

struct SyncDeleteDTO: Codable, Equatable {
    var id: String
    var baseRev: Int
}

struct SyncRequestBody: Codable, Equatable {
    var cursor: Int
    var app: SyncAppInfo
    var templates: [SyncTemplateDTO]
    var upserts: [SyncUpsertDTO]
    var deletes: [SyncDeleteDTO]
}

struct SyncResponseBody: Codable, Equatable {
    struct Accepted: Codable, Equatable { var id: String; var rev: Int }
    struct Conflict: Codable, Equatable { var id: String; var rev: Int; var workout: SyncWorkoutDTO?; var deleted: Bool }
    struct Change: Codable, Equatable { var id: String; var rev: Int; var workout: SyncWorkoutDTO }

    var accepted: [Accepted]
    var conflicts: [Conflict]
    var changes: [Change]
    var deleted: [Accepted]
    var cursor: Int
    var more: Bool
}

/// 時刻の文字列。dashboard は ISO 8601（UTC、ミリ秒つき）で返す。
enum SyncDate {
    private static func formatter(fractional: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractional ? [.withInternetDateTime, .withFractionalSeconds] : [.withInternetDateTime]
        return formatter
    }

    static func string(from date: Date) -> String {
        formatter(fractional: true).string(from: date)
    }

    static func date(from string: String?) -> Date? {
        guard let string else { return nil }
        return formatter(fractional: true).date(from: string) ?? formatter(fractional: false).date(from: string)
    }
}

/// 日付（その日の 0:00）と "YYYY-MM-DD" の変換。端末の暦（バンコク）で決める。
enum SyncDay {
    static func string(from date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }

    static func date(from string: String, calendar: Calendar = .current) -> Date? {
        let parts = string.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}

extension SyncWorkoutDTO {
    init(workout: Workout, calendar: Calendar = .current) {
        self.init(
            id: workout.id.uuidString,
            day: SyncDay.string(from: workout.date, calendar: calendar),
            name: workout.name,
            notes: workout.notes,
            isActive: workout.isActive,
            editedStartAt: workout.editedStartAt.map(SyncDate.string(from:)),
            editedEndAt: workout.editedEndAt.map(SyncDate.string(from:)),
            exercises: workout.sortedExercises.map { exercise in
                SyncExerciseDTO(
                    id: exercise.id.uuidString,
                    order: exercise.order,
                    templateId: exercise.exerciseTemplate?.id.uuidString,
                    notes: exercise.notes,
                    sets: exercise.sortedSets.map { set in
                        SyncSetDTO(
                            id: set.id.uuidString,
                            order: set.order,
                            weightKg: set.isBodyweight ? nil : set.weight,
                            bodyweight: set.isBodyweight,
                            reps: set.reps,
                            done: set.isCompleted,
                            completedAt: set.completedAt.map(SyncDate.string(from:)),
                            comment: set.comment
                        )
                    }
                )
            }
        )
    }

    /// 内容のハッシュ。ID は大文字小文字を区別しない（サーバーは小文字で返す）ので、小文字にそろえて作る。
    var contentHash: String {
        var copy = self
        copy.id = id.lowercased()
        copy.exercises = exercises.map { exercise in
            var exercise = exercise
            exercise.id = exercise.id.lowercased()
            exercise.templateId = exercise.templateId?.lowercased()
            exercise.sets = exercise.sets.map { set in
                var set = set
                set.id = set.id.lowercased()
                return set
            }
            .sorted { ($0.order, $0.id) < ($1.order, $1.id) }
            return exercise
        }
        .sorted { ($0.order, $0.id) < ($1.order, $1.id) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(copy)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension SyncTemplateDTO {
    init(template: ExerciseTemplate) {
        self.init(
            id: template.id.uuidString,
            name: template.name,
            category: template.category,
            muscleGroup: template.muscleGroup,
            isCustom: template.isCustom,
            isArchived: template.isArchived
        )
    }
}
