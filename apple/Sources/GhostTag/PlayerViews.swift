import PhotosUI
import SwiftUI
#if os(iOS)
import UIKit
#endif

private enum PlayerTab: Hashable {
    case game, tasks, cards, reviews, location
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

private enum PlayerTaskState: String {
    case available = "可领取"
    case claimed = "已领取"
    case draft = "有房间草稿"
    case returned = "已退回"
    case reviewing = "待审核"
    case approved = "已通过"
    case expired = "已截止"
    case closed = "审核已关闭"
    case ended = "比赛已结束"
    case unavailable = "当前不可领取"

    func matches(_ filter: PlayerTaskFilter, dueSoon: Bool) -> Bool {
        switch filter {
        case .all: true
        case .available: self == .available
        case .claimed: [.claimed, .draft, .returned].contains(self)
        case .reviewing: self == .reviewing
        case .due: dueSoon && [.available, .claimed, .draft, .returned].contains(self)
        case .finished: [.approved, .expired, .closed, .ended].contains(self)
        }
    }
}

private extension GameSession {
    var canReachRoom: Bool { syncState == "实时连接" || syncState == "自动同步" }

    func setPlayerReady(_ ready: Bool) async {
        guard canReachRoom, !busy, let room, room.status == .waiting, room.viewer.active,
              let readyIDs = room.readyPlayerIds, readyIDs.contains(room.viewer.id) != ready else { return }
        await action("/v2/ready", ["ready": ready])
    }

    func claimPlayerTask(_ taskID: String) async {
        guard canReachRoom, !busy, let room, room.status == .active, room.viewer.active,
              !room.isStayActive,
              let task = room.tasks.first(where: { $0.id == taskID }), task.published,
              task.eligible != false, task.expired != true, !task.claimed else { return }
        await action("/tasks/\(taskID)/claim", success: "已领取任务。")
    }
}

private extension RoomSnapshot {
    var isStayActive: Bool {
        guard let until = stayUntil.flatMap(Self.date), let now = Self.date(serverNow) else { return false }
        return until > now
    }
}

struct PlayerRoomView: View {
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    @State private var tab = PlayerTab.game
    @State private var tasksPath: [String] = []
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
        .safeAreaInset(edge: .top, spacing: 0) { locationShortcut }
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
        .sheet(item: $notices) { selection in noticesSheet(selection) }
        .sheet(isPresented: $showAlerts) { RoomAlertSettings() }
        .task(id: locationRun) { await updateLocation() }
        .onAppear {
            completeRevocationIfConfirmed()
            updateBackgroundMode()
        }
        .onChange(of: locationRun) { _ in updateBackgroundMode() }
        .onChange(of: room.revision) { _ in completeRevocationIfConfirmed() }
        .onDisappear {
            manualLocationTask?.cancel()
            sampler.setBackgroundUpdates(false, highAccuracy: false)
        }
    }

    private var gameTab: some View {
        let candidate = room.status == .active && room.viewer.active ? nextTask : nil
        return NavigationStack {
            RoomScroll {
                RoomSummary(room: room, receivedAt: session.receivedAt)
                if let result = room.result { ResultPanel(result: result) }
                SessionFeedback(session: session)
                nextTaskPanel(candidate)
                todoPanel(excluding: candidate?.task.id)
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
    private func nextTaskPanel(_ candidate: (task: GameTask, state: PlayerTaskState)?) -> some View {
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
                        if let minutes = candidate.task.estimatedMinutes {
                            Text("预计 \(minutes) 分钟").font(.callout).foregroundStyle(.secondary)
                        }
                        if let cardID = candidate.task.rewardCardId {
                            Text("奖励 · \(room.cardName(cardID))").font(.callout).foregroundStyle(.secondary)
                        } else if candidate.task.points > 0 {
                            Text("奖励 · \(candidate.task.points) 积分").font(.callout).foregroundStyle(.secondary)
                        }
                        if candidate.state == .available {
                            Button("领取任务", systemImage: "plus.circle") {
                                Task { await session.claimPlayerTask(candidate.task.id) }
                            }.buttonStyle(.borderedProminent).controlSize(.large)
                                .disabled(session.busy || !session.canReachRoom || room.isStayActive)
                            if room.isStayActive { Text("滞留中，可先查看任务说明。").font(.callout) }
                            Button("查看任务说明") { openTask(candidate.task.id) }
                                .buttonStyle(.bordered).controlSize(.large)
                            if !session.canReachRoom {
                                Text("重新同步房间后即可领取。").font(.callout).foregroundStyle(.secondary)
                            }
                        } else {
                            Button("继续任务", systemImage: "arrow.right") { openTask(candidate.task.id) }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                        }
                    } else if pending.isEmpty {
                        Text(room.tasks.contains(where: \.published) ? "目前没有需要继续的任务。" : "等待主持人发布任务。")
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

    private var nextTask: (task: GameTask, state: PlayerTaskState)? {
        guard room.viewer.role == .human || room.viewer.role == .ghost else { return nil }
        let candidates = room.tasks.compactMap { task -> (task: GameTask, state: PlayerTaskState)? in
            guard task.published, task.eligible != false, task.expired != true else { return nil }
            let state = taskState(task)
            guard [.returned, .draft, .claimed, .available].contains(state) else { return nil }
            return (task, state)
        }
        let claimed = candidates.filter { $0.task.claimed }
        let eligible = claimed.isEmpty ? candidates.filter { $0.state == .available } : claimed
        return eligible.min { ($0.task.estimatedMinutes ?? Int.max) < ($1.task.estimatedMinutes ?? Int.max) }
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
                            TaskCardText(task: task, reward: task.rewardCardId.map(room.cardName))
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
            if let serverNow, let deadline = task.endsAt.flatMap(RoomSnapshot.date) {
                let seconds = deadline.timeIntervalSince(serverNow)
                dueSoon = seconds > 0 && seconds <= 300
            } else {
                dueSoon = false
            }
            return found && taskState(task).matches(taskFilter, dueSoon: dueSoon)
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
                        if let card = room.cards?.first(where: { $0.id == item.cardId }), let effect = card.effect,
                           ["skipShare", "bonus3", "stay3"].contains(effect), item.quantity > 0 {
                            Button("使用 · \(activationName(effect))") {
                                if effect == "stay3" { targetCard = card }
                                else { activationCard = card; activationEffect = effect; activationTarget = nil }
                            }
                            .buttonStyle(.bordered).disabled(session.busy || room.status != .active || !room.viewer.active
                                || (effect == "skipShare" && (room.skipShareActive == true || room.skipSharePending == true))
                                || (effect == "stay3" && opponents.isEmpty))
                        }
                    }
                    if room.skipSharePending == true { Text("免共享卡已生效：你下一次入选时将跳过整轮公开共享。") }
                    if room.skipShareActive == true { Text("当前处于免公开共享状态，位置上报已暂停；区域核验授权仍独立生效。") }
                    if let until = room.stayUntil, let end = RoomSnapshot.date(until), let now = RoomSnapshot.date(room.serverNow), end > now {
                        Text("暂不能领取或送审任务，约至 \(end.formatted(date: .omitted, time: .shortened))。可继续移动和保存草稿。")
                    }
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
                Panel {
                    SectionTitle("位置共享设置")
                    if room.skipShareActive == true {
                        Text("免公开共享卡生效中：已暂停位置上报。你的区域核验授权保持独立。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if room.locationSharing?.sharingDisabled == true { Text("主持人已关闭本局位置共享。") } else if supportsLiveTracking {
                        StatusPill(text: room.locationSharing?.publicActive == true ? "全场共享进行中" : "全场共享未开启", symbol: "location")
                        if let sharing = room.locationSharing, sharing.enabled, sharing.publicationMode == "rounds" {
                            Text("每 \(sharing.intervalMinutes) 分钟公开 1 分钟")
                            if let next = (sharing.publicActive == true ? sharing.endsAt : sharing.startsAt).flatMap(RoomSnapshot.date) {
                                Text((sharing.publicActive == true ? "本轮结束 " : "下轮开始 ") + next.formatted(date: .omitted, time: .standard))
                            }
                        }
                        if room.skipSharePending == true { Text("下一轮入选时免共享。") }
                        Toggle("自动共享", isOn: consent(scope: "liveAuto"))
                            .disabled(session.busy || !room.canConfigure || isLocationStopPending)
                        Text("开启后，每 30 秒仅向主持人回传。你如果在全场共享名单内，进入共享时段后自动加入，每 5 秒向本房间的两队玩家和主持人共享位置。")
                            .font(.callout).foregroundStyle(.secondary)
                        if room.locationSharing?.publicActive == true && room.skipShareActive != true {
                            Toggle("加入位置共享", isOn: consent(scope: "liveJoin"))
                                .disabled(session.busy || !locationPhase || room.liveLocationEligible == false || isLocationStopPending)
                            if room.liveLocationEligible == false {
                                Text("主持人未将你加入本次全场共享名单。").font(.callout)
                            } else if !isLocationStopPending && room.liveAutoConsent == true && room.liveLocationJoined != true {
                                Text("已跳过本次全场共享，仍每 30 秒向主持人回传。").font(.callout)
                            }
                        }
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
                        Text("本机已停止发送共享位置，等待服务器撤回。区域核验授权单独管理。")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("重试撤回位置") { Task { await revokeSharedLocation() } }
                            .disabled(sendingLocationRevocation || session.busy)
                    } else if hasSharedLocation(in: room) {
                        Button("停止共享并撤回位置", action: stopSharedLocation)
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
                RoomLocationContent(room: room)
            }.navigationTitle("位置共享")
        }
    }

    private var locationShortcut: some View {
        Button {
            tab = .location
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "location").accessibilityHidden(true)
                Text("共享受众 · \(locationAudience)")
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
        if isLocationStopPending { return "本机已停止，等待撤回" }
        guard locationPhase else { return "未共享给其他人" }
        if supportsLiveTracking {
            switch sharingMode {
            case "live": return "本房间的玩家与主持人"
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
        state.viewer.active && [.active, .paused].contains(state.status)
    }

    private var locationStopKey: String { "\(session.saved?.host ?? "")\n\(room.code)\n\(room.viewer.id)" }

    private var pendingLocationStopKeys: Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: pendingLocationRevocations)) ?? []
    }

    private var isLocationStopPending: Bool { pendingLocationStopKeys.contains(locationStopKey) }

    private func setLocationStopPending(_ pending: Bool) {
        var keys = pendingLocationStopKeys
        if pending { keys.insert(locationStopKey) }
        else { keys.remove(locationStopKey) }
        if let encoded = try? JSONEncoder().encode(keys) { pendingLocationRevocations = encoded }
    }

    private func hasSharedLocation(in state: RoomSnapshot) -> Bool {
        state.liveAutoConsent == true || state.liveLocationJoined == true || state.locationConsent == true ||
            state.publicLocationConsent == true || state.positions?.contains(where: { $0.id == state.viewer.id }) == true
    }

    private func stopSharedLocation() {
        setLocationStopPending(true)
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
        if supportsLiveTracking { body["scope"] = "liveStop" }
        if await session.action("/v2/location/consent", body) {
            locationRevocationAccepted = true
            completeRevocationIfConfirmed()
        }
    }

    private func completeRevocationIfConfirmed() {
        guard isLocationStopPending, let latest = session.room,
              latest.code == room.code, latest.viewer.id == room.viewer.id else { return }
        if !latest.canConfigure || (locationRevocationAccepted && !hasSharedLocation(in: latest)) {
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
                case "liveJoin": room.liveLocationJoined == true
                default: room.locationConsent == true
                }
            },
            set: { enabled in Task {
                guard scope == "penalty" || !isLocationStopPending else { return }
                var request: [String: Any] = ["enabled": enabled, "scope": scope]
                if scope == "liveJoin", let id = room.liveWindowId { request["windowId"] = id }
                await session.action("/v2/location/consent", request)
            } }
        )
    }

    private var locationRun: String {
        let mayRun = scenePhase == .active || prefersBackgroundLocation
        return "\(room.code)/\(mayRun ? sharingMode ?? "" : "")/\(mayRun && maySampleZone)/\(sharingInterval)/\(prefersBackgroundLocation)"
    }

    private var supportsLiveTracking: Bool { room.locationSharing?.liveTracking == true }
    private var sharingMode: String? { automaticSharingMode(in: room) }

    private func automaticSharingMode(in state: RoomSnapshot) -> String? {
        guard !isLocationStopPending, state.skipShareActive != true, state.locationSharing?.sharingDisabled != true, isLocationActive(state) else { return nil }
        if state.locationSharing?.liveTracking == true {
            if state.liveLocationEligible != false && state.liveLocationJoined == true
                && state.locationSharing?.publicActive == true { return "live" }
            return state.liveAutoConsent == true ? "background" : nil
        }
        return state.locationSharing?.enabled == true && state.locationConsent == true ? "auto" : nil
    }

    private func manualSharingMode(in state: RoomSnapshot) -> String? {
        guard !isLocationStopPending, state.skipShareActive != true, isLocationActive(state) else { return nil }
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
            if let mode, mode == (manual ? manualSharingMode(in: current) : automaticSharingMode(in: current)) {
                do {
                    try await session.submitLocation(position, mode: mode)
                    try Task.checkCancellation()
                    if !isLocationStopPending {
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
        let records = room.myTaskReviews(for: task.id)
        if records.contains(where: { $0.status == .approved }) { return .approved }
        if !room.status.acceptsDrafts {
            return records.contains(where: { $0.status == .pending }) ? .closed : .ended
        }
        if records.contains(where: { $0.status == .pending }) { return .reviewing }
        if task.expired == true { return .expired }
        if task.eligible == false || !room.viewer.active { return .unavailable }
        if records.contains(where: { $0.status == .draft }) { return .draft }
        if records.contains(where: { $0.status == .rejected }) { return .returned }
        if task.claimed { return .claimed }
        return room.status == .active ? .available : .unavailable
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
            if let room = session.room, let task = room.tasks.first(where: { $0.id == taskID }) {
                Panel {
                    TaskCardText(task: task, reward: task.rewardCardId.map(room.cardName))
                    if let minutes = task.estimatedMinutes {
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
                if let hint = task.hint {
                    Panel {
                        SectionTitle("已解锁的提示")
                        Text(hint).textSelection(.enabled)
                    }
                } else if let card = usableHintCards(in: room, task: task, reviews: records).first {
                    Panel {
                        Button("使用提示卡", systemImage: "lightbulb") { selectedHintCard = card }
                            .buttonStyle(.bordered).controlSize(.large).disabled(session.busy)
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
                } else if task.teamTaken == true {
                    Panel { Text("队友撤回或被驳回后，你可以接着提交。").foregroundStyle(.secondary) }
                } else if task.eligible == false || !room.viewer.active {
                    Panel { Text("当前没有领取这张任务的资格。").foregroundStyle(.secondary) }
                } else if task.claimed, room.canConfigure {
                    PlayerTaskEditor(session: session, task: task, record: editable).id(editable?.id ?? task.id)
                } else if room.status == .active {
                    Panel {
                        Button("领取任务", systemImage: "plus.circle") {
                            Task { await session.claimPlayerTask(task.id) }
                        }.buttonStyle(.borderedProminent).controlSize(.large)
                            .disabled(session.busy || !session.canReachRoom || room.isStayActive)
                        if room.isStayActive { Text("滞留结束后可领取。").font(.callout) }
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

    private func usableHintCards(in room: RoomSnapshot, task: GameTask, reviews: [RoomReview]) -> [MarketCard] {
        guard room.status == .active, room.viewer.active, room.viewer.role == .human || room.viewer.role == .ghost,
              task.published, task.eligible != false,
              task.claimed, task.expired != true, task.hintAvailable == true, task.hint == nil,
              !reviews.contains(where: { $0.status == .pending || $0.status == .approved }) else { return [] }
        let available = Set((room.inventory ?? []).filter { $0.quantity > 0 }.map(\.cardId))
        return (room.cards ?? []).filter { $0.effect == "taskHint" && available.contains($0.id) }
    }

    private func unlockHint(using cardID: String) async {
        guard let room = session.room, let task = room.tasks.first(where: { $0.id == taskID }),
              usableHintCards(in: room, task: task, reviews: room.myTaskReviews(for: taskID))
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
            Button(failedAction == "submit" ? "重试提交审核" : record?.status == .pending ? "保存修改并送审" : "提交审核", systemImage: "paperplane") {
                Task { await send("submit") }
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(session.busy || photoLoading || session.room?.status != .active || session.room?.isStayActive == true
                      || (record?.status == .pending && draft.editedLocally != true)
                      || draft.answer.trimmed.isEmpty || draft.answer.trimmed.unicodeScalars.count > 1000)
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
        if action == "submit", session.room?.isStayActive == true {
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
        .confirmationDialog("删除草稿？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除草稿", role: .destructive) {
                guard let item else { return }
                Task {
                    if await session.action("/v2/reviews", ["id": item.id, "kind": item.kind, "action": "delete"], success: "草稿已删除。") {
                        if let taskID = item.taskId { session.saveDraft(TaskDraft(), taskID: taskID) }
                        if item.kind == "capture" { session.saveDraft(TaskDraft(), taskID: CaptureSheet.draftKey(item)) }
                    }
                }
            }
            Button("取消", role: .cancel) {}
        }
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
