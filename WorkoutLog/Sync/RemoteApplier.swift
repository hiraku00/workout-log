import Foundation
import SwiftData

/// dashboard から届いた記録を、端末のSwiftDataへ反映する。
/// 同じ ID のまま、種目とセットをその場で入れ替える（消して作り直さない）。
@MainActor
enum RemoteApplier {
    @discardableResult
    static func apply(_ dto: SyncWorkoutDTO, in context: ModelContext, calendar: Calendar = .current) -> Workout? {
        guard let workoutID = UUID(uuidString: dto.id), let date = SyncDay.date(from: dto.day, calendar: calendar) else { return nil }

        let workout: Workout
        if let existing = findWorkout(workoutID, in: context) {
            workout = existing
        } else {
            workout = Workout(date: date)
            workout.id = workoutID
            context.insert(workout)
        }
        workout.date = date
        workout.name = dto.name
        workout.notes = dto.notes
        workout.isActive = dto.isActive
        workout.editedStartAt = SyncDate.date(from: dto.editedStartAt)
        workout.editedEndAt = SyncDate.date(from: dto.editedEndAt)

        let templates = Dictionary(
            ((try? context.fetch(FetchDescriptor<ExerciseTemplate>())) ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var existingExercises = Dictionary(workout.workoutExercises.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var keptExerciseIDs = Set<UUID>()

        for exerciseDTO in dto.exercises {
            guard let exerciseID = UUID(uuidString: exerciseDTO.id) else { continue }
            let exercise: WorkoutExercise
            if let found = existingExercises.removeValue(forKey: exerciseID) {
                exercise = found
            } else {
                exercise = WorkoutExercise(order: exerciseDTO.order)
                exercise.id = exerciseID
                context.insert(exercise)
            }
            keptExerciseIDs.insert(exerciseID)
            exercise.order = exerciseDTO.order
            exercise.notes = exerciseDTO.notes
            exercise.workout = workout
            exercise.exerciseTemplate = exerciseDTO.templateId.flatMap(UUID.init(uuidString:)).flatMap { templates[$0] }

            var existingSets = Dictionary(exercise.sets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for setDTO in exerciseDTO.sets {
                guard let setID = UUID(uuidString: setDTO.id) else { continue }
                let set: ExerciseSet
                if let found = existingSets.removeValue(forKey: setID) {
                    set = found
                } else {
                    set = ExerciseSet(order: setDTO.order)
                    set.id = setID
                    context.insert(set)
                }
                set.order = setDTO.order
                set.weight = setDTO.bodyweight ? ExerciseSet.bodyweightValue : (setDTO.weightKg ?? 0)
                set.reps = setDTO.reps
                set.isCompleted = setDTO.done
                // 完了の時刻は、そのまま写す（Web で完了にした分は nil のまま。開始・終了の自動計算には入らない）
                set.completedAt = setDTO.done ? SyncDate.date(from: setDTO.completedAt) : nil
                set.comment = setDTO.comment
                set.workoutExercise = exercise
            }
            for (_, removed) in existingSets { context.delete(removed) }
        }
        for (_, removed) in existingExercises { context.delete(removed) }
        return workout
    }

    static func delete(workoutID: UUID, in context: ModelContext) {
        if let workout = findWorkout(workoutID, in: context) { context.delete(workout) }
    }

    static func findWorkout(_ id: UUID, in context: ModelContext) -> Workout? {
        var descriptor = FetchDescriptor<Workout>(predicate: #Predicate<Workout> { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}
