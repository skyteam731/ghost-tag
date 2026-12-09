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

    func matches(_ filter: PlayerTaskFilter, hasDeadline: Bool) -> Bool {
        switch filter {
        case .all: true
        case .available: self == .available
        case .claimed: [.claimed, .draft, .returned].contains(self)
        case .reviewing: self == .reviewing
        case .due: hasDeadline && [.available, .claimed, .draft, .returned].contains(self)
        case .finished: [.approved, .expired, .closed, .ended].contains(self)
        }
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
    @State private var locationError: String?
    @State private var zoneLocationError: String?
    @State private var lastLocationAck: Date?
    @State private var sampling = false
    @State private var prefersBackgroundLocation = false
    @Environment(\.scenePhase) private var scenePhase

    private struct NoticesSelection: Identifiable {
        var id: String
    }

    var body: some View {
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
            Text(card.status == .waitlist ? "主持人通过后扣除 \(card.price) 积分。" : "购买将扣除 \(card.price) 积分。")
        }
        .sheet(isPresented: $requestCapture) { CaptureSheet(session: session) }
        .sheet(item: $notices) { selection in noticesSheet(selection) }
        .sheet(isPresented: $showAlerts) { RoomAlertSettings() }
        .task(id: locationRun) { await updateLocation() }
        .onAppear { updateBackgroundMode() }
        .onChange(of: locationRun) { _ in updateBackgroundMode() }
        .onDisappear { sampler.setBackgroundUpdates(false, highAccuracy: false) }
    }

    private var gameTab: some View {
        NavigationStack {
            RoomScroll {
                RoomSummary(room: room, receivedAt: session.receivedAt)
                if let result = room.result { ResultPanel(result: result) }
                SessionFeedback(session: session)
                todoPanel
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

    private var todoPanel: some View {
        Panel {
            SectionTitle("待办")
            let todos = room.todos ?? []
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

    private func todoIcon(_ kind: String) -> String {
        ["task": "checklist", "announcement": "megaphone", "review": "checkmark.seal",
         "location": "location", "card": "rectangle.on.rectangle.angled", "result": "flag.checkered"][kind] ?? "arrow.right"
    }

    private func openTodo(_ item: RoomTodo) {
        switch item.kind {
        case "task":
            if let id = item.targetId { tasksPath = [id] }
            tab = .tasks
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
        NavigationStack(path: $tasksPath) {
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
                if filteredTasks.isEmpty {
                    Panel {
                        Text(room.tasks.isEmpty ? "等待主持人发布任务。" : "没有符合搜索或筛选条件的任务。")
                            .foregroundStyle(.secondary)
                        if !room.tasks.isEmpty {
                            Button("重置筛选") { taskSearch = ""; taskFilter = .all }.controlSize(.large)
                        }
                    }
                }
                ForEach(filteredTasks) { task in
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
                PlayerTaskView(session: session, taskID: taskID)
            }
        }
    }

    private var filteredTasks: [GameTask] {
        let query = taskSearch.trimmed
        let matches = room.tasks.filter { task in
            let fields = [task.title, task.categoryLabel, task.prompt] + (task.tags ?? [])
            let found = query.isEmpty || fields.contains { $0.localizedStandardContains(query) }
            let deadline = task.endsAt.flatMap(RoomSnapshot.date) != nil
            return found && taskState(task).matches(taskFilter, hasDeadline: deadline)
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
                PlayerReviewView(session: session, reviewID: id)
            }
        }
    }

    private var locationTab: some View {
        NavigationStack {
            RoomScroll {
                SessionFeedback(session: session)
                Panel {
                    if supportsLiveTracking {
                        StatusPill(text: room.locationSharing?.publicActive == true ? "全场共享进行中" : "全场共享未开启", symbol: "location")
                        Toggle("自动共享", isOn: consent(scope: "liveAuto"))
                            .disabled(session.busy || !room.canConfigure)
                        Text("开启后，每 30 秒仅向主持人回传。你如果在全场共享名单内，进入共享时段后自动加入，每 5 秒向本房间的两队玩家和主持人共享位置。")
                            .font(.callout).foregroundStyle(.secondary)
                        if room.locationSharing?.publicActive == true {
                            Toggle("加入位置共享", isOn: consent(scope: "liveJoin"))
                                .disabled(session.busy || !locationPhase || room.liveLocationEligible == false)
                            if room.liveLocationEligible == false {
                                Text("主持人未将你加入本次全场共享名单。").font(.callout)
                            } else if room.liveAutoConsent == true && room.liveLocationJoined != true {
                                Text("已跳过本次全场共享，仍每 30 秒向主持人回传。").font(.callout)
                            }
                        }
                        if room.liveAutoConsent == true || room.liveLocationJoined == true {
                            Button("停止所有位置共享") {
                                Task { await session.action("/v2/location/consent", ["enabled": false, "scope": "liveStop"]) }
                            }.disabled(session.busy)
                        }
                    } else if room.locationSharing?.enabled == true {
                        if room.locationSharing?.publicationMode != nil {
                            Text("主持人请求全场共享位置。你可以手动发送一次，或开启自动回传给主持人。")
                            Toggle("允许全场看到我的共享位置", isOn: consent(scope: "public"))
                                .disabled(session.busy || !locationPhase)
                            Text(room.locationSharing?.publicActive == true ? "全场展示已开启" : "全场展示已关闭")
                                .font(.callout).foregroundStyle(.secondary)
                            if room.positions?.contains(where: { $0.id == room.viewer.id }) == true || room.locationConsent == true {
                                Button("停止共享并撤回位置") {
                                    Task { await session.action("/v2/location/consent", ["enabled": false]) }
                                }.disabled(session.busy)
                            }
                        } else {
                            Text("主持人与同阵营队友可以看到你共享的最新位置。")
                        }
                        Toggle("每 \(room.locationSharing?.intervalMinutes ?? 1) 分钟自动共享", isOn: consent(scope: "auto"))
                            .disabled(session.busy || !locationPhase)
                    }
                    if let manualMode = manualSharingMode(in: room) {
                        Button("立即发送当前位置", systemImage: "location.circle") {
                            Task { await sampleAndSend(mode: manualMode, checkZone: false, manual: true) }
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
        if sampling { ProgressView("正在获取并发送位置…") }
        if locationPhase, let lastLocationAck {
            Label {
                Text("上次服务器确认 \(lastLocationAck, format: .dateTime.hour().minute().second())")
            } icon: { Image(systemName: "checkmark.circle") }
                .font(.callout).foregroundStyle(.secondary)
        } else if mayShareAutomatically {
            Text("等待服务器确认第一次回传。").font(.callout).foregroundStyle(.secondary)
        }
        if locationPhase, let locationError {
            Label("位置未发送：\(locationError)", systemImage: "exclamationmark.circle")
                .font(.callout)
        }
    }

    private var locationAudience: String {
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

    private func consent(scope: String) -> Binding<Bool> {
        Binding(
            get: {
                switch scope {
                case "penalty": room.penaltyLocationConsent == true
                case "public": room.publicLocationConsent == true
                case "liveAuto": room.liveAutoConsent == true
                case "liveJoin": room.liveLocationJoined == true
                default: room.locationConsent == true
                }
            },
            set: { enabled in Task {
                await session.action("/v2/location/consent", ["enabled": enabled, "scope": scope])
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
        guard isLocationActive(state) else { return nil }
        if state.locationSharing?.liveTracking == true {
            if state.liveLocationEligible != false && state.liveLocationJoined == true
                && state.locationSharing?.publicActive == true { return "live" }
            return state.liveAutoConsent == true ? "background" : nil
        }
        return state.locationSharing?.enabled == true && state.locationConsent == true ? "auto" : nil
    }

    private func manualSharingMode(in state: RoomSnapshot) -> String? {
        guard isLocationActive(state) else { return nil }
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
                    lastLocationAck = Date()
                    locationError = nil
                } catch {
                    if !Task.isCancelled { locationError = locationFailureDescription(error) }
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
                if mode != nil { locationError = locationFailureDescription(error) }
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
        let records = room.reviewItems.filter { $0.taskId == task.id }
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

    var body: some View {
        RoomScroll {
            SessionFeedback(session: session)
            if let room = session.room, let task = room.tasks.first(where: { $0.id == taskID }) {
                Panel { TaskCardText(task: task, reward: task.rewardCardId.map(room.cardName)) }
                let records = room.reviewItems.filter { $0.taskId == taskID }
                let approved = records.first { $0.status == .approved }
                let preferred = records.first { $0.id == preferredReviewID && $0.isEditable }
                let editable = preferred ?? records.first { $0.status == .pending } ?? records.first { $0.status == .draft }
                    ?? records.first { $0.status == .rejected }
                if let approved {
                    Panel {
                        StatusPill(text: approved.status.label)
                        ReviewEvidence(item: approved, session: session)
                        if let note = approved.note { Text(note) }
                    }
                } else if task.expired == true {
                    Panel {
                        Text("任务已截止。").foregroundStyle(.secondary)
                        if let editable, editable.status == .pending {
                            StatusPill(text: "截止前已提交，等待审核")
                            ReviewEvidence(item: editable, session: session)
                        }
                    }
                } else if task.eligible == false || !room.viewer.active {
                    Panel { Text("当前没有领取这张任务的资格。").foregroundStyle(.secondary) }
                } else if task.claimed, room.canConfigure {
                    PlayerTaskEditor(session: session, task: task, record: editable).id(editable?.id ?? task.id)
                } else if room.status == .active {
                    Panel {
                        Button("领取任务", systemImage: "plus.circle") {
                            Task { await session.action("/tasks/\(task.id)/claim", success: "已领取任务。") }
                        }.buttonStyle(.borderedProminent).controlSize(.large).disabled(session.busy)
                    }
                } else {
                    Panel { Text("当前阶段无法领取或提交任务。").foregroundStyle(.secondary) }
                }
            } else {
                Panel { Text("此任务已不可用。").foregroundStyle(.secondary) }
            }
        }.navigationTitle("任务详情")
    }
}

private struct PlayerTaskEditor: View {
    @ObservedObject var session: GameSession
    let task: GameTask
    let record: RoomReview?
    @Environment(\.dismiss) private var dismiss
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
            .disabled(session.busy || photoLoading || session.room?.status != .active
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
        var body = ["kind": "task", "action": action, "taskId": task.id, "answer": draft.answer.trimmed]
        if let record { body["id"] = record.id }
        if photoChanged { body["photo"] = draft.photo?.base64EncodedString() ?? "" }
        if await session.action("/v2/reviews", body, success: action == "draft" ? "草稿已同步到房间。" : "任务已送审。") {
            session.saveDraft(TaskDraft(), taskID: task.id)
            draft.photo = nil
            draft.removedPhoto = nil
            draft.editedLocally = nil
            failedAction = nil
            if action == "submit" { dismiss() }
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
                            PlayerTaskView(session: session, taskID: id, preferredReviewID: item.id)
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
