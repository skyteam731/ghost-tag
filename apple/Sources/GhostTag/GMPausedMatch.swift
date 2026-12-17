#if os(macOS)
import SwiftUI

struct GMPausedMatch: View {
    @ObservedObject var session: GameSession
    @State private var original: RoomSnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var duration: Int
    @State private var reason = ""

    init(session: GameSession, room: RoomSnapshot) {
        self.session = session
        _original = State(initialValue: room)
        _name = State(initialValue: room.name)
        _duration = State(initialValue: room.durationMinutes)
    }

    private var remaining: Int {
        guard (1...720).contains(duration) else { return 0 }
        return original.remainingSeconds + (duration - original.durationMinutes) * 60
    }

    private var problem: String? {
        guard let current = session.room, current.status == .paused else { return "比赛已恢复或结束。" }
        if current.name != original.name || current.durationMinutes != original.durationMinutes ||
            current.pausedAt != original.pausedAt || current.remainingSeconds != original.remainingSeconds {
            return "其他主持人已调整比赛。请重新打开，核对当前时长与名称。"
        }
        if !(1...60).contains(name.trimmed.unicodeScalars.count) { return "名称需为 1 至 60 字。" }
        if remaining <= 0 { return "总时长须大于已用时间，且不超过 720 分钟。" }
        if let last = current.planEvents?.last?.minute, last >= duration {
            return "第 \(last) 分钟仍有安排，请先调整比赛计划。"
        }
        if let last = current.locationSharing?.scheduleMinutes?.last, last >= duration {
            return "第 \(last) 分钟仍有共享安排。请先调整时刻表。"
        }
        if reason.trimmed.unicodeScalars.count > 250 { return "原因最多 250 字。" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("暂停中 · 调整比赛").font(.title2.bold())
            TextField("比赛名称", text: $name)
            HStack {
                Text("总时长（分钟）")
                TextField("总时长", value: $duration, format: .number.grouping(.never)).frame(width: 78)
                Stepper("调整时长", value: $duration, in: 1...720).labelsHidden()
            }
            if let problem { Text(problem).foregroundStyle(.orange) }
            else {
                Text("恢复后剩余 \(remaining / 60) 分 \(remaining % 60) 秒").font(.headline.monospacedDigit())
            }
            Text("保留已用时间、阵营和得分。共享时刻仍按开赛后的比赛用时计算。")
                .foregroundStyle(.secondary)
            TextField("修改原因（仅主持人可见）", text: $reason)
            SessionFeedback(session: session)
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存并保持暂停") {
                    Task {
                        if await session.action("/v2/match", ["name": name.trimmed, "durationMinutes": duration,
                            "reason": reason.trimmed, "expectedRevision": session.room?.revision ?? original.revision], success: "比赛设置已更新。") {
                            dismiss()
                        }
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(session.busy || problem != nil || reason.trimmed.isEmpty ||
                              (name.trimmed == original.name && duration == original.durationMinutes))
            }
        }.padding(24).frame(width: 460)
    }
}
#endif
