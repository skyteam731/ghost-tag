#if os(macOS)
import SwiftUI

struct GMLocationRules: View {
    @Binding var audience: String
    @Binding var retainLastPoint: Bool
    let locked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("观看规则", selection: $audience) {
                Text("全场可看").tag("all")
                Text("参与者互见").tag("reciprocal")
            }.pickerStyle(.segmented)
            Text(audience == "reciprocal" ? "玩家需有本轮有效公开点，或本轮免共享生效。主持人始终可看。" : "房间内的玩家都能查看本轮公开位置。")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("允许主持人按轮回看", isOn: $retainLastPoint)
            Text("仅保留玩家本轮另行同意的最后一个公开点，赛后 24 小时删除。")
                .font(.callout).foregroundStyle(.secondary)
            Label(locked ? "观看和回看规则已锁定" : "开赛后锁定观看和回看规则", systemImage: locked ? "lock" : "lock.open")
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(locked)
    }
}

struct GMLocationSchedule: View {
    @Binding var minutes: [Int]
    let duration: Int
    var elapsedSeconds = 0
    @State private var editing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("编辑时刻表…", systemImage: "calendar.badge.clock") { editing = true }
                    .disabled(duration < 2 || duration > 720)
                Text("共 \(minutes.count) 个时刻").foregroundStyle(.secondary)
            }
            if duration < 2 {
                Text("使用时刻表需至少 2 分钟比赛时间。").foregroundStyle(.orange)
            } else if minutes.isEmpty || minutes.contains(where: { $0 <= 0 || $0 >= duration }) {
                Text("请设置第 1 至 \(duration - 1) 分钟内的共享时刻。").foregroundStyle(.orange)
            } else {
                Text("开赛后第 " + minutes.map(String.init).joined(separator: "、") + " 分钟")
                    .lineLimit(2).monospacedDigit()
                if let last = minutes.last, last * 60 <= elapsedSeconds {
                    Text("所有时刻都已过去，恢复后不会再自动开启。").foregroundStyle(.orange)
                }
            }
            Text("按比赛用时自动开启，由主持人手动结束。上一轮未结束时跳过下一时刻。")
                .font(.callout).foregroundStyle(.secondary)
        }
        .sheet(isPresented: $editing) {
            GMScheduleEditor(minutes: minutes, duration: duration, elapsedSeconds: elapsedSeconds) { minutes = $0 }
        }
    }
}

private struct GMScheduleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var minutes: [Int]
    let duration: Int
    let elapsedSeconds: Int
    var apply: ([Int]) -> Void
    @State private var interval = "10"
    @State private var minute = ""
    @State private var replacing: Int?
    @FocusState private var enteringMinute: Bool

    private func valid(_ text: String) -> Int? {
        guard let value = Int(text), value > 0, value < duration else { return nil }
        return value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("共享时刻表").font(.title2.bold())
            Text("从开赛起计时，暂停不计入用时。可选第 1 至 \(duration - 1) 分钟。")
                .foregroundStyle(.secondary)
            HStack {
                Text("每隔")
                TextField("间隔", text: $interval).frame(width: 64)
                Text("分钟")
                Button(minutes.isEmpty ? "生成时刻表" : "重新生成并替换") {
                    guard let step = valid(interval) else { return }
                    minutes = Array(stride(from: step, to: duration, by: step))
                    resetEntry()
                }.disabled(valid(interval) == nil)
                Spacer()
                Text("\(minutes.count) 个时刻").foregroundStyle(.secondary)
            }
            HStack {
                Text("第")
                TextField("时刻", text: $minute).frame(width: 64).focused($enteringMinute)
                    .onSubmit { saveEntry() }
                Text("分钟")
                Button(replacing == nil ? "添加" : "确认修改", action: saveEntry)
                    .disabled(valid(minute) == nil)
                if replacing != nil || !minute.isEmpty { Button("取消输入", action: resetEntry) }
                if let value = valid(minute), minutes.contains(value), value != replacing {
                    Text("相同时刻将合并").foregroundStyle(.secondary)
                }
            }
            List(minutes, id: \.self) { value in
                HStack {
                    Text("第 \(value) 分钟").monospacedDigit()
                    if value >= duration { Text("超出时长").foregroundStyle(.orange) }
                    else if value * 60 <= elapsedSeconds { Text("已过").foregroundStyle(.secondary) }
                    Spacer()
                    Button("修改") {
                        replacing = value
                        minute = String(value)
                        enteringMinute = true
                    }
                    Button("删除", role: .destructive) {
                        minutes.removeAll { $0 == value }
                        if replacing == value { resetEntry() }
                    }
                }.buttonStyle(.borderless).padding(.vertical, 3)
            }.overlay {
                if minutes.isEmpty { Text("按间隔生成，或逐个添加时刻。").foregroundStyle(.secondary) }
            }
            HStack {
                Button("清空") { minutes = []; resetEntry() }.disabled(minutes.isEmpty)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用") { apply(minutes); dismiss() }
                    .buttonStyle(.borderedProminent)
                    .disabled(minutes.isEmpty || !minute.isEmpty || replacing != nil || minutes.contains { $0 <= 0 || $0 >= duration })
            }
        }.padding(20).frame(width: 480, height: 480).textFieldStyle(.roundedBorder)
            .onAppear { interval = String(min(10, max(1, duration / 3))) }
    }

    private func saveEntry() {
        guard let value = valid(minute) else { return }
        if let replacing { minutes.removeAll { $0 == replacing } }
        minutes = Set(minutes + [value]).sorted()
        resetEntry()
    }

    private func resetEntry() {
        minute = ""
        replacing = nil
    }
}
#endif
