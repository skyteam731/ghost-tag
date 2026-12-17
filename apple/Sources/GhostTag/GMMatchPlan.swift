#if os(macOS)
import SwiftUI

struct GMMatchPlan: View {
    let room: RoomSnapshot
    @ObservedObject var session: GameSession
    @Binding var editing: GMPlanDraft?
    let openSettings: () -> Void
    let newTask: () -> Void

    var body: some View {
        if !room.canConfigure {
            Panel { Label("比赛已停表，后续安排不会再触发。", systemImage: "stop.circle") }
        } else if let events = room.planEvents, room.planVersion != nil {
            Panel {
                ViewThatFits(in: .horizontal) {
                    HStack { SectionTitle("接下来的 \(events.count) 个事件"); Spacer(); addButtons }
                    VStack(alignment: .leading, spacing: 10) { SectionTitle("接下来的 \(events.count) 个事件"); addButtons }
                }
                Text("按比赛用时排期，暂停不计时。同一分钟可同时放题、开启共享和发提醒。")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("新建任务", systemImage: "square.and.pencil", action: newTask)
                    Button("共享名单与批量排期", systemImage: "person.2", action: openSettings)
                        .disabled(room.status == .active)
                    Spacer()
                    if room.status == .active { Text("调整名单需先暂停").foregroundStyle(.secondary) }
                }
            }
            if events.isEmpty {
                Panel {
                    Label("还没有后续安排", systemImage: "calendar.badge.plus").font(.headline)
                    Text("可以先设放题时间，稍后再补任务。定时提醒会在到点时成为公告。")
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(events) { event in
                    row(event, next: event.minute == events.first?.minute)
                }
            }
        } else {
            Panel { Text("当前服务端尚未支持比赛计划，仍可使用原有的任务发布和共享设置。") }
        }
    }

    private var addButtons: some View {
        HStack {
            ForEach(GMEventKind.allCases) { kind in
                Button("添加" + kind.label, systemImage: kind.icon) { editing = GMPlanDraft(room: room, kind: kind) }
            }
        }.disabled(session.busy)
    }

    private func row(_ event: PlanEvent, next: Bool) -> some View {
        let kind = GMEventKind(rawValue: event.kind) ?? .notice
        return Panel {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("第 \(event.minute) 分钟").font(.headline.monospacedDigit())
                    if let date = event.startsAt.flatMap(RoomSnapshot.date) {
                        Text(date.formatted(date: .omitted, time: .standard)).monospacedDigit().foregroundStyle(.secondary)
                    }
                    if next { GMPlanClock(event: event, room: room, receivedAt: session.receivedAt) }
                }.frame(width: 122, alignment: .leading)
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        StatusPill(text: kind.label, symbol: kind.icon, tone: .accentColor)
                        if kind == .tasks {
                            let count = event.taskCount ?? 0
                            Text(count == 0 ? "待补任务" : "\(count) 项 · " + (event.showDetails == true ? "公开题面" : "只报数量"))
                        }
                    }
                    if let title = event.title { Text(title).font(.headline) }
                    if let note = event.note {
                        Label(note, systemImage: event.showNote == true ? "eye" : "lock")
                            .foregroundStyle(.secondary).textSelection(.enabled)
                        if event.showNote != true { Text("备注仅主持人可见").font(.caption).foregroundStyle(.secondary) }
                    }
                    if kind == .tasks, (event.taskCount ?? 0) > 0 {
                        DisclosureGroup("查看关联任务") {
                            ForEach(room.plannedTasks(event.minute)) { task in
                                Text(task.title).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button("编辑") { editing = GMPlanDraft(room: room, event: event) }
                    .disabled(session.busy)
            }
        }
    }
}

struct GMPlanClock: View {
    let event: PlanEvent
    let room: RoomSnapshot
    let receivedAt: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { tick in
            let seconds = max(0, room.remaining(at: tick.date, receivedAt: receivedAt) - (room.durationMinutes - event.minute) * 60)
            let value = String(format: "%02d:%02d", seconds / 60, seconds % 60)
            Text(seconds == 0 ? "等待同步" : (room.status == .paused ? "已暂停 · " : room.status == .waiting ? "开赛后 " : "还剩 ") + value)
                .font(.callout.monospacedDigit().weight(.medium)).foregroundStyle(Color.accentColor)
        }
    }
}

struct GMPlanEditor: View {
    @ObservedObject var session: GameSession
    @State var draft: GMPlanDraft
    var saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""
    @State private var selectedOnly = false
    @State private var confirmRemoval = false
    @State private var confirmReload = false

    var body: some View {
        if let room = session.room {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text((draft.event == nil ? "添加" : "编辑") + draft.kind.label).font(.title2.bold())
                    Spacer()
                    if draft.event != nil {
                        Button("移除事件", role: .destructive) { confirmRemoval = true }
                            .disabled(session.busy || room.planVersion != draft.version || !room.canConfigure)
                    }
                }
                HStack(alignment: .top, spacing: 18) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            timing(room)
                            TextField(draft.kind == .notice ? "公开标题（必填）" : "公开标题（可选）", text: $draft.title)
                            TextField("备注，仅主持人可见", text: $draft.note, axis: .vertical)
                                .lineLimit(3...6)
                            Toggle("向玩家公开备注", isOn: $draft.showNote)
                            options(room)
                            if draft.kind == .tasks { preview(room) }
                        }.padding(2)
                    }.frame(maxWidth: .infinity)
                    Divider()
                    if draft.kind == .tasks {
                        taskPicker(room)
                    } else {
                        ScrollView { preview(room) }.frame(maxWidth: .infinity)
                    }
                }
                Divider()
                footer(room)
            }
            .padding(22).frame(width: 760, height: draft.kind == .tasks ? 580 : 460)
            .textFieldStyle(.roundedBorder)
            .alert("移除第 \(draft.event?.minute ?? 0) 分钟的\(draft.kind.label)？", isPresented: $confirmRemoval) {
                Button("取消", role: .cancel) {}
                Button("移除", role: .destructive) { submit(remove: true) }
            } message: {
                Text("玩家将看不到这条预告。关联任务保留在任务库，已经开始的共享不受影响。")
            }
            .alert("载入最新安排？", isPresented: $confirmReload) {
                Button("取消", role: .cancel) {}
                Button("载入最新安排") {
                    let updated = room.planEvents?.first { $0.id == draft.event?.id }
                    if draft.event != nil && updated == nil { dismiss(); return }
                    draft = GMPlanDraft(room: room, event: updated, kind: draft.kind)
                    search = ""
                    selectedOnly = false
                }
            } message: { Text("当前未保存的输入将被替换。原事件若已移除或到点，编辑器会关闭。") }
        }
    }

    private func timing(_ room: RoomSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("开赛后第")
                TextField("分钟", text: $draft.minute).frame(width: 64).monospacedDigit()
                Text("分钟")
                Stepper("调整分钟", onIncrement: { adjust(1, room) }, onDecrement: { adjust(-1, room) })
                    .labelsHidden()
            }
            if let m = Int(draft.minute), let date = room.estimatedStart(minute: m) {
                Text("预计 " + date.formatted(date: .omitted, time: .standard)).monospacedDigit()
            } else {
                Text(room.status == .paused ? "恢复后重新计算预计时刻。" : "开赛后显示实际时刻，暂停时顺延。")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func adjust(_ amount: Int, _ room: RoomSnapshot) {
        let current = min(720, max(0, Int(draft.minute) ?? 0))
        draft.minute = String(max(1, min(room.durationMinutes - 1, current + amount)))
    }

    @ViewBuilder private func options(_ room: RoomSnapshot) -> some View {
        switch draft.kind {
        case .tasks:
            Toggle("提前公开所选任务的题面和奖励", isOn: $draft.showDetails)
                .disabled(draft.taskIDs.isEmpty)
            Text(draft.taskIDs.isEmpty ? "可先保存空时刻。若到点仍未选题，只发提醒。" : "任务到点自动发布。提示、区域处罚和内部备注不进入题面。")
                .font(.callout).foregroundStyle(.secondary)
        case .location:
            let count = room.locationSharing?.participantIds?.count
            Label(count.map { "沿用本局名单 · \($0) 人" } ?? "沿用本局名单 · 全体玩家", systemImage: "person.2")
            Text("按时刻表开启共享，由主持人手动结束。上一轮未结束时跳过这次。保留原有观看规则与玩家授权。")
                .foregroundStyle(.secondary)
        case .notice:
            Label("到点自动发送公告", systemImage: "megaphone")
            Text("公告包含公开标题和选为公开的备注，暂停时顺延。").foregroundStyle(.secondary)
        }
    }

    private func taskPicker(_ room: RoomSnapshot) -> some View {
        let matches = room.tasks.filter { task in
            draft.canAttach(task) && (!selectedOnly || draft.taskIDs.contains(task.id)) &&
            (search.trimmed.isEmpty || task.title.localizedStandardContains(search.trimmed) ||
             task.categoryLabel.localizedStandardContains(search.trimmed) ||
             task.tags?.contains(where: { $0.localizedStandardContains(search.trimmed) }) == true)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("选择任务").font(.headline)
                Spacer()
                Toggle("只看已选 \(draft.taskIDs.count) 项", isOn: $selectedOnly)
            }
            TextField("搜索名称、类别或标签", text: $search)
            List(matches) { task in
                Toggle(isOn: Binding(get: { draft.taskIDs.contains(task.id) }, set: { value in
                    if value { draft.taskIDs.insert(task.id) } else { draft.taskIDs.remove(task.id) }
                    if draft.taskIDs.isEmpty { draft.showDetails = false }
                })) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(task.title).fontWeight(.medium)
                        Text(task.categoryLabel + " · " + (task.rewardCardId.map(room.cardName) ?? "\(task.points) 分"))
                            .font(.callout).foregroundStyle(.secondary)
                        Text(task.prompt).foregroundStyle(.secondary).lineLimit(2).help(task.prompt)
                    }
                }.padding(.vertical, 3)
            }.overlay {
                if matches.isEmpty { Text("没有符合条件的任务").foregroundStyle(.secondary) }
            }
            Text("仅列出未发布、尚未安排在其他时刻且没有指定日历截止的任务。")
                .font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity)
    }

    private func preview(_ room: RoomSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("玩家预览", systemImage: "eye").font(.headline)
            Text("第 \(draft.minute) 分钟 · " + draft.kind.label)
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            if !draft.title.trimmed.isEmpty { Text(draft.title.trimmed).font(.headline) }
            if draft.showNote && !draft.note.trimmed.isEmpty { Text(draft.note.trimmed) }
            if draft.kind == .tasks {
                Text(draft.taskIDs.isEmpty ? "任务待补充" : "\(draft.taskIDs.count) 项任务")
                if draft.showDetails {
                    ForEach(room.tasks.filter { draft.taskIDs.contains($0.id) }) { task in
                        Divider()
                        Text(task.title + " · " + (task.rewardCardId.map(room.cardName) ?? "\(task.points) 分")).bold()
                        Text(task.prompt)
                    }
                }
            }
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }

    private func footer(_ room: RoomSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SessionFeedback(session: session)
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let first = room.firstPlanMinute(at: tick.date, receivedAt: session.receivedAt)
                let problem = draft.problem(in: room, first: first)
                HStack {
                    if let problem { Text(problem).foregroundStyle(.orange) }
                    if draft.version != room.planVersion, room.canConfigure {
                        Button("载入最新安排") { confirmReload = true }
                    }
                    Spacer()
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("保存并更新预告") { submit(remove: false) }
                        .keyboardShortcut(.defaultAction).disabled(session.busy || problem != nil)
                }
            }
        }
    }

    private func submit(remove: Bool) {
        Task {
            if await session.action("/v2/plan", draft.payload(remove: remove), success: remove ? "已移除这次安排。" : "比赛计划和玩家预告已更新。") {
                saved()
                dismiss()
            }
        }
    }
}
#endif
