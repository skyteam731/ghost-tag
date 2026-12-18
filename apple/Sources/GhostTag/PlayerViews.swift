import PhotosUI
import SwiftUI
#if os(iOS)
import UIKit
#endif

private enum PlayerTab: Hashable {
    case game, tasks, cards, reviews, location
}

private func playerCountdown(_ seconds: Int) -> String {
    "\(seconds / 60) 分 \(seconds % 60) 秒"
}

private enum PlayerTaskFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case available = "可领取"
    case claimed = "待完成"
    case reviewing = "审核中"
    case due = "即将截止"
    case finished = "已结束"
    var id: Self { self }
}

enum PlayerTaskState: String {
    case available = "可领取"
    case claimed = "已领取"
    case draft = "有房间草稿"
    case localDraft = "有本机草稿"
    case returned = "已退回"
    case reviewing = "待审核"
    case approved = "已通过"
    case expired = "已截止"
    case closed = "审核已关闭"
    case ended = "比赛已结束"
    case unavailable = "当前不可领取"

    fileprivate func matches(_ filter: PlayerTaskFilter, dueSoon: Bool) -> Bool {
        switch filter {
        case .all: true
        case .available: self == .available
        case .claimed: [.claimed, .draft, .localDraft, .returned].contains(self)
        case .reviewing: self == .reviewing
        case .due: dueSoon && [.available, .claimed, .draft, .localDraft, .returned].contains(self)
        case .finished: [.approved, .expired, .closed, .ended].contains(self)
        }
    }
}

struct PlayerTaskRecommendation {
    let task: GameTask
    let state: PlayerTaskState
    private let timeUntilDeadline: TimeInterval

    var reason: String {
        switch state {
        case .localDraft: "继续本机草稿"
        case .draft: "继续房间草稿"
        case .returned: "根据审核意见继续修改"
        case .claimed: "已领取，可以继续完成"
        default: task.estimatedMinutes.flatMap { $0 > 0 ? "预计 \($0) 分钟，符合当前剩余时间" : nil }
            ?? "可以领取，暂无预计用时"
        }
    }

    static func pick(in room: RoomSnapshot, localDraftIDs: Set<String>, now: Date, receivedAt: Date) -> Self? {
        guard room.status == .active, room.viewer.active,
              room.viewer.role == .human || room.viewer.role == .ghost else { return nil }
        let elapsed = room.playerClockElapsed(at: now, receivedAt: receivedAt)
        let serverDate = RoomSnapshot.date(room.serverNow)?.addingTimeInterval(elapsed)
        let matchSeconds = room.deadline.flatMap(RoomSnapshot.date)
            .flatMap { end in serverDate.map { end.timeIntervalSince($0) } }
            ?? Double(room.remainingSeconds) - elapsed
        return room.tasks.compactMap { task -> Self? in
            guard task.published, task.eligible != false, task.teamTaken != true, task.expired != true else { return nil }
            let state = room.playerTaskState(task, hasLocalDraft: localDraftIDs.contains(task.id))
            guard [.localDraft, .draft, .returned, .claimed, .available].contains(state) else { return nil }
            let deadline = task.endsAt.flatMap(RoomSnapshot.date)
            let taskSeconds = deadline.flatMap { end in serverDate.map { end.timeIntervalSince($0) } } ?? .infinity
            let remaining = min(matchSeconds, taskSeconds)
            guard remaining > 0, task.estimatedMinutes.map({ $0 <= 0 || Double($0) * 60 <= remaining }) != false else { return nil }
            return Self(task: task, state: state, timeUntilDeadline: taskSeconds)
        }.min { $0.rank < $1.rank }
    }

    private var rank: (Int, Int, Int, TimeInterval, Int, String) {
        let hasWork = [.localDraft, .draft, .returned].contains(state)
        let estimate = task.estimatedMinutes.flatMap { $0 > 0 ? $0 : nil }
        return (hasWork ? 0 : 1, task.claimed ? 0 : 1, estimate == nil ? 1 : 0,
                timeUntilDeadline, estimate ?? .max, task.id)
    }
}

enum PlayerRedemptionAction: String {
    case draft, submit, delete
}

struct PlayerPlanSlot: Identifiable {
    let minute: Int
    let events: [PlanEvent]
    let startsAt: Date?
    let secondsAtSnapshot: TimeInterval

    var id: Int { minute }
    var heading: String { minute == 0 ? "开赛时" : "比赛第 \(minute) 分钟" }
}

private extension GameSession {
    var canReachRoom: Bool { syncState == "实时连接" || syncState == "自动同步" }
    var isPlayerStayActive: Bool { (room?.playerStaySeconds(elapsed: Date.now.timeIntervalSince(receivedAt)) ?? 0) > 0 }

    func setPlayerReady(_ ready: Bool) async {
        guard canReachRoom, !busy, let room, room.status == .waiting, room.viewer.active,
              let readyIDs = room.readyPlayerIds, readyIDs.contains(room.viewer.id) != ready else { return }
        await action("/v2/ready", ["ready": ready])
    }

    func claimPlayerTask(_ taskID: String) async {
        guard canReachRoom, !busy, let room, room.status == .active, room.viewer.active,
              !isPlayerStayActive,
              let task = room.tasks.first(where: { $0.id == taskID }), task.published,
              task.eligible != false, task.expired != true, !task.claimed else { return }
        await action("/tasks/\(taskID)/claim", success: "已领取任务。")
    }
}

extension RoomSnapshot {
    var playerPauseReference: Date? {
        guard status == .paused else { return nil }
        return pausedAt.flatMap(Self.date) ?? Self.date(serverNow)
    }

    func playerClockElapsed(at date: Date, receivedAt: Date) -> TimeInterval {
        status == .active ? max(0, date.timeIntervalSince(receivedAt)) : 0
    }

    var playerPlanSlots: [PlayerPlanSlot] {
        guard canConfigure, viewer.active else { return [] }
        let events: [PlanEvent]
        if let planEvents {
            events = planEvents
        } else if let nextWave, nextWave.minute > 0, nextWave.count > 0 {
            events = [PlanEvent(kind: "tasks", minute: nextWave.minute, inSeconds: nextWave.inSeconds,
                                startsAt: nil, title: nil, note: nil, taskCount: nextWave.count, details: nil)]
        } else {
            return []
        }
        let serverDate = status == .active ? Self.date(serverNow) : nil
        return Dictionary(grouping: events.filter { $0.minute >= 0 }, by: \.minute).map { minute, events in
            let startsAt = status == .active ? events.lazy.compactMap { $0.startsAt.flatMap(Self.date) }.first : nil
            let seconds = startsAt.flatMap { start in serverDate.map { start.timeIntervalSince($0) } }
                ?? Double(events.map(\.inSeconds).min() ?? 0)
            return PlayerPlanSlot(minute: minute, events: events, startsAt: startsAt, secondsAtSnapshot: seconds)
        }.sorted { $0.minute < $1.minute }
    }

    func playerPlanSeconds(for slot: PlayerPlanSlot, at date: Date, receivedAt: Date) -> Int {
        max(0, Int(ceil(slot.secondsAtSnapshot - playerClockElapsed(at: date, receivedAt: receivedAt))))
    }

    func playerStaySeconds(elapsed: TimeInterval) -> Int {
        guard [.active, .paused].contains(status) else { return 0 }
        let seconds: TimeInterval
        if let stayRemainingSeconds {
            seconds = Double(stayRemainingSeconds)
        } else if let end = stayUntil.flatMap(Self.date), let now = playerPauseReference ?? Self.date(serverNow) {
            seconds = end.timeIntervalSince(now)
        } else {
            return 0
        }
        return max(0, Int(ceil(seconds - (status == .active ? max(0, elapsed) : 0))))
    }

    func pausedTaskDeadlineSeconds(_ task: GameTask) -> Int? {
        guard (task.durationMinutes ?? 0) > 0, task.expired != true,
              let end = task.endsAt.flatMap(Self.date), let pause = playerPauseReference else { return nil }
        return max(0, Int(ceil(end.timeIntervalSince(pause))))
    }

    func playerTaskState(_ task: GameTask, hasLocalDraft: Bool) -> PlayerTaskState {
        let records = myTaskReviews(for: task.id)
        if records.contains(where: { $0.status == .approved }) { return .approved }
        if !status.acceptsDrafts {
            return records.contains(where: { $0.status == .pending }) ? .closed : .ended
        }
        if records.contains(where: { $0.status == .pending }) { return .reviewing }
        if task.expired == true { return .expired }
        if !task.published || task.eligible == false || task.teamTaken == true || !viewer.active { return .unavailable }
        if hasLocalDraft { return .localDraft }
        if records.contains(where: { $0.status == .draft }) { return .draft }
        if records.contains(where: { $0.status == .rejected }) { return .returned }
        if task.claimed { return .claimed }
        return status == .active ? .available : .unavailable
    }

    func playerHintCards(for task: GameTask, reviews: [RoomReview]) -> [MarketCard] {
        guard status == .active, viewer.active, viewer.role == .human || viewer.role == .ghost,
              task.published, task.eligible != false, task.teamTaken != true,
              task.claimed, task.expired != true, task.hintAvailable == true, task.hint == nil,
              !reviews.contains(where: { $0.status == .pending || $0.status == .approved }) else { return [] }
        let available = Set((inventory ?? []).filter { $0.quantity > 0 }.map(\.cardId))
        return (cards ?? []).filter { $0.effect == "taskHint" && available.contains($0.id) }
    }

    func editableRedemption(for cardID: String) -> RoomReview? {
        let records = reviewItems.filter { $0.kind == "redeem" && $0.cardId == cardID && $0.playerId == viewer.id }
        for status in [ReviewStatus.pending, .draft, .rejected] {
            if let item = records.first(where: { $0.status == status }) { return item }
        }
        return nil
    }

    func canEditRedemption(for cardID: String) -> Bool {
        guard manualCardReview == true, viewer.active, [.active, .paused].contains(status),
              viewer.role == .human || viewer.role == .ghost,
              let card = cards?.first(where: { $0.id == cardID }), card.effect?.isEmpty != false else { return false }
        return inventory?.contains { $0.cardId == cardID && $0.quantity > 0 } == true
    }

    func hasOtherPendingRedemption(for cardID: String, reviewID: String?) -> Bool {
        reviewItems.contains {
            $0.kind == "redeem" && $0.cardId == cardID && $0.playerId == viewer.id
                && $0.status == .pending && $0.id != reviewID
        }
    }

    func playerRedemptionRecord(id: String, cardID: String) -> RoomReview? {
        reviewItems.first { $0.id == id && $0.kind == "redeem" && $0.playerId == viewer.id && $0.cardId == cardID }
    }

    func playerRedemptionRequest(cardID: String, reviewID: String?, action: PlayerRedemptionAction,
                                 answer: String = "") -> [String: String]? {
        let record = reviewID.flatMap { playerRedemptionRecord(id: $0, cardID: cardID) }
        if reviewID != nil, record == nil { return nil }
        var request = ["kind": "redeem", "action": action.rawValue, "cardId": cardID]
        if let reviewID { request["id"] = reviewID }
        if action == .delete {
            guard viewer.active, [.active, .paused].contains(status), record?.status == .draft else { return nil }
            return request
        }
        let text = answer.trimmed
        guard canEditRedemption(for: cardID), record?.isEditable != false, text.unicodeScalars.count <= 1_000 else { return nil }
        if action == .submit {
            guard status == .active, !hasOtherPendingRedemption(for: cardID, reviewID: reviewID) else { return nil }
        }
        request["answer"] = text
        return request
    }
}

struct PlayerRoomView: View {
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    @State private var tab = PlayerTab.game
    @State private var tasksPath: [String] = []
    @State private var localTaskDraftIDs: Set<String> = []
    @State private var taskSearch = ""
    @State private var taskFilter = PlayerTaskFilter.all
    @State private var reviewPath: [String] = []
    @State private var requestLeave = false
    @State private var requestCapture = false
    @State private var notices: NoticesSelection?
    @State private var showAlerts = false
    @StateObject private var sampler = RoomLocationSampler()
    @State private var readNotices = Set<String>()
    @State private var chosenCard: MarketCard?
    @State private var activationCard: MarketCard?
    @State private var activationEffect: String?
    @State private var activationTarget: String?
    @State private var targetCard: MarketCard?
    @State private var redemptionCard: MarketCard?
    @State private var liveMapRoute: String?
    @State private var showLocalMap = false
    @State private var historyOptInWindow: String?
    @State private var expiredLocationSnapshot: Date?
    @State private var locationError: String?
    @State private var zoneLocationError: String?
    @State private var lastLocationAck: Date?
    @State private var sampling = false
    @State private var prefersBackgroundLocation = false
    @State private var manualLocationTask: Task<Void, Never>?
    @AppStorage("playerPendingLocationRevocations") private var pendingLocationRevocations = Data()
    @State private var sendingLocationRevocation = false
    @State private var locationRevocationAccepted = false
    @Environment(\.scenePhase) private var scenePhase

    private struct NoticesSelection: Identifiable {
        var id: String
    }

    private var opponents: [Player] {
        let target: GameRole = room.viewer.role == .human ? .ghost : .human
        return room.players.filter { $0.active && $0.role == target && $0.id != room.viewer.id }
    }

    private var playerTabs: some View {
        TabView(selection: $tab) {
            gameTab.tabItem { Label("赛况", systemImage: "rectangle.grid.2x2") }.tag(PlayerTab.game)
            tasksTab.tabItem { Label("任务", systemImage: "checklist") }.tag(PlayerTab.tasks)
            cardsTab.tabItem { Label("卡片", systemImage: "rectangle.on.rectangle.angled") }.tag(PlayerTab.cards)
            reviewsTab.tabItem { Label("审核", systemImage: "checkmark.seal") }.tag(PlayerTab.reviews)
            locationTab.tabItem { Label("位置共享", systemImage: "location") }.tag(PlayerTab.location)
        }
        .tint(.primary)
        .safeAreaInset(edge: .top, spacing: 0) {
            if tab != .location || liveMapRoute == nil { locationShortcut }
        }
        .confirmationDialog("离开当前房间？", isPresented: $requestLeave, titleVisibility: .visible) {
            Button("离开房间", role: .destructive) { Task { await session.action("/leave") } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("离开后，本机的未提交草稿会删除。")
        }
        .confirmationDialog(chosenCard?.title ?? "购买卡片", isPresented: Binding(
            get: { chosenCard != nil }, set: { if !$0 { chosenCard = nil } }
        ), titleVisibility: .visible, presenting: chosenCard) { card in
            Button(card.status == .waitlist ? "申请候补" : "确认购买") {
                Task { await session.action("/v2/cards/\(card.id)/purchase", success: card.status == .waitlist ? "候补已送审。" : "购卡成功。") }
            }
            Button("取消", role: .cancel) {}
        } message: { card in
            if card.status == .waitlist {
                Text("当前价格 \(card.price) 分。主持人通过时按当时的卡价扣除个人积分，本队总分随实际扣分调整。")
            } else if card.price == 0 {
                Text("这张卡免费，确认后将加入卡包。")
            } else {
                Text("购买将扣除 \(card.price) 点个人积分，本队总分也会相应减少。")
            }
        }
    }

    var body: some View {
        playerTabs
        .confirmationDialog("选择目标玩家", isPresented: Binding(get: { targetCard != nil }, set: { if !$0 { targetCard = nil } }), titleVisibility: .visible, presenting: targetCard) { card in
            ForEach(opponents) { player in
                Button(player.nickname) {
                    activationCard = card
                    activationEffect = "stay3"
                    activationTarget = player.id
                }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("选择一名当前在场的对手。") }
        .confirmationDialog("确认使用卡片？", isPresented: Binding(get: { activationCard != nil }, set: { if !$0 { activationCard = nil; activationEffect = nil; activationTarget = nil } }), titleVisibility: .visible, presenting: activationCard) { card in
            Button("确认使用") {
                guard let effect = activationEffect,
                      let quantity = room.inventory?.first(where: { $0.cardId == card.id })?.quantity else { return }
                var body: [String: Any] = ["playEffect": effect, "expectedCardQuantity": quantity]
                if effect == "stay3", let target = activationTarget { body["targetId"] = target }
                Task { await session.action("/v2/cards/\(card.id)/activate", body, success: "卡片已使用。") }
                activationCard = nil
            }
            Button("取消", role: .cancel) {}
        } message: { card in if let target = room.players.first(where: { $0.id == activationTarget }) {
            Text("将暂停 \(target.nickname) 领取和送审任务 3 分钟。")
        } else { Text("将使用「\(card.title)」。此操作无法撤回。") } }
        .sheet(isPresented: $requestCapture) { CaptureSheet(session: session) }
        .sheet(item: $redemptionCard) { card in
            PlayerRedemptionSheet(session: session, cardID: card.id)
        }
        .sheet(item: $notices) { selection in noticesSheet(selection) }
        .sheet(isPresented: $showAlerts) { RoomAlertSettings() }
        .task(id: locationRun) { await updateLocation() }
        .onAppear {
            loadLocalTaskDrafts()
            completeRevocationIfConfirmed()
            updateBackgroundMode()
        }
        .onChange(of: tab) { _ in loadLocalTaskDrafts() }
        .onChange(of: tasksPath) { _ in loadLocalTaskDrafts() }
        .onChange(of: room.tasks.map(\.id)) { _ in loadLocalTaskDrafts() }
        .onChange(of: locationRun) { _ in updateBackgroundMode() }
        .onChange(of: room.revision) { _ in completeRevocationIfConfirmed() }
        .onChange(of: liveMapIdentity) { identity in
            if liveMapRoute != identity { liveMapRoute = nil }
        }
        .onChange(of: room.liveWindowId) { _ in
            historyOptInWindow = nil
            lastLocationAck = nil
            locationError = nil
        }
        .task(id: session.receivedAt) { await expireLiveMap() }
        .task(id: session.canReachRoom) {
            if session.canReachRoom, isLocationStopPending, !session.busy {
                await revokeSharedLocation()
            }
        }
        .onDisappear {
            manualLocationTask?.cancel()
            sampler.setBackgroundUpdates(false, highAccuracy: false)
        }
    }

    private var gameTab: some View {
        NavigationStack {
            RoomScroll {
                RoomSummary(room: room, receivedAt: session.receivedAt)
                if let result = room.result { ResultPanel(result: result) }
                SessionFeedback(session: session)
                planPanel
                stayPanel
                TimelineView(.periodic(from: .now, by: 1)) { tick in
                    let candidate = PlayerTaskRecommendation.pick(in: room, localDraftIDs: localTaskDraftIDs,
                                                                  now: tick.date, receivedAt: session.receivedAt)
                    nextTaskPanel(candidate)
                    draftTaskPanel(excluding: candidate?.task.id)
                    todoPanel(excluding: candidate?.task.id)
                }
                identity
                if room.viewer.role == .ghost, [.active, .paused].contains(room.status) {
                    Panel {
                        Button("报告抓捕", systemImage: "flag") { requestCapture = true }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            .disabled(session.busy)
                        if room.status == .paused {
                            Text("暂停期间可编辑草稿，恢复后再提交。").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                roster
            }
            .navigationTitle("赛况")
            .toolbar {
                Button {
                    openNotices()
                } label: {
                    Image(systemName: unreadNotices ? "bell.badge" : "bell")
                }
                .accessibilityLabel(unreadNotices ? "公告，有未读" : "公告")
                Menu {
                    Button("刷新赛况", systemImage: "arrow.clockwise") { Task { await session.refresh() } }
                    Button("本机通知设置", systemImage: "bell") { showAlerts = true }
                    Button("离开房间", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { requestLeave = true }
                        .disabled(session.busy)
                } label: {
                    Label("房间操作", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }.accessibilityLabel("房间操作")
            }
        }
    }

    @ViewBuilder
    private func nextTaskPanel(_ candidate: PlayerTaskRecommendation?) -> some View {
        if room.viewer.active {
            switch room.status {
            case .waiting:
                Panel {
                    SectionTitle("等待开赛")
                    Text("开赛后会公布你的阵营。")
                    if let readyIDs = room.readyPlayerIds {
                        let isReady = readyIDs.contains(room.viewer.id)
                        Button(isReady ? "取消准备" : "我准备好了", systemImage: isReady ? "xmark.circle" : "checkmark.circle") {
                            Task { await session.setPlayerReady(!isReady) }
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(session.busy || !session.canReachRoom)
                    }
                }
            case .active:
                let pending = room.reviewItems.filter { $0.kind == "task" && $0.status == .pending }
                Panel {
                    SectionTitle("下一步")
                    if !pending.isEmpty {
                        Text("已送审 · \(pending.count) 项任务等待主持人审核。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let candidate {
                        Text(candidate.task.title).font(.headline)
                        Text(candidate.reason).font(.callout).foregroundStyle(.secondary)
                        if let cardID = candidate.task.rewardCardId {
                            Label("奖励卡 · \(room.cardName(cardID))", systemImage: "gift").font(.callout)
                        } else if candidate.task.points > 0 {
                            Text("奖励 · \(candidate.task.points) 积分").font(.callout).foregroundStyle(.secondary)
                        }
                        if !candidate.task.claimed && candidate.state == .available {
                            Button("领取任务", systemImage: "plus.circle") {
                                Task { await session.claimPlayerTask(candidate.task.id) }
                            }.buttonStyle(.borderedProminent).controlSize(.large)
                                .disabled(session.busy || !session.canReachRoom || session.isPlayerStayActive)
                            if session.isPlayerStayActive { Text("滞留中，可先查看任务说明。").font(.callout) }
                            Button("查看任务说明") { openTask(candidate.task.id) }
                                .buttonStyle(.bordered).controlSize(.large)
                            if !session.canReachRoom {
                                Text("重新同步房间后即可领取。").font(.callout).foregroundStyle(.secondary)
                            }
                        } else {
                            Button(candidate.state == .localDraft || candidate.state == .draft ? "打开草稿" : "继续任务",
                                   systemImage: "arrow.right") { openTask(candidate.task.id) }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                        }
                    } else if pending.isEmpty {
                        Text(room.tasks.contains(where: \.published) ? "目前没有适合当前剩余时间的推荐任务。" : "等待发布任务。")
                            .foregroundStyle(.secondary)
                        Button("查看任务列表", systemImage: "checklist") { openTask() }
                            .buttonStyle(.bordered).controlSize(.large)
                    }
                    if !pending.isEmpty {
                        Button("查看审核", systemImage: "checkmark.seal") {
                            reviewPath = pending.count == 1 ? pending.map(\.id) : []
                            tab = .reviews
                        }.buttonStyle(.bordered).controlSize(.large)
                    }
                }
            case .paused:
                Panel {
                    SectionTitle("比赛已暂停")
                    Text("可以先读任务说明、准备凭证。恢复比赛后可领取任务或提交审核。")
                    Button("查看任务", systemImage: "checklist") { openTask() }
                        .buttonStyle(.bordered).controlSize(.large)
                }
            case .settling:
                Panel {
                    SectionTitle("等待结算")
                    Text("主持人正在核查抓捕报告。赛果公布后会显示在这里。")
                }
            case .ended:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private var planPanel: some View {
        if room.canConfigure, room.viewer.active {
            Panel {
                SectionTitle("比赛计划")
                if let slot = room.playerPlanSlots.first {
                    PlayerPlanSlotView(room: room, slot: slot, receivedAt: session.receivedAt)
                } else {
                    Text("暂无后续安排。").foregroundStyle(.secondary)
                }
                NavigationLink {
                    PlayerPlanView(session: session)
                } label: {
                    Label("查看完整计划", systemImage: "calendar")
                }
                .buttonStyle(.bordered).controlSize(.large)
            }
        }
    }

    @ViewBuilder
    private func draftTaskPanel(excluding taskID: String?) -> some View {
        if room.status == .active || room.status == .paused {
            let drafts = room.tasks.filter { task in
                guard task.id != taskID, task.published else { return false }
                let records = room.myTaskReviews(for: task.id)
                return !records.contains { $0.status == .approved || $0.status == .pending }
                    && (localTaskDraftIDs.contains(task.id) || records.contains { $0.status == .draft })
            }
            if !drafts.isEmpty {
                Panel {
                    SectionTitle("任务草稿")
                    ForEach(drafts) { task in
                        Button(task.title, systemImage: "doc.text") { openTask(task.id) }
                            .frame(minHeight: 44)
                    }
                }
            }
        }
    }

    private func loadLocalTaskDrafts() {
        localTaskDraftIDs = Set(room.tasks.lazy.filter { task in
            let local = session.draft(for: task.id)
            return local.editedLocally == true || !local.answer.isEmpty || local.photo != nil || local.removedPhoto == true
        }.map(\.id))
    }

    @ViewBuilder
    private var stayPanel: some View {
        if room.playerStaySeconds(elapsed: 0) > 0 {
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let seconds = room.playerStaySeconds(elapsed: tick.date.timeIntervalSince(session.receivedAt))
                if seconds > 0 {
                    Panel {
                        SectionTitle("暂缓领取和送审任务")
                        Text(room.status == .paused ? "暂停中 · 剩余 \(playerCountdown(seconds))"
                             : "滞留还剩 \(playerCountdown(seconds))")
                            .monospacedDigit()
                        Text("可以移动和保存草稿。").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func openTask(_ id: String? = nil) {
        if let id {
            tasksPath = [id]
        } else {
            tasksPath = []
            taskSearch = ""
            taskFilter = .all
        }
        tab = .tasks
    }

    private func showNextStep() {
        tasksPath = []
        tab = .game
    }

    @ViewBuilder
    private func todoPanel(excluding taskID: String?) -> some View {
        let todos = (room.todos ?? []).filter { taskID == nil || $0.kind != "task" || $0.targetId != taskID }
        if taskID == nil || !todos.isEmpty {
            Panel {
                SectionTitle("待办")
                if todos.isEmpty { Text("暂时没有待处理事项。").foregroundStyle(.secondary) }
                ForEach(todos) { item in
                    Button { openTodo(item) } label: {
                        HStack(alignment: .center, spacing: 12) {
                            Image(systemName: todoIcon(item.kind)).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.headline)
                                if !item.detail.isEmpty {
                                    Text(item.detail).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if item.id != todos.last?.id { Divider() }
                }
            }
        }
    }

    private func todoIcon(_ kind: String) -> String {
        ["task": "checklist", "announcement": "megaphone", "review": "checkmark.seal",
         "location": "location", "card": "rectangle.on.rectangle.angled", "result": "flag.checkered"][kind] ?? "arrow.right"
    }

    private func openTodo(_ item: RoomTodo) {
        switch item.kind {
        case "task": openTask(item.targetId)
        case "announcement": openNotices(item.targetId)
        case "review":
            if let id = item.targetId { reviewPath = [id] }
            tab = .reviews
        case "location": tab = .location
        case "card": tab = .cards
        case "result":
            tab = .game
            notices = NoticesSelection(id: "__result")
        default: break
        }
    }

    private var tasksTab: some View {
        let tasks = filteredTasks
        return NavigationStack(path: $tasksPath) {
            RoomScroll {
                Panel {
                    TextField("搜索标题、标签或任务内容", text: $taskSearch)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("搜索任务")
                    Picker("任务状态", selection: $taskFilter) {
                        ForEach(PlayerTaskFilter.allCases) { option in Text(option.rawValue).tag(option) }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                }
                if tasks.isEmpty {
                    Panel {
                        Text(emptyTaskMessage).foregroundStyle(.secondary)
                        if !room.tasks.isEmpty {
                            Button("重置筛选") { taskSearch = ""; taskFilter = .all }.controlSize(.large)
                        }
                    }
                }
                ForEach(tasks) { task in
                    NavigationLink(value: task.id) {
                        Panel {
                            TaskCardText(task: task, reward: task.rewardCardId.map(room.cardName),
                                         pausedDeadlineSeconds: room.pausedTaskDeadlineSeconds(task))
                            HStack {
                                StatusPill(text: taskState(task).rawValue)
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                            }
                        }.foregroundStyle(.primary)
                    }.buttonStyle(.plain)
                }
            }
            .navigationTitle("任务")
            .navigationDestination(for: String.self) { taskID in
                PlayerTaskView(session: session, taskID: taskID, onNextStep: showNextStep)
            }
        }
    }

    private var emptyTaskMessage: String {
        if room.tasks.isEmpty { return "等待主持人发布任务。" }
        if taskFilter == .due && taskSearch.trimmed.isEmpty { return "未来 5 分钟内暂无待完成的任务截止。" }
        return "没有符合搜索或筛选条件的任务。"
    }

    private var filteredTasks: [GameTask] {
        let query = taskSearch.trimmed
        let serverNow = taskFilter == .due ? RoomSnapshot.date(room.serverNow) : nil
        let matches = room.tasks.filter { task in
            let fields = [task.title, task.categoryLabel, task.prompt] + (task.tags ?? [])
            let found = query.isEmpty || fields.contains { $0.localizedStandardContains(query) }
            let dueSoon: Bool
            if let pausedSeconds = room.pausedTaskDeadlineSeconds(task) {
                dueSoon = pausedSeconds > 0 && pausedSeconds <= 300
            } else if let serverNow, let deadline = task.endsAt.flatMap(RoomSnapshot.date) {
                let seconds = deadline.timeIntervalSince(serverNow)
                dueSoon = seconds > 0 && seconds <= 300
            } else {
                dueSoon = false
            }
            return task.published && found && taskState(task).matches(taskFilter, dueSoon: dueSoon)
        }
        if taskFilter == .due {
            return matches.sorted {
                ($0.endsAt.flatMap(RoomSnapshot.date) ?? .distantFuture) < ($1.endsAt.flatMap(RoomSnapshot.date) ?? .distantFuture)
            }
        }
        return matches
    }

    private var cardsTab: some View {
        NavigationStack {
            RoomScroll {
                SessionFeedback(session: session)
                Panel {
                    SectionTitle("我的卡片")
                    if room.inventory?.isEmpty != false { Text("还没有卡片。").foregroundStyle(.secondary) }
                    ForEach(room.inventory ?? [], id: \.cardId) { item in
                        HStack {
                            Text(room.cardName(item.cardId))
                            Spacer()
                            Text("× \(item.quantity)").monospacedDigit()
                        }
                        if let card = room.cards?.first(where: { $0.id == item.cardId }) {
                            if let effect = card.effect, ["skipShare", "bonus3", "stay3"].contains(effect), item.quantity > 0 {
                                Button("使用 · \(activationName(effect))") {
                                    if effect == "stay3" { targetCard = card }
                                    else { activationCard = card; activationEffect = effect; activationTarget = nil }
                                }
                                .buttonStyle(.bordered).disabled(session.busy || room.status != .active || !room.viewer.active
                                    || (effect == "skipShare" && (room.skipShareActive == true || room.skipSharePending == true))
                                    || (effect == "stay3" && opponents.isEmpty))
                            } else if room.canEditRedemption(for: card.id) {
                                redemptionButton(card)
                            }
                        }
                    }
                    if room.skipSharePending == true { Text("免共享卡已生效：你下一次入选时将跳过整轮公开共享。") }
                    if room.skipShareActive == true { Text("当前处于免公开共享状态，位置上报已暂停；区域核验授权仍独立生效。") }
                }
                SectionTitle("卡片目录 · \(room.viewer.score ?? 0) 积分")
                if room.cards?.isEmpty != false { Panel { Text("主持人尚未添加卡片。").foregroundStyle(.secondary) } }
                ForEach(room.cards ?? []) { card in
                    Panel {
                        HStack(alignment: .top) {
                            Text(card.title).font(.headline)
                            Spacer()
                            StatusPill(text: cardStatus(card.status).0, symbol: cardStatus(card.status).1)
                        }
                        if !card.description.isEmpty { Text(card.description) }
                        let pending = room.reviewItems.contains { $0.kind == "purchase" && $0.cardId == card.id && $0.status == .pending }
                        Text("\(card.price) 积分").font(.callout).foregroundStyle(.secondary)
                        if card.status == .blocked {
                            Text("这张卡暂不能购买或申请候补。").font(.callout).foregroundStyle(.secondary)
                        }
                        if card.status != .blocked {
                            Button(pending ? "候补审核中" : card.status == .waitlist ? "申请候补" : "购买") { chosenCard = card }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                                .disabled(!mayBuy(card) || pending)
                            if !pending && (room.viewer.score ?? 0) < card.price {
                                Text("个人积分不足。").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }.navigationTitle("卡片")
        }
    }

    private func redemptionButton(_ card: MarketCard) -> some View {
        let record = room.editableRedemption(for: card.id)
        let title = switch record?.status {
        case .pending: "查看用卡审核"
        case .draft: "编辑用卡草稿"
        case .rejected: "修改用卡申请"
        default: "申请使用"
        }
        return Button(title, systemImage: record?.status == .pending ? "checkmark.seal" : "paperplane") {
            if let record, record.status == .pending {
                reviewPath = [record.id]
                tab = .reviews
            } else {
                redemptionCard = card
            }
        }
        .buttonStyle(.bordered)
        .disabled(session.busy)
    }

    private func cardStatus(_ status: CardAvailability) -> (String, String) {
        switch status {
        case .available: ("可直接购买", "checkmark")
        case .waitlist: ("可申请候补", "hourglass")
        case .blocked: ("暂不可获取", "slash.circle")
        }
    }

    private func activationName(_ effect: String) -> String {
        switch effect { case "skipShare": "免公开共享"; case "bonus3": "奖励 3 分"; case "stay3": "对手滞留 3 分钟"; default: effect }
    }

    private func mayBuy(_ card: MarketCard) -> Bool {
        room.status == .active && room.viewer.active && !session.busy && (room.viewer.score ?? 0) >= card.price
    }

    private var reviewsTab: some View {
        NavigationStack(path: $reviewPath) {
            RoomScroll {
                SessionFeedback(session: session)
                if room.reviewItems.isEmpty { Panel { Text("暂无审核记录。").foregroundStyle(.secondary) } }
                ForEach(room.reviewItems) { item in
                    NavigationLink(value: item.id) {
                        Panel {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.title).font(.headline)
                                    Text(item.kindLabel).font(.callout).foregroundStyle(.secondary)
                                }
                                Spacer()
                                StatusPill(text: item.status.label)
                                Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                            }
                        }.foregroundStyle(.primary)
                    }.buttonStyle(.plain)
                }
            }
            .navigationTitle("审核")
            .navigationDestination(for: String.self) { id in
                PlayerReviewView(session: session, reviewID: id, onNextStep: showNextStep)
            }
        }
    }

    private var locationTab: some View {
        NavigationStack {
            RoomScroll {
                SessionFeedback(session: session)
                if supportsLiveTracking, let sharing = room.locationSharing, sharing.sharingDisabled != true {
                    liveStatusCard(sharing)
                }
                Panel {
                    SectionTitle("共享设置")
                    if room.locationSharing?.sharingDisabled == true {
                        Text("主持人已关闭本局位置共享。")
                        Button("仅本机地图", systemImage: "map") { showLocalMap = true }
                            .buttonStyle(.bordered).controlSize(.large)
                    } else if supportsLiveTracking {
                        Toggle("自动共享", isOn: consent(scope: "liveAuto"))
                            .disabled(session.busy || !room.canConfigure || isLocationStopPending)
                        Text("比赛中每 30 秒仅向主持人发送位置。入选后自动加入，每 5 秒向\(liveAudience)共享。自动加入默认不留存回看。")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if room.locationSharing?.enabled == true {
                        if room.locationSharing?.publicationMode != nil {
                            Text("主持人请求全场共享位置。你可以手动发送一次，或开启自动回传给主持人。")
                            Toggle("允许全场看到我的共享位置", isOn: consent(scope: "public"))
                                .disabled(session.busy || !locationPhase || isLocationStopPending)
                            Text(room.locationSharing?.publicActive == true ? "全场展示已开启" : "全场展示已关闭")
                                .font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("主持人与同阵营队友可以看到你共享的最新位置。")
                        }
                        Toggle("每 \(room.locationSharing?.intervalMinutes ?? 1) 分钟自动共享", isOn: consent(scope: "auto"))
                            .disabled(session.busy || !locationPhase || isLocationStopPending)
                    }
                    if isLocationStopPending {
                        Text(isRoundExitPending ? "本机已暂停发送位置，等待服务器确认退出本轮。" : "本机已停止发送共享位置，等待服务器撤回。区域核验授权单独管理。")
                            .font(.callout).foregroundStyle(.secondary)
                        Button(isRoundExitPending ? "重试退出本轮" : "重试撤回位置") { Task { await revokeSharedLocation() } }
                            .disabled(sendingLocationRevocation || session.busy)
                        if isRoundExitPending {
                            Button("停止共享并撤回位置", role: .destructive) { stopSharedLocation() }
                        }
                    } else if hasSharedLocation(in: room) {
                        Button("停止共享并撤回位置", role: .destructive) { stopSharedLocation() }
                    }
                    if let manualMode = manualSharingMode(in: room) {
                        Button("立即发送当前位置", systemImage: "location.circle") {
                            manualLocationTask?.cancel()
                            manualLocationTask = Task { await sampleAndSend(mode: manualMode, checkZone: false, manual: true) }
                        }.buttonStyle(.borderedProminent).controlSize(.large)
                            .disabled(session.busy || sampling)
                    }
                    if (room.penalties ?? []).contains(where: { $0.status == "active" }) {
                        Toggle("核验区域处罚", isOn: consent(scope: "penalty")).disabled(session.busy || room.status != .active)
                        Text("核验使用临时定位。它不会把位置加入共享地图。").font(.callout).foregroundStyle(.secondary)
                    }
                    #if os(iOS)
                    if mayShareAutomatically || room.penaltyLocationConsent == true {
                        Toggle("允许锁屏及后台继续定位", isOn: $prefersBackgroundLocation)
                        Text("由 iOS 调度，锁屏与低电量时可能延迟。强制退出应用后停止。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    #endif
                    locationDeliveryStatus
                    if let zoneLocationError {
                        Label("区域核验未发送：\(zoneLocationError)", systemImage: "exclamationmark.circle")
                            .font(.callout)
                    }
                }
                RoomLocationContent(room: room, showMap: !supportsLiveTracking, receivedAt: session.receivedAt)
            }
            .navigationTitle("位置共享")
            .navigationDestination(isPresented: Binding(
                get: { liveMapRoute != nil }, set: { if !$0 { liveMapRoute = nil } }
            )) {
                if let liveMapRoute, liveMapRoute == liveMapIdentity { liveMapPage }
            }
            .navigationDestination(isPresented: $showLocalMap) {
                RoomScroll {
                    RoomLocationContent(room: room, showPenalties: false, localOnly: true)
                }
                .navigationTitle("仅本机地图")
            }
        }
    }

    private var liveAudience: String {
        room.locationSharing?.audienceRule == "reciprocal" ? "本轮参与者和主持人" : "本房间的玩家和主持人"
    }

    private var liveMapExpiry: Date? { room.liveMapExpiry(receivedAt: session.receivedAt) }

    private var liveMapExpired: Bool {
        guard let liveMapExpiry else { return false }
        return expiredLocationSnapshot == session.receivedAt || liveMapExpiry <= .now
    }

    private func expireLiveMap() async {
        guard let expiry = liveMapExpiry else { return }
        let stamp = session.receivedAt
        do { try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow))) }
        catch { return }
        guard !Task.isCancelled, stamp == session.receivedAt else { return }
        expiredLocationSnapshot = stamp
        liveMapRoute = nil
    }

    private var liveMapIdentity: String? {
        guard expiredLocationSnapshot != session.receivedAt, !isLocationStopPending else { return nil }
        return room.liveMapIdentity(receivedAt: session.receivedAt)
    }

    private func liveStatusCard(_ sharing: LocationSettings) -> some View {
        Panel {
            LiveLocationStatus(room: room, sharing: sharing, receivedAt: session.receivedAt, expired: liveMapExpired)
            if room.skipSharePending == true {
                Text("下次入选时免公开共享。").font(.callout)
            }
            if room.skipShareActive == true {
                Label("本轮免共享，已暂停位置上报。区域核验授权不变。", systemImage: "location.slash")
                    .font(.callout)
            }
            if liveMapExpiry != nil, !liveMapExpired, !isLocationStopPending {
                if room.liveLocationJoined == true {
                    Label("已加入本轮 · 每 5 秒共享", systemImage: "checkmark.circle")
                    mapButton("查看共享地图")
                    if room.liveAutoConsent == true {
                        Text("退出本轮后，仍每 30 秒向主持人发送位置。").font(.callout).foregroundStyle(.secondary)
                    }
                    exitRoundButton
                } else {
                    if room.liveLocationEligible == false {
                        Text("你不在本轮共享名单中。")
                    } else if room.skipShareActive != true {
                        Text("加入后，每 5 秒向\(liveAudience)共享位置。").font(.callout)
                        if sharing.retainLastPoint == true, let window = room.liveWindowId {
                            historyOption(window: window, joined: false)
                        }
                        Button {
                            let history = sharing.retainLastPoint == true && historyOptInWindow != nil && historyOptInWindow == room.liveWindowId
                            Task { await joinLiveWindow(history: history, openMap: true) }
                        } label: {
                            Label("加入位置共享", systemImage: "location.fill").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(session.busy || !session.canReachRoom)
                    }
                    if liveMapIdentity != nil {
                        mapButton("只看地图")
                    } else if sharing.audienceRule == "reciprocal" && room.skipShareActive != true {
                        Text("加入本轮并成功发送位置后，才能查看他人的位置。").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if room.liveLocationJoined == true, sharing.retainLastPoint == true, let window = room.liveWindowId {
                    historyOption(window: window, joined: true)
                }
            }
        }
    }

    private func historyOption(window: String, joined: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("允许主持人回看本轮最后公开位置", isOn: Binding(
                get: { joined ? room.historyConsent == true : historyOptInWindow == window },
                set: { enabled in
                    if joined { Task { await joinLiveWindow(history: enabled, openMap: false) } }
                    else { historyOptInWindow = enabled ? window : nil }
                }
            ))
            .disabled(session.busy || (joined && !session.canReachRoom))
            Text("仅主持人可回看，赛后 24 小时删除。退出本轮会移除本轮记录。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func joinLiveWindow(history: Bool, openMap: Bool) async {
        guard !isLocationStopPending, !liveMapExpired, let current = session.room,
              current.code == room.code, current.viewer.id == room.viewer.id, current.liveWindowId == room.liveWindowId,
              current.status == .active, current.locationSharing?.publicActive == true,
              current.liveLocationJoined == true || openMap else { return }
        var request: [String: Any] = ["enabled": openMap || history, "scope": openMap ? "liveJoin" : "liveHistory"]
        if let id = current.liveWindowId {
            request["windowId"] = id
            if openMap && current.locationSharing?.retainLastPoint == true { request["historyConsent"] = history }
        }
        guard await session.action("/v2/location/consent", request), !isLocationStopPending,
              let latest = session.room, latest.code == room.code, latest.viewer.id == room.viewer.id,
              latest.liveWindowId == room.liveWindowId, latest.liveLocationJoined == true,
              let identity = latest.liveMapIdentity(receivedAt: session.receivedAt) else { return }
        historyOptInWindow = nil
        if openMap { liveMapRoute = identity }
    }

    private func mapButton(_ title: String) -> some View {
        Button { liveMapRoute = liveMapIdentity } label: {
            Label(title, systemImage: "map").frame(maxWidth: .infinity)
        }
        .controlSize(.large).buttonStyle(.bordered)
    }

    private var exitRoundButton: some View {
        Button("退出本轮共享", role: .destructive) { stopSharedLocation(roundOnly: true) }
            .frame(minHeight: 44)
            .accessibilityHint(room.liveAutoConsent == true ? "退出后仍每 30 秒向主持人发送位置" : "退出后不再发送本轮共享位置")
    }

    private var liveMapPage: some View {
        RoomScroll {
            HStack {
                Button("返回", systemImage: "chevron.left") { liveMapRoute = nil }.frame(minHeight: 44)
                Spacer()
                if room.liveLocationJoined == true { exitRoundButton }
            }
            Text("共享受众 · \(locationAudience)").font(.callout).foregroundStyle(.secondary)
            SessionFeedback(session: session)
            if room.liveLocationJoined == true, !room.canDisplaySharedPlayers {
                Label("等待本轮有效定位，暂时只能查看自己的位置。", systemImage: "location.circle")
                    .font(.callout)
            }
            RoomLocationContent(room: room, showPenalties: false, receivedAt: session.receivedAt)
            if room.liveLocationJoined == true {
                Panel {
                    locationDeliveryStatus
                    if room.liveAutoConsent == true {
                        Text("退出本轮后，仍每 30 秒向主持人发送位置。").font(.callout)
                    }
                    Button("停止共享并撤回位置", role: .destructive) { stopSharedLocation() }
                        .frame(minHeight: 44)
                }
            }
        }
        .navigationTitle("共享地图")
        .toolbar {
            if room.liveLocationJoined == true {
                Button("退出本轮", role: .destructive) { stopSharedLocation(roundOnly: true) }
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var locationShortcut: some View {
        Button {
            liveMapRoute = nil
            tab = .location
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "location").accessibilityHidden(true)
                Text(room.locationSharing?.sharingDisabled == true ? "位置共享已关闭" : "共享受众 · \(locationAudience)")
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .padding(.horizontal, 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("打开位置共享设置和地图")
        .background(.regularMaterial)
    }

    @ViewBuilder
    private var locationDeliveryStatus: some View {
        if sampling && !isLocationStopPending { ProgressView("正在获取并发送位置…") }
        if locationPhase, !isLocationStopPending, let lastLocationAck {
            Label {
                Text("上次服务器确认 \(lastLocationAck, format: .dateTime.hour().minute().second())")
            } icon: { Image(systemName: "checkmark.circle") }
                .font(.callout).foregroundStyle(.secondary)
        } else if mayShareAutomatically {
            Text("等待服务器确认第一次回传。").font(.callout).foregroundStyle(.secondary)
        }
        if locationPhase, !isLocationStopPending, let locationError {
            Label("位置未发送：\(locationError)", systemImage: "exclamationmark.circle")
                .font(.callout)
        }
    }

    private var locationAudience: String {
        if isLocationStopPending { return isRoundExitPending ? "本机已暂停，等待退出本轮" : "本机已停止，等待撤回" }
        guard locationPhase else { return "未共享给其他人" }
        if supportsLiveTracking {
            switch sharingMode {
            case "live": return liveAudience
            case "background": return "仅主持人"
            default: return "未共享给其他人"
            }
        }
        guard room.locationSharing?.enabled == true, room.locationConsent == true
                || room.positions?.contains(where: { $0.id == room.viewer.id }) == true else { return "未共享给其他人" }
        if room.locationSharing?.publicationMode == nil { return "同队玩家与主持人" }
        if room.locationSharing?.publicActive == true && room.publicLocationConsent == true {
            return "本房间的玩家与主持人"
        }
        return "仅主持人"
    }

    private var locationPhase: Bool { isLocationActive(room) }

    private func isLocationActive(_ state: RoomSnapshot) -> Bool {
        state.viewer.active && (state.status == .active || (state.status == .paused && state.locationSharing?.liveTracking != true))
    }

    private var locationStopKey: String { "\(session.saved?.host ?? "")\n\(room.code)\n\(room.viewer.id)" }

    private var pendingLocationStopKeys: Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: pendingLocationRevocations)) ?? []
    }

    private var roundStopPrefix: String { locationStopKey + "\nround:" }
    private var roundStopKey: String { roundStopPrefix + (room.liveWindowId ?? "legacy") }
    private var isRoundExitPending: Bool { pendingLocationStopKeys.contains(roundStopKey) }
    private var isLocationStopPending: Bool { pendingLocationStopKeys.contains(locationStopKey) || isRoundExitPending }

    private func setLocationStopPending(_ pending: Bool, roundOnly: Bool = false) {
        var keys = pendingLocationStopKeys.filter { !$0.hasPrefix(roundStopPrefix) }
        if pending { keys.insert(roundOnly ? roundStopKey : locationStopKey) }
        else { keys.remove(locationStopKey) }
        if let encoded = try? JSONEncoder().encode(keys) { pendingLocationRevocations = encoded }
    }

    private func hasSharedLocation(in state: RoomSnapshot) -> Bool {
        state.liveAutoConsent == true || state.liveLocationJoined == true || state.locationConsent == true ||
            state.publicLocationConsent == true || state.positions?.contains(where: { $0.id == state.viewer.id }) == true
    }

    private func stopSharedLocation(roundOnly: Bool = false) {
        liveMapRoute = nil
        historyOptInWindow = nil
        setLocationStopPending(true, roundOnly: roundOnly)
        locationRevocationAccepted = false
        manualLocationTask?.cancel()
        lastLocationAck = nil
        locationError = nil
        updateBackgroundMode()
        Task { await revokeSharedLocation() }
    }

    private func revokeSharedLocation() async {
        guard isLocationStopPending, !sendingLocationRevocation, !session.busy else { return }
        sendingLocationRevocation = true
        defer { sendingLocationRevocation = false }
        var body: [String: Any] = ["enabled": false]
        let roundOnly = isRoundExitPending
        if roundOnly {
            body["scope"] = "liveJoin"
            if let id = room.liveWindowId { body["windowId"] = id }
        } else if supportsLiveTracking { body["scope"] = "liveStop" }
        if await session.action("/v2/location/consent", body), roundOnly == isRoundExitPending {
            locationRevocationAccepted = true
            completeRevocationIfConfirmed()
        }
    }

    private func completeRevocationIfConfirmed() {
        guard let latest = session.room,
              latest.code == room.code, latest.viewer.id == room.viewer.id else { return }
        let pending = pendingLocationStopKeys
        guard pending.contains(locationStopKey) || pending.contains(where: { $0.hasPrefix(roundStopPrefix) }) else { return }
        let exitedRound = !pending.contains(locationStopKey) &&
            (!pending.contains(roundStopPrefix + (latest.liveWindowId ?? "legacy")) || latest.liveLocationJoined != true)
        if !latest.canConfigure || exitedRound || (locationRevocationAccepted && !hasSharedLocation(in: latest)) {
            setLocationStopPending(false)
            locationRevocationAccepted = false
        }
    }

    private func consent(scope: String) -> Binding<Bool> {
        Binding(
            get: {
                if scope != "penalty", isLocationStopPending { return false }
                return switch scope {
                case "penalty": room.penaltyLocationConsent == true
                case "public": room.publicLocationConsent == true
                case "liveAuto": room.liveAutoConsent == true
                default: room.locationConsent == true
                }
            },
            set: { enabled in Task {
                guard scope == "penalty" || !isLocationStopPending else { return }
                await session.action("/v2/location/consent", ["enabled": enabled, "scope": scope])
            } }
        )
    }

    private var locationRun: String {
        let mayRun = scenePhase == .active || prefersBackgroundLocation
        return "\(room.code)/\(room.liveWindowId ?? "")/\(mayRun ? sharingMode ?? "" : "")/\(mayRun && maySampleZone)/\(sharingInterval)/\(prefersBackgroundLocation)"
    }

    private var supportsLiveTracking: Bool { room.locationSharing?.liveTracking == true }
    private var sharingMode: String? { automaticSharingMode(in: room) }

    private func automaticSharingMode(in state: RoomSnapshot) -> String? {
        guard !isLocationStopPending, state.skipShareActive != true, state.locationSharing?.sharingDisabled != true, isLocationActive(state) else { return nil }
        if state.locationSharing?.liveTracking == true {
            if state.liveLocationEligible != false && state.liveLocationJoined == true
                && state.locationSharing?.publicActive == true {
                guard let expiry = state.liveMapExpiry(receivedAt: session.receivedAt), expiry > .now else { return nil }
                return "live"
            }
            return state.liveAutoConsent == true ? "background" : nil
        }
        return state.locationSharing?.enabled == true && state.locationConsent == true ? "auto" : nil
    }

    private func manualSharingMode(in state: RoomSnapshot) -> String? {
        guard !isLocationStopPending, state.skipShareActive != true, state.locationSharing?.sharingDisabled != true,
              isLocationActive(state) else { return nil }
        if state.locationSharing?.liveTracking == true { return automaticSharingMode(in: state) }
        return state.locationSharing?.enabled == true ? "once" : nil
    }

    private var sharingInterval: Int {
        switch sharingMode {
        case "live": 5
        case "background": 30
        default: max(1, room.locationSharing?.intervalMinutes ?? 1) * 60
        }
    }

    private var mayShareAutomatically: Bool { sharingMode != nil }
    private var maySampleZone: Bool { canSampleZone(in: room) }

    private func canSampleZone(in state: RoomSnapshot) -> Bool {
        state.status == .active && state.penaltyLocationConsent == true && (state.penalties ?? []).contains { $0.status == "active" }
    }

    private func updateBackgroundMode() {
        sampler.setBackgroundUpdates(prefersBackgroundLocation && (mayShareAutomatically || maySampleZone),
                                     highAccuracy: maySampleZone || sharingMode == "live")
    }

    private func sampleAndSend(mode: String?, checkZone: Bool, manual: Bool = false) async {
        guard !sampling else { return }
        sampling = true
        defer { sampling = false }
        do {
            let position = try await sampler.sample()
            try Task.checkCancellation()
            guard let current = session.room, current.code == room.code, current.viewer.id == room.viewer.id else { return }
            if let mode, (mode != "live" || current.liveWindowId == room.liveWindowId),
               mode == (manual ? manualSharingMode(in: current) : automaticSharingMode(in: current)) {
                do {
                    let accepted = try await session.submitLocation(position, mode: mode)
                    try Task.checkCancellation()
                    if accepted && !isLocationStopPending {
                        lastLocationAck = Date()
                        locationError = nil
                    }
                } catch {
                    if !Task.isCancelled, !isLocationStopPending { locationError = locationFailureDescription(error) }
                }
            }
            if checkZone, let latest = session.room, latest.code == room.code, canSampleZone(in: latest), !Task.isCancelled {
                do {
                    try await session.submitLocation(position, mode: "penalty")
                    if !Task.isCancelled { zoneLocationError = nil }
                } catch {
                    if !Task.isCancelled { zoneLocationError = locationFailureDescription(error) }
                }
            }
        } catch {
            if !Task.isCancelled {
                if mode != nil, !isLocationStopPending { locationError = locationFailureDescription(error) }
                if checkZone { zoneLocationError = locationFailureDescription(error) }
            }
        }
    }

    private func locationFailureDescription(_ error: Error) -> String {
        switch (error as? URLError)?.code {
        case .notConnectedToInternet, .networkConnectionLost: "网络连接中断。"
        case .timedOut: "服务器响应超时。"
        default: error.localizedDescription
        }
    }

    private func updateLocation() async {
        guard scenePhase == .active || prefersBackgroundLocation else { return }
        let mode = sharingMode
        let interval = sharingInterval
        let rule = maySampleZone
        guard mode != nil || rule else { return }
        let clock = ContinuousClock()
        var nextShared = clock.now
        var nextRule = clock.now
        while !Task.isCancelled {
            let tick = clock.now
            let shareDue = mode != nil && tick >= nextShared
            let ruleDue = rule && tick >= nextRule
            if shareDue { nextShared = tick + .seconds(interval) }
            if ruleDue { nextRule = tick + .seconds(10) }
            if shareDue || ruleDue { await sampleAndSend(mode: shareDue ? mode : nil, checkZone: ruleDue) }
            let next = rule ? (mode == nil ? nextRule : min(nextShared, nextRule)) : nextShared
            do { try await clock.sleep(until: next) }
            catch { return }
        }
    }

    private var unreadNotices: Bool { room.announcements.contains { !readNotices.contains($0.id) } }

    private func openNotices(_ id: String? = nil) {
        if let id { readNotices.insert(id) }
        else { readNotices.formUnion(room.announcements.map(\.id)) }
        notices = NoticesSelection(id: id ?? "__all")
    }

    private func noticesSheet(_ selection: NoticesSelection) -> some View {
        NavigationStack {
            RoomScroll {
                if selection.id == "__result", let result = room.result { ResultPanel(result: result) }
                else {
                    SessionFeedback(session: session)
                    AnnouncementList(announcements: selection.id == "__all" ? room.announcements
                                     : room.announcements.filter { $0.id == selection.id }, session: session)
                }
            }
            .navigationTitle(selection.id == "__result" ? "比赛结果" : "公告")
            .toolbar { Button("完成") { notices = nil } }
        }
    }

    private var identity: some View {
        Panel {
            SectionTitle("我的身份")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(room.viewer.nickname).font(.headline)
                    RoleBadge(role: room.viewer.role)
                    Spacer()
                    SyncIndicator(state: session.syncState)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text(room.viewer.nickname).font(.headline)
                    RoleBadge(role: room.viewer.role)
                    SyncIndicator(state: session.syncState)
                }
            }
        }
    }

    private var roster: some View {
        let assigned = [.human, .ghost].contains(room.viewer.role)
        let players = room.players.filter { $0.id != room.viewer.id && $0.active && (!assigned || $0.role == room.viewer.role) }
        return Panel {
            SectionTitle(assigned ? "队友" : "房间玩家")
            if players.isEmpty { Text(assigned ? "目前没有在线队友。" : "暂无其他玩家。").foregroundStyle(.secondary) }
            ForEach(players) { player in
                PlayerRow(player: player)
                if player.id != players.last?.id { Divider() }
            }
        }
    }

    private func taskState(_ task: GameTask) -> PlayerTaskState {
        room.playerTaskState(task, hasLocalDraft: localTaskDraftIDs.contains(task.id))
    }
}

private struct PlayerPlanView: View {
    @ObservedObject var session: GameSession

    var body: some View {
        RoomScroll {
            if let room = session.room {
                let slots = room.playerPlanSlots
                if slots.isEmpty {
                    Panel { Text("暂无后续安排。").foregroundStyle(.secondary) }
                }
                ForEach(slots) { slot in
                    Panel {
                        PlayerPlanSlotView(room: room, slot: slot, receivedAt: session.receivedAt, showTaskPreviews: true)
                    }
                }
            }
        }
        .navigationTitle("比赛计划")
    }
}

private struct PlayerPlanSlotView: View {
    let room: RoomSnapshot
    let slot: PlayerPlanSlot
    let receivedAt: Date
    var showTaskPreviews = false

    var body: some View {
        if room.status == .active {
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                slotContent(seconds: room.playerPlanSeconds(for: slot, at: tick.date, receivedAt: receivedAt))
            }
        } else {
            slotContent(seconds: room.playerPlanSeconds(for: slot, at: receivedAt, receivedAt: receivedAt))
        }
    }

    private func slotContent(seconds: Int) -> some View {
        let due = room.status == .active && seconds == 0
        return VStack(alignment: .leading, spacing: 10) {
            Text(slot.heading).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 4) {
                switch room.status {
                case .waiting:
                    Text("开赛后开始计时")
                case .paused:
                    Text("暂停中 · 剩余 \(playerCountdown(seconds))").monospacedDigit()
                case .active:
                    if due {
                        Text("已到计划时间，等待同步…")
                    } else {
                        Text("还有 \(playerCountdown(seconds))").monospacedDigit()
                        if let startsAt = slot.startsAt {
                            Text("预计当地时间 \(startsAt.formatted(date: .abbreviated, time: .shortened))")
                        }
                    }
                case .settling, .ended:
                    EmptyView()
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            if !due {
                ForEach(slot.events) { event in
                    PlayerPlanEventView(event: event, showTaskPreviews: showTaskPreviews)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PlayerPlanEventView: View {
    let event: PlanEvent
    let showTaskPreviews: Bool

    private var label: (title: String, icon: String) {
        switch event.kind {
        case "tasks":
            if let count = event.taskCount, count > 0 { return ("发布 \(count) 项任务", "checklist") }
            return ("任务预告", "checklist")
        case "location": return ("位置共享", "location")
        case "notice": return ("公告", "bell")
        default: return ("安排", "calendar")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(label.title, systemImage: label.icon).font(.subheadline).foregroundStyle(.secondary)
            if let title = event.title, !title.trimmed.isEmpty { Text(title).fontWeight(.semibold) }
            if let note = event.note, !note.trimmed.isEmpty { Text(note).font(.callout) }
            if showTaskPreviews, event.kind == "tasks", let details = event.details, !details.isEmpty {
                DisclosureGroup("预览 \(details.count) 道题目") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("题目预告，发布后方可领取。").font(.callout).foregroundStyle(.secondary)
                        ForEach(details.indices, id: \.self) { index in
                            preview(details[index])
                        }
                    }
                    .padding(.top, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func preview(_ task: PlanTaskPreview) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(task.title).font(.subheadline.weight(.semibold))
            if !task.prompt.trimmed.isEmpty { Text(task.prompt).font(.callout) }
            VStack(alignment: .leading, spacing: 4) {
                if let card = task.rewardCardTitle, !card.trimmed.isEmpty {
                    Text("\(task.categoryLabel) · 奖励卡 \(card)")
                } else {
                    Text("\(task.categoryLabel) · \(task.points) 积分")
                }
                if let estimate = task.estimatedMinutes, estimate > 0 { Text("预计用时 \(estimate) 分钟") }
                if let duration = task.durationMinutes, duration > 0 { Text("发布后限时 \(duration) 分钟") }
                if task.teamOnce == true { Text("每队限一份通过的答案") }
            }
            .font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct PlayerTaskView: View {
    @ObservedObject var session: GameSession
    let taskID: String
    var preferredReviewID: String? = nil
    let onNextStep: () -> Void
    @State private var selectedHintCard: MarketCard?

    var body: some View {
        RoomScroll {
            SessionFeedback(session: session)
            if let room = session.room, let task = room.tasks.first(where: { $0.id == taskID && $0.published }) {
                Panel {
                    TaskCardText(task: task, reward: task.rewardCardId.map(room.cardName),
                                 pausedDeadlineSeconds: room.pausedTaskDeadlineSeconds(task))
                    if let minutes = task.estimatedMinutes, minutes > 0 {
                        Label("预计用时 \(minutes) 分钟", systemImage: "timer").font(.callout)
                    }
                }
                let records = room.myTaskReviews(for: taskID)
                let approved = records.first { $0.status == .approved }
                if task.teamOnce == true {
                    Text(task.teamTaken == true ? "队友已送审或完成本题。" : "本题每队限一份通过的答案。").font(.callout)
                }
                let pending = records.first { $0.status == .pending }
                let preferred = records.first { $0.id == preferredReviewID && $0.isEditable }
                let editable = preferred ?? pending ?? records.first { $0.status == .draft }
                    ?? records.first { $0.status == .rejected }
                if room.status == .active, approved != nil || pending != nil {
                    Panel {
                        Text(approved != nil ? "任务已通过，可以继续下一项任务。" : "等待主持人审核时，可以继续其他任务。")
                        Button("回到赛况", systemImage: "arrow.right", action: onNextStep)
                            .buttonStyle(.bordered).controlSize(.large)
                    }
                }
                let hintCards = room.playerHintCards(for: task, reviews: records)
                if let hint = task.hint {
                    Panel {
                        SectionTitle("已解锁的提示")
                        Text(hint).textSelection(.enabled)
                    }
                } else if !hintCards.isEmpty {
                    Panel {
                        SectionTitle("使用提示卡")
                        ForEach(hintCards) { card in
                            let quantity = room.inventory?.first { $0.cardId == card.id }?.quantity ?? 0
                            Button("\(card.title) · 剩 \(quantity) 张", systemImage: "lightbulb") { selectedHintCard = card }
                                .buttonStyle(.bordered).controlSize(.large).disabled(session.busy || !session.canReachRoom)
                        }
                    }
                }
                if let approved {
                    Panel {
                        StatusPill(text: approved.status.label)
                        ReviewEvidence(item: approved, session: session)
                        if let note = approved.note { Text(note) }
                    }
                } else if task.expired == true {
                    Panel {
                        Text("任务已截止。").foregroundStyle(.secondary)
                        if let pending {
                            StatusPill(text: "截止前已提交，等待审核")
                            ReviewEvidence(item: pending, session: session)
                        }
                    }
                    if pending == nil { savedDraftPanel(editable) }
                } else if task.teamTaken == true {
                    Panel { Text("队友撤回或被驳回后，你可以接着提交。").foregroundStyle(.secondary) }
                } else if task.eligible == false || !room.viewer.active {
                    Panel { Text("当前没有领取这张任务的资格。").foregroundStyle(.secondary) }
                } else if task.claimed, room.canConfigure {
                    PlayerTaskEditor(session: session, task: task, record: editable).id(editable?.id ?? task.id)
                } else if room.status == .active {
                    Panel {
                        TimelineView(.periodic(from: .now, by: 1)) { tick in
                            let hasStay = room.playerStaySeconds(elapsed: tick.date.timeIntervalSince(session.receivedAt)) > 0
                            Button("领取任务", systemImage: "plus.circle") {
                                Task { await session.claimPlayerTask(task.id) }
                            }.buttonStyle(.borderedProminent).controlSize(.large)
                                .disabled(session.busy || !session.canReachRoom || hasStay)
                            if hasStay { Text("滞留结束后可领取。").font(.callout) }
                        }
                        if !session.canReachRoom {
                            Text("重新同步房间后即可领取。").font(.callout).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Panel { Text("当前阶段无法领取或提交任务。").foregroundStyle(.secondary) }
                }
            } else {
                Panel { Text("此任务已不可用。").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("任务详情")
        .confirmationDialog("使用提示卡？", isPresented: Binding(
            get: { selectedHintCard != nil }, set: { if !$0 { selectedHintCard = nil } }
        ), titleVisibility: .visible, presenting: selectedHintCard) { card in
            Button("使用 1 张提示卡") { Task { await unlockHint(using: card.id) } }
            Button("取消", role: .cancel) {}
        } message: { card in
            Text("将使用 1 张「\(card.title)」，解锁只有你能看到的任务提示。个人积分和队伍总分不变。")
        }
    }

    @ViewBuilder
    private func savedDraftPanel(_ record: RoomReview?) -> some View {
        let local = session.draft(for: taskID)
        if local.editedLocally == true || !local.answer.isEmpty || local.photo != nil || local.removedPhoto == true {
            Panel {
                SectionTitle("本机草稿")
                if !local.answer.isEmpty { Text(local.answer).textSelection(.enabled) }
                if local.photo != nil { Text("这份草稿含本机照片。").font(.callout).foregroundStyle(.secondary) }
            }
        } else if let record, record.status == .draft {
            Panel {
                SectionTitle("房间草稿")
                ReviewEvidence(item: record, session: session)
            }
        }
    }

    private func unlockHint(using cardID: String) async {
        guard session.canReachRoom, let room = session.room, let task = room.tasks.first(where: { $0.id == taskID }),
              room.playerHintCards(for: task, reviews: room.myTaskReviews(for: taskID))
                .contains(where: { $0.id == cardID }) else { return }
        await session.action("/v2/tasks/\(taskID)/hint", ["cardId": cardID], success: "任务提示已解锁。")
    }
}

private struct PlayerTaskEditor: View {
    @ObservedObject var session: GameSession
    let task: GameTask
    let record: RoomReview?
    @State private var draft = TaskDraft()
    @State private var photoLoading = false
    @State private var loaded = false
    @State private var failedAction: String?
    @State private var discarding = false

    private var photoChanged: Bool { draft.photo != nil || draft.removedPhoto == true }
    private var draftSyncTitle: String {
        if failedAction == "draft" { return "重试同步草稿" }
        return record?.status == .pending ? "撤回审核并同步为草稿" : "同步草稿到房间"
    }

    var body: some View {
        Panel {
            SectionTitle(record?.status == .pending ? "修改在审凭证" : "提交任务")
            if let record {
                StatusPill(text: record.status.label)
                if let note = record.note, !note.isEmpty { Text("审核说明：\(note)").foregroundStyle(.secondary) }
            }
            TextField("写下任务回答", text: answerBinding, axis: .vertical).lineLimit(4...8).textFieldStyle(.roundedBorder)
                .accessibilityLabel("任务回答").disabled(session.busy)
            if draft.answer.trimmed.unicodeScalars.count > 1000 {
                Text("回答最多 1000 个字符。").font(.callout)
            }
            if let record, record.hasPhoto == true, !photoChanged {
                ReviewEvidence(item: RoomReview(id: record.id, kind: record.kind, status: record.status,
                                                playerId: record.playerId, title: record.title, hasPhoto: true), session: session)
                Button("移除已附照片", systemImage: "trash") { photoDidChange() }.buttonStyle(.bordered)
            }
            PhotoEvidenceEditor(photo: $draft.photo, loading: $photoLoading, disabled: session.busy, changed: photoDidChange)
            LocalEvidenceStatus(edited: draft.editedLocally == true, failed: failedAction != nil)
            TimelineView(.periodic(from: .now, by: 1)) { tick in
                let stay = session.room?.playerStaySeconds(elapsed: tick.date.timeIntervalSince(session.receivedAt)) ?? 0
                Button(failedAction == "submit" ? "重试提交审核" : record?.status == .pending ? "保存修改并送审" : "提交审核", systemImage: "paperplane") {
                    Task { await send("submit") }
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(session.busy || photoLoading || session.room?.status != .active || stay > 0
                          || (record?.status == .pending && draft.editedLocally != true)
                          || draft.answer.trimmed.isEmpty || draft.answer.trimmed.unicodeScalars.count > 1000)
            }
            Button(draftSyncTitle, systemImage: "arrow.up.circle") {
                Task { await send("draft") }
            }
                .buttonStyle(.bordered).controlSize(.large)
                .disabled(session.busy || photoLoading || draft.answer.trimmed.unicodeScalars.count > 1000
                          || (draft.editedLocally != true && draft.answer.trimmed.isEmpty && !photoChanged))
            if draft.editedLocally == true {
                Button("清除本机改动", role: .destructive) { discarding = true }
                    .controlSize(.large).disabled(session.busy || photoLoading)
            }
        }
        .onAppear {
            guard !loaded else { return }
            draft = session.draft(for: task.id)
            if draft.editedLocally != true {
                draft.editedLocally = !draft.answer.isEmpty || photoChanged
                if draft.answer.isEmpty { draft.answer = record?.answer ?? "" }
            }
            loaded = true
        }
        .confirmationDialog("清除本机改动？", isPresented: $discarding, titleVisibility: .visible) {
            Button("清除改动", role: .destructive) {
                session.saveDraft(TaskDraft(), taskID: task.id)
                draft = TaskDraft(answer: record?.answer ?? "")
                failedAction = nil
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var answerBinding: Binding<String> {
        Binding(get: { draft.answer }, set: { value in
            draft.answer = value
            saveLocal()
        })
    }

    private func saveLocal() {
        draft.editedLocally = true
        failedAction = nil
        session.saveDraft(draft, taskID: task.id)
    }

    private func photoDidChange() {
        draft.removedPhoto = draft.photo == nil
        saveLocal()
    }

    private func send(_ action: String) async {
        if action == "submit", session.isPlayerStayActive {
            session.feedback = "滞留期间可保存草稿，结束后再送审。"
            return
        }
        var body = ["kind": "task", "action": action, "taskId": task.id, "answer": draft.answer.trimmed]
        if let record { body["id"] = record.id }
        if photoChanged { body["photo"] = draft.photo?.base64EncodedString() ?? "" }
        if await session.action("/v2/reviews", body, success: action == "draft" ? "草稿已同步到房间。" : "任务已送审。等待审核时可以继续其他任务。") {
            session.saveDraft(TaskDraft(), taskID: task.id)
            draft.photo = nil
            draft.removedPhoto = nil
            draft.editedLocally = nil
            failedAction = nil
        } else { failedAction = action }
    }
}

private struct LocalEvidenceStatus: View {
    let edited: Bool
    let failed: Bool

    var body: some View {
        if failed {
            Label("这次发送尚未确认。本机改动可在联网后手动重试。", systemImage: "exclamationmark.circle")
                .font(.callout)
        } else if edited {
            Label("改动会保存在本机，点击提交或同步时才发送。", systemImage: "internaldrive").font(.callout)
        }
    }
}

private struct PlayerReviewView: View {
    @ObservedObject var session: GameSession
    let reviewID: String
    let onNextStep: () -> Void
    @State private var editingCapture = false
    @State private var editingRedemption = false
    @State private var deleting = false

    private var item: RoomReview? { session.room?.reviewItems.first { $0.id == reviewID } }

    var body: some View {
        RoomScroll {
            SessionFeedback(session: session)
            if let item, let room = session.room {
                Panel {
                    SectionTitle(item.title)
                    StatusPill(text: "\(item.kindLabel) · \(item.status.label)")
                    if let target = item.targetId { Text("目标：\(room.playerName(target))") }
                    if let delta = item.delta { Text("积分变动 \(delta.formatted(.number.sign(strategy: .always())))") }
                    ReviewEvidence(item: item, session: session)
                    if let note = item.note, !note.isEmpty { Text("审核说明：\(note)").foregroundStyle(.secondary) }
                }
                if item.isEditable, room.canConfigure {
                    if item.kind == "task", let id = item.taskId,
                       room.tasks.contains(where: { $0.id == id && $0.expired != true && $0.eligible != false }) {
                        NavigationLink {
                            PlayerTaskView(session: session, taskID: id, preferredReviewID: item.id, onNextStep: onNextStep)
                        } label: { Label("编辑凭证", systemImage: "pencil") }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    if item.kind == "capture", room.viewer.role == .ghost {
                        Button("编辑抓捕报告", systemImage: "pencil") { editingCapture = true }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    if item.kind == "purchase", item.status != .pending, room.status == .active, let card = item.cardId {
                        Button("重新提交购卡申请", systemImage: "paperplane") {
                            Task {
                                await session.action("/v2/reviews", ["id": item.id, "kind": "purchase", "action": "submit", "cardId": card], success: "购卡请求已处理。")
                            }
                        }.buttonStyle(.borderedProminent).controlSize(.large).disabled(session.busy)
                    }
                    if item.kind == "redeem", let cardID = item.cardId, room.canEditRedemption(for: cardID) {
                        Button("编辑用卡申请", systemImage: "pencil") { editingRedemption = true }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                            .disabled(session.busy)
                    }
                    if item.status == .draft {
                        Button("删除草稿", systemImage: "trash", role: .destructive) { deleting = true }
                            .buttonStyle(.bordered).controlSize(.large).disabled(session.busy)
                    }
                }
            } else { Panel { Text("这条记录已不存在。").foregroundStyle(.secondary) } }
        }
        .navigationTitle("审核详情")
        .sheet(isPresented: $editingCapture) {
            if let item { CaptureSheet(session: session, record: item) }
        }
        .sheet(isPresented: $editingRedemption) {
            if let item, let cardID = item.cardId {
                PlayerRedemptionSheet(session: session, cardID: cardID, reviewID: item.id)
            }
        }
        .confirmationDialog("删除草稿？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除草稿", role: .destructive) {
                guard let item, let room = session.room else { return }
                var request = ["id": item.id, "kind": item.kind, "action": "delete"]
                if item.kind == "redeem" {
                    guard let cardID = item.cardId,
                          let redemption = room.playerRedemptionRequest(cardID: cardID, reviewID: item.id, action: .delete) else { return }
                    request = redemption
                }
                Task {
                    if await session.action("/v2/reviews", request, success: "草稿已删除。") {
                        if let taskID = item.taskId { session.saveDraft(TaskDraft(), taskID: taskID) }
                        if item.kind == "capture" { session.saveDraft(TaskDraft(), taskID: CaptureSheet.draftKey(item)) }
                        if item.kind == "redeem", let cardID = item.cardId {
                            session.saveDraft(TaskDraft(), taskID: PlayerRedemptionSheet.draftKey(cardID: cardID, reviewID: item.id))
                        }
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
    }
}

private struct PlayerRedemptionSheet: View {
    @ObservedObject var session: GameSession
    let cardID: String
    var reviewID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var targetReviewID: String?
    @State private var answer = ""
    @State private var edited = false
    @State private var failedAction: PlayerRedemptionAction?
    @State private var loaded = false

    private var record: RoomReview? {
        guard let targetReviewID else { return nil }
        return session.room?.playerRedemptionRecord(id: targetReviewID, cardID: cardID)
    }

    private var canEdit: Bool {
        guard loaded, session.room?.canEditRedemption(for: cardID) == true else { return false }
        return targetReviewID == nil || record?.isEditable == true
    }

    private var overLimit: Bool { answer.trimmed.unicodeScalars.count > 1_000 }
    private var localKey: String { Self.draftKey(cardID: cardID, reviewID: targetReviewID) }

    static func draftKey(cardID: String, reviewID: String?) -> String {
        "local-redeem/\(cardID)/\(reviewID ?? "new")"
    }

    var body: some View {
        NavigationStack {
            RoomScroll {
                SessionFeedback(session: session)
                if let room = session.room {
                    Panel {
                        SectionTitle(room.cardName(cardID))
                        if let record, record.status == .rejected, let note = record.note, !note.isEmpty {
                            Text("审核说明 · \(note)").font(.callout)
                        }
                        Text("主持人通过后扣除 1 张卡。").font(.callout).foregroundStyle(.secondary)
                        Text("使用说明（可选）").font(.headline)
                        TextEditor(text: Binding(get: { answer }, set: { value in
                            answer = value
                            edited = true
                            failedAction = nil
                            saveLocally()
                        }))
                        .frame(minHeight: 100)
                        .accessibilityLabel("使用说明（可选）")
                        .disabled(!canEdit || session.busy)
                        if overLimit { Text("说明最多 1,000 字。").font(.callout).foregroundStyle(.orange) }
                        LocalEvidenceStatus(edited: edited, failed: failedAction != nil)
                        if room.status == .paused {
                            Text("暂停中可保存草稿，恢复后可提交用卡申请。").font(.callout).foregroundStyle(.secondary)
                        }
                        if loaded, !canEdit {
                            Text("当前无法修改这份申请。").font(.callout).foregroundStyle(.secondary)
                        }
                        let pendingElsewhere = room.hasOtherPendingRedemption(for: cardID, reviewID: targetReviewID)
                        if pendingElsewhere {
                            Text("这张卡已有一份申请在审核中。可在审核页查看。").font(.callout).foregroundStyle(.secondary)
                        }
                        if !session.canReachRoom {
                            Text("房间连接中断，编辑内容会保存在本机。恢复连接后可手动同步或提交。")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                        Button(failedAction == .submit ? "重试提交用卡申请" : "提交用卡申请", systemImage: "paperplane") {
                            Task { await send(.submit) }
                        }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(!canEdit || session.busy || room.status != .active || overLimit || pendingElsewhere
                                  || (record?.status == .pending && !edited))
                        Button(draftButtonTitle, systemImage: "arrow.up.circle") { Task { await send(.draft) } }
                            .buttonStyle(.bordered).controlSize(.large)
                            .disabled(!canEdit || session.busy || overLimit)
                        if edited {
                            Button("还原本机改动", role: .destructive) {
                                session.saveDraft(TaskDraft(), taskID: localKey)
                                answer = record?.answer ?? ""
                                edited = false
                                failedAction = nil
                            }.disabled(session.busy)
                        }
                    }
                }
            }
            .navigationTitle("申请使用卡片")
            .toolbar { Button("关闭") { dismiss() }.disabled(session.busy) }
        }
        .task {
            guard !loaded else { return }
            targetReviewID = reviewID ?? session.room?.editableRedemption(for: cardID)?.id
            var local = session.draft(for: localKey)
            // A submission may have reached the room before the response was lost.
            if let targetReviewID, local.editedLocally != true,
               session.room?.editableRedemption(for: cardID)?.id == targetReviewID {
                let newKey = Self.draftKey(cardID: cardID, reviewID: nil)
                let unsynced = session.draft(for: newKey)
                if unsynced.editedLocally == true {
                    local = unsynced
                    session.saveDraft(local, taskID: localKey)
                    session.saveDraft(TaskDraft(), taskID: newKey)
                }
            }
            edited = local.editedLocally == true
            answer = edited ? local.answer : record?.answer ?? ""
            loaded = true
        }
    }

    private var draftButtonTitle: String {
        if failedAction == .draft { return "重试同步草稿" }
        if record?.status == .pending { return "撤回审核并同步为草稿" }
        return "同步草稿到房间"
    }

    private func saveLocally() {
        session.saveDraft(TaskDraft(answer: answer, editedLocally: true), taskID: localKey)
    }

    private func send(_ action: PlayerRedemptionAction) async {
        guard canEdit, !session.busy,
              let request = session.room?.playerRedemptionRequest(cardID: cardID, reviewID: targetReviewID,
                                                                  action: action, answer: answer) else { return }
        edited = true
        saveLocally()
        let success = action == .draft ? "用卡草稿已同步。" : "用卡申请已送审，暂未扣卡。"
        guard session.canReachRoom, await session.action("/v2/reviews", request, success: success) else {
            failedAction = action
            return
        }
        session.saveDraft(TaskDraft(), taskID: localKey)
        dismiss()
    }
}

private struct CaptureSheet: View {
    @ObservedObject var session: GameSession
    var record: RoomReview? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var draft = TaskDraft()
    @State private var photoLoading = false
    @State private var loaded = false
    @State private var failedAction: String?
    @State private var discarding = false

    private var targets: [Player] { session.room?.players.filter { $0.active && $0.role == .human } ?? [] }
    private var targetID: String { draft.captureTargetID ?? "" }
    private var hasValidTarget: Bool { targets.contains { $0.id == targetID } }
    private var photoChanged: Bool { draft.photo != nil || draft.removedPhoto == true }
    private var mayEdit: Bool {
        session.room?.viewer.role == .ghost && session.room?.canConfigure == true && record?.isEditable != false
    }
    private var draftSyncTitle: String {
        if failedAction == "draft" { return "重试同步草稿" }
        return record?.status == .pending ? "撤回审核并同步为草稿" : "同步草稿到房间"
    }

    static func draftKey(_ record: RoomReview?) -> String { "local-capture/\(record?.id ?? "new")" }

    var body: some View {
        NavigationStack {
            RoomScroll {
                Panel {
                    Picker("被抓到的玩家", selection: targetBinding) {
                        Text("选择一名玩家").tag("")
                        if !targetID.isEmpty && !hasValidTarget { Text("原目标已不可选").tag(targetID) }
                        ForEach(targets) { target in Text(target.nickname).tag(target.id) }
                    }.pickerStyle(.menu).frame(minHeight: 44).disabled(session.busy)
                    if targets.isEmpty {
                        Text("暂无可选的人类玩家，仍可在本机编辑草稿。").font(.callout).foregroundStyle(.secondary)
                    }
                    TextField("抓捕说明（可选）", text: answerBinding, axis: .vertical).lineLimit(2...5)
                        .textFieldStyle(.roundedBorder).disabled(session.busy)
                    Text("提交抓捕报告需要一张照片。").font(.callout).foregroundStyle(.secondary)
                    if let record, record.hasPhoto == true, !photoChanged {
                        ReviewEvidence(item: RoomReview(id: record.id, kind: record.kind, status: record.status,
                                                        playerId: record.playerId, title: record.title, hasPhoto: true), session: session)
                        Button("移除已附照片", systemImage: "trash") { photoDidChange() }.buttonStyle(.bordered)
                    }
                    PhotoEvidenceEditor(photo: $draft.photo, loading: $photoLoading, disabled: session.busy, changed: photoDidChange)
                    SessionFeedback(session: session)
                    LocalEvidenceStatus(edited: draft.editedLocally == true, failed: failedAction != nil)
                    Button(failedAction == "submit" ? "重试提交抓捕报告" : "提交抓捕报告", systemImage: "paperplane") { send("submit") }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(session.busy || photoLoading || session.room?.status != .active
                                  || !mayEdit || !hasValidTarget
                                  || !hasPhoto || draft.answer.trimmed.unicodeScalars.count > 1000)
                    Button(draftSyncTitle, systemImage: "arrow.up.circle") { send("draft") }
                        .buttonStyle(.bordered).controlSize(.large)
                        .disabled(session.busy || photoLoading || !mayEdit || draft.editedLocally != true || !hasValidTarget
                                  || draft.answer.trimmed.unicodeScalars.count > 1000)
                    if draft.editedLocally == true {
                        Button("清除本机改动", role: .destructive) { discarding = true }
                            .controlSize(.large).disabled(session.busy || photoLoading)
                    }
                }
            }
            .navigationTitle(record == nil ? "报告抓捕" : "编辑抓捕")
            .toolbar { Button("关闭") { dismiss() }.disabled(session.busy) }
        }
        .interactiveDismissDisabled(session.busy)
        .onAppear {
            guard !loaded else { return }
            let local = session.draft(for: Self.draftKey(record))
            draft = local.editedLocally == true ? local : baseDraft
            loaded = true
        }
        .onChange(of: session.room?.status) { status in
            if status?.acceptsDrafts != true {
                draft = TaskDraft()
                dismiss()
            }
        }
        .confirmationDialog("清除本机改动？", isPresented: $discarding, titleVisibility: .visible) {
            Button("清除改动", role: .destructive) {
                session.saveDraft(TaskDraft(), taskID: Self.draftKey(record))
                draft = baseDraft
                failedAction = nil
            }
            Button("取消", role: .cancel) {}
        }
    }

    private var baseDraft: TaskDraft { TaskDraft(answer: record?.answer ?? "", captureTargetID: record?.targetId) }
    private var hasPhoto: Bool { draft.photo != nil || (!photoChanged && record?.hasPhoto == true) }

    private var answerBinding: Binding<String> {
        Binding(get: { draft.answer }, set: { value in
            draft.answer = value
            saveLocal()
        })
    }

    private var targetBinding: Binding<String> {
        Binding(get: { targetID }, set: { value in
            draft.captureTargetID = value
            saveLocal()
        })
    }

    private func photoDidChange() {
        draft.removedPhoto = draft.photo == nil
        saveLocal()
    }

    private func saveLocal() {
        draft.editedLocally = true
        failedAction = nil
        session.saveDraft(draft, taskID: Self.draftKey(record))
    }

    private func send(_ action: String) {
        var body = ["kind": "capture", "action": action, "targetId": targetID, "answer": draft.answer.trimmed]
        if let record { body["id"] = record.id }
        if photoChanged { body["photo"] = draft.photo?.base64EncodedString() ?? "" }
        Task {
            if await session.action("/v2/reviews", body, success: action == "draft" ? "草稿已同步到房间。" : "抓捕报告已送审。") {
                session.saveDraft(TaskDraft(), taskID: Self.draftKey(record))
                dismiss()
            } else { failedAction = action }
        }
    }
}

private struct PhotoEvidenceEditor: View {
    @Binding var photo: Data?
    @Binding var loading: Bool
    let disabled: Bool
    let changed: () -> Void
    @State private var picker: PhotosPickerItem?
    @State private var error: String?
    #if os(iOS)
    @State private var camera = false
    #endif

    var body: some View {
        Group {
            if let photo {
                PlatformImage(data: photo, label: "凭证照片")
                Button("移除照片", systemImage: "trash") {
                    picker = nil
                    self.photo = nil
                    loading = false
                    error = nil
                    changed()
                }.buttonStyle(.bordered).controlSize(.large).disabled(disabled)
            }
            ViewThatFits(in: .horizontal) {
                HStack { controls }
                VStack(alignment: .leading) { controls }
            }
            if loading { ProgressView("正在处理照片…") }
            if let error { Text(error).font(.callout).foregroundStyle(.secondary) }
        }
        .task(id: picker) {
            guard let picker else { return }
            await load(picker)
        }
        #if os(iOS)
        .sheet(isPresented: $camera) {
            EvidenceCamera { data in
                camera = false
                if let data { accept(data) }
            }.ignoresSafeArea()
        }
        #endif
    }

    @ViewBuilder
    private var controls: some View {
        let photoLabel = photo == nil ? "选取照片" : "更换照片"
        PhotosPicker(selection: Binding(get: { picker }, set: { item in
            picker = item
            loading = item != nil
        }), matching: .images) {
            Label(photoLabel, systemImage: "photo").frame(minHeight: 28)
        }.buttonStyle(.bordered).controlSize(.large).disabled(disabled)
        #if os(iOS)
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            Button("拍照", systemImage: "camera") { camera = true }.buttonStyle(.bordered).controlSize(.large).disabled(disabled)
        }
        #endif
    }

    private func load(_ item: PhotosPickerItem) async {
        loading = true
        error = nil
        defer {
            if !Task.isCancelled {
                loading = false
                picker = nil
            }
        }
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { throw ClientError.message("无法读取照片。") }
            if !Task.isCancelled { accept(data) }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func accept(_ data: Data) {
        do {
            photo = try JPEGPhoto.resize(data)
            changed()
        } catch { self.error = error.localizedDescription }
    }
}

#if os(iOS)
private struct EvidenceCamera: UIViewControllerRepresentable {
    let finish: (Data?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let controller = UIImagePickerController()
        controller.sourceType = .camera
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let finish: (Data?) -> Void

        init(finish: @escaping (Data?) -> Void) { self.finish = finish }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish((info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.88))
        }
    }
}
#endif
