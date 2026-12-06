import SwiftData
import XCTest
@testable import WorkoutLog

@MainActor
final class WorkoutTimesTests: XCTestCase {
    private var storeURL: URL!
    private var container: ModelContainer!

    override func setUpWithError() throws {
        // 変更履歴はディスク上のストアにのみ残る
        storeURL = URL.temporaryDirectory.appending(path: "\(UUID().uuidString).store")
        container = try ModelContainer(
            for: Workout.self, WorkoutExercise.self, ExerciseSet.self, ExerciseTemplate.self,
            configurations: ModelConfiguration(url: storeURL)
        )
    }

    private func makeWorkout(date: Date, setCount: Int) throws -> (Workout, [ExerciseSet]) {
        let context = container.mainContext
        let workout = Workout(date: Calendar.current.startOfDay(for: date))
        context.insert(workout)
        let exercise = WorkoutExercise(order: 0)
        context.insert(exercise)
        exercise.workout = workout
        let sets = (0..<setCount).map { ExerciseSet(order: $0, weight: 50, reps: 10) }
        for set in sets {
            context.insert(set)
            set.workoutExercise = exercise
        }
        try context.save()
        return (workout, sets)
    }

    private func today(hour: Int) -> Date {
        Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: .now)!
    }

    func testTimesFollowFirstAndLastSetUnlessEdited() throws {
        let (workout, sets) = try makeWorkout(date: .now, setCount: 3)
        XCTAssertNil(workout.startAt)

        sets[0].setCompleted(true, at: today(hour: 10))
        sets[1].setCompleted(true, at: today(hour: 11))
        // 後日の入力は実施時刻として扱わない
        sets[2].setCompleted(true, at: today(hour: 10).addingTimeInterval(3 * 86_400))
        XCTAssertEqual(workout.startAt, today(hour: 10))
        XCTAssertEqual(workout.endAt, today(hour: 11))

        workout.editedEndAt = today(hour: 12)
        XCTAssertEqual(workout.startAt, today(hour: 10))
        XCTAssertEqual(workout.endAt, today(hour: 12))

        sets[0].setCompleted(false)
        XCTAssertNil(sets[0].completedAt)
    }

    func testBackfillUsesSameDayCompletionHistory() throws {
        let (workout, sets) = try makeWorkout(date: .now, setCount: 2)
        sets[0].isCompleted = true
        try container.mainContext.save()
        let (past, pastSets) = try makeWorkout(date: .now.addingTimeInterval(-3 * 86_400), setCount: 1)
        pastSets[0].isCompleted = true
        try container.mainContext.save()

        try SetCompletionBackfill.run(modelContext: container.mainContext)

        XCTAssertNotNil(sets[0].completedAt)
        XCTAssertNil(sets[1].completedAt)
        XCTAssertNotNil(workout.startAt)
        XCTAssertNil(past.startAt)
    }
}
