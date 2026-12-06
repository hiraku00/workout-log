import SwiftUI
import SwiftData

/// ワークアウトの開始・終了時刻の表示。タップで編集できる。
struct WorkoutTimeCard: View {
    let workout: Workout
    @State private var showingEditor = false

    var body: some View {
        Button {
            showingEditor = true
        } label: {
            HStack(spacing: 12) {
                timeItem("開始", workout.startAt)
                timeItem("終了", workout.endAt)
                durationItem
                Spacer()
                Image(systemName: "pencil")
                    .font(AppFont.subheadline)
                    .foregroundStyle(AppDesign.accent)
            }
        }
        .buttonStyle(.plain)
        .appCard(cornerRadius: AppDesign.cornerMedium, padding: 12)
        .accessibilityHint("開始と終了の時刻を編集します")
        .sheet(isPresented: $showingEditor) {
            WorkoutTimeEditor(workout: workout)
        }
    }

    private var durationItem: some View {
        HStack(spacing: 6) {
            Text("時間")
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
            Text(Self.durationText(workout.trainingDuration))
                .font(AppFont.headline)
                .monospacedDigit()
        }
    }

    /// 例: 37分 / 1時間05分。算出できない場合は「--」。
    static func durationText(_ duration: TimeInterval?) -> String {
        guard let duration else { return "--" }
        let minutes = Int((duration / 60).rounded())
        return minutes >= 60
            ? String(format: "%d時間%02d分", minutes / 60, minutes % 60)
            : "\(minutes)分"
    }

    private func timeItem(_ label: String, _ date: Date?) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(AppFont.caption)
                .foregroundStyle(.secondary)
            Text(date?.formatted(date: .omitted, time: .shortened) ?? "--:--")
                .font(AppFont.headline)
                .monospacedDigit()
        }
    }
}

private struct WorkoutTimeEditor: View {
    let workout: Workout

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var start: Date
    @State private var end: Date
    private let initialStart: Date
    private let initialEnd: Date

    init(workout: Workout) {
        self.workout = workout
        let noon = Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: workout.date) ?? workout.date
        initialStart = workout.startAt ?? workout.endAt ?? noon
        initialEnd = workout.endAt ?? workout.startAt ?? noon
        _start = State(initialValue: initialStart)
        _end = State(initialValue: initialEnd)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("開始", selection: $start, displayedComponents: .hourAndMinute)
                    DatePicker("終了", selection: $end, displayedComponents: .hourAndMinute)
                } footer: {
                    if end < start {
                        Text("終了は開始より後の時刻にしてください。")
                            .foregroundStyle(.red)
                    }
                }

                if workout.editedStartAt != nil || workout.editedEndAt != nil {
                    Button("セットの記録時刻に戻す") {
                        workout.editedStartAt = nil
                        workout.editedEndAt = nil
                        save()
                    }
                }
            }
            .navigationTitle("開始・終了時刻")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        // 変更していない側は自動計算のままにする（後で足したセットに追従させる）
                        if start != initialStart || workout.startAt == nil { workout.editedStartAt = start }
                        if end != initialEnd || workout.endAt == nil { workout.editedEndAt = end }
                        save()
                    }
                    .disabled(end < start)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func save() {
        try? modelContext.save()
        dismiss()
    }
}
