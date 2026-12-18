#if os(macOS)
import SwiftUI

/// Pin each checked revision. A server refresh must never silently select a new answer.
struct GMReviewSelection {
    private(set) var revisions: [String: Int] = [:]
    private(set) var planVersion: String?
    var count: Int { revisions.count }
    var sortedIDs: [String] { revisions.keys.sorted() }

    static func eligible(_ item: RoomReview) -> Bool { item.kind == "task" && item.status == .pending }

    mutating func select(_ item: RoomReview, on: Bool, plan: String) {
        if !on {
            revisions.removeValue(forKey: item.id)
            if revisions.isEmpty { planVersion = nil }
        } else if Self.eligible(item), count < 50, !plan.isEmpty, planVersion == nil || planVersion == plan {
            planVersion = plan
            revisions[item.id] = item.revision ?? 0
        }
    }

    func valid(in room: RoomSnapshot) -> Bool {
        guard room.viewer.role == .gm, room.supportsReviewBatch == true, room.status == .active || room.status == .paused,
              !revisions.isEmpty, planVersion == room.planVersion else { return false }
        return room.reviewItems.filter {
            Self.eligible($0) && revisions[$0.id] == ($0.revision ?? 0)
        }.count == revisions.count
    }

    mutating func reconcile(_ room: RoomSnapshot) -> String? {
        guard count > 0 else { return nil }
        if room.planVersion != planVersion || ![.active, .paused].contains(room.status) || room.supportsReviewBatch != true {
            self = Self()
            return "计划、奖励或比赛状态已变。已清空选择，请重新核对。"
        }
        let before = count
        var current: [String: Int] = [:]
        for item in room.reviewItems where Self.eligible(item) { current[item.id] = item.revision ?? 0 }
        revisions = revisions.filter { current[$0.key] == $0.value }
        if count == 0 { planVersion = nil }
        return before == count ? nil : "\(before - count) 条凭证已修改、撤回或处理，已从本批移除。"
    }

    func payload(in room: RoomSnapshot, decision: String, note: String) -> [String: Any]? {
        guard valid(in: room), let planVersion, ["approve", "reject"].contains(decision),
              note.trimmed.unicodeScalars.count <= 250 else { return nil }
        let items: [[String: Any]] = sortedIDs.compactMap { id in
            guard let revision = revisions[id] else { return nil }
            return ["id": id, "expectedRevision": revision]
        }
        return ["decision": decision, "note": note.trimmed, "expectedPlanVersion": planVersion, "items": items]
    }
}

struct GMReviewBatch: View {
    @ObservedObject var session: GameSession
    let candidates: (RoomSnapshot) -> [RoomReview]
    @Environment(\.dismiss) private var dismiss
    @State private var selection = GMReviewSelection()
    @State private var note = ""
    @State private var change: String?
    @State private var confirming: String?
    @State private var selectedOnly = false
    @State private var submitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let room = session.room {
                let tasks = candidates(room).filter(GMReviewSelection.eligible)
                let picked = tasks.filter { selection.revisions[$0.id] != nil }
                HStack {
                    Text("批量审核任务").font(.title2.bold())
                    Spacer()
                    Text("已选 \(selection.count) / 50").monospacedDigit()
                }
                HStack {
                    Text("当前筛选下有 \(tasks.count) 条待审任务").foregroundStyle(.secondary)
                    Spacer()
                    Toggle("只看已选", isOn: $selectedOnly).disabled(selection.count == 0)
                    Button("清空选择") { selection = .init(); selectedOnly = false }.disabled(selection.count == 0)
                }
                if let change { Label(change, systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
                if let error = session.errorMessage { Text(error).foregroundStyle(.red) }
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if tasks.isEmpty { Text("当前没有可批量处理的任务。").foregroundStyle(.secondary).padding() }
                        ForEach(selectedOnly ? picked : tasks) { item in
                            row(item, room: room).id("\(item.id)-\(item.revision ?? 0)")
                        }
                    }.padding(.vertical, 4)
                }
                TextField("同一条审核说明会发给本批所有人（选填）", text: $note, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...3)
                if note.trimmed.unicodeScalars.count > 250 { Text("审核说明最多 250 字。").foregroundStyle(.red) }
                HStack {
                    Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(submitting)
                    Spacer()
                    Group {
                        Button("驳回所选…", role: .destructive) { confirming = "reject" }
                        Button("通过所选…") { confirming = "approve" }.buttonStyle(.borderedProminent)
                    }.disabled(!selection.valid(in: room) || picked.count != selection.count || session.busy ||
                               submitting || note.trimmed.unicodeScalars.count > 250)
                }.controlSize(.large)
                .onChange(of: room.revision) { _ in
                    if !submitting { reconcile(room) }
                }
                .alert(confirming == "approve" ? "通过这 \(picked.count) 条任务？" : "驳回这 \(picked.count) 条任务？",
                       isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                       presenting: confirming) { action in
                    Button(action == "approve" ? "确认通过" : "确认驳回", role: action == "approve" ? nil : .destructive) {
                        submit(action)
                    }
                    Button("取消", role: .cancel) {}
                } message: { action in
                    let text = picked.prefix(8).map { "\(room.playerName($0.playerId)) · \($0.title)" }.joined(separator: "\n")
                    Text(text + (picked.count > 8 ? "\n另有 \(picked.count - 8) 条" : "") +
                         (action == "approve" ? "\n将按当前设置发放积分或卡片。" : "\n若任务已到期，原有处罚规则仍生效。"))
                }
            }
        }
        .padding(20).frame(minWidth: 540, idealWidth: 650, maxWidth: 820, minHeight: 450, idealHeight: 620, maxHeight: 840)
        .interactiveDismissDisabled(submitting)
    }

    private func row(_ item: RoomReview, room: RoomSnapshot) -> some View {
        let checked = selection.revisions[item.id] != nil
        return Panel {
            Toggle(isOn: Binding(get: { checked }, set: { on in
                selection.select(item, on: on, plan: room.planVersion ?? "")
                if selection.count == 0 { selectedOnly = false }
            })) {
                HStack(alignment: .firstTextBaseline) {
                    Text(room.playerName(item.playerId)).font(.headline)
                    Text(item.title)
                    Spacer()
                    if let task = room.tasks.first(where: { $0.id == item.taskId }) {
                        Text(task.rewardCardId.map { room.cardName($0) } ?? "\(task.points) 分")
                            .foregroundStyle(.secondary)
                    }
                }
            }.toggleStyle(.checkbox).disabled(submitting || (!checked && selection.count >= 50))
            ReviewEvidence(item: item, session: session).padding(.leading, 20)
        }
    }

    private func reconcile(_ room: RoomSnapshot) {
        if let warning = selection.reconcile(room) {
            change = warning
            confirming = nil
            if selection.count == 0 { selectedOnly = false }
        }
    }

    private func submit(_ action: String) {
        guard !submitting, let live = session.room,
              let body = selection.payload(in: live, decision: action, note: note) else {
            if let live = session.room { reconcile(live) }
            return
        }
        submitting = true
        let count = selection.count
        Task {
            let message = action == "approve" ? "已通过 \(count) 条任务。" : "已驳回 \(count) 条任务。"
            if await session.action("/v2/reviews/batch", body, success: message) {
                dismiss()
            } else {
                await session.refresh(showError: false)
                if let latest = session.room { reconcile(latest) }
            }
            submitting = false
        }
    }
}
#endif
