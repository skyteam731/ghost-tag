#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

private enum GMPage: String, CaseIterable, Identifiable {
    case overview = "总览"
    case plan = "比赛计划"
    case tasks = "任务"
    case cards = "卡片目录"
    case location = "位置共享"
    case reviews = "审核"
    case announcements = "公告"

    var id: Self { self }

    var icon: String {
        switch self {
        case .overview: "rectangle.grid.2x2"
        case .plan: "calendar.badge.clock"
        case .tasks: "checklist"
        case .cards: "rectangle.on.rectangle.angled"
        case .location: "location"
        case .reviews: "checkmark.seal"
        case .announcements: "megaphone"
        }
    }
}

private enum GMReviewKind: Hashable {
    case all
    case nonCapture
    case kind(String)

    func matches(_ review: RoomReview) -> Bool {
        switch self {
        case .all: true
        case .nonCapture: review.kind != "capture"
        case let .kind(kind): review.kind == kind
        }
    }
}

struct GMRoomView: View {
    private struct StartConfirmation {
        let revision: Int
        let unreadyCount: Int
    }

    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    @State private var page: GMPage? = .overview
    @State private var requestEnd = false
    @State private var startConfirmation: StartConfirmation?
    @State private var taskFilter = ""
    @State private var publication = "全部"
    @State private var publishSelection: Set<String> = []
    @State private var confirmBatch = false
    @State private var announcement = ""
    @State private var sendingAnnouncement = false
    @State private var selectedReview: RoomReview?
    @State private var showBatchReviews = false
    @State private var reviewFilter = ""
    @State private var pendingReviewsOnly = false
    @State private var reviewKind = GMReviewKind.all
    @State private var selectedEditor: GMEditor?
    @State private var noticeAttachments: [AnnouncementAttachment] = []
    @State private var importing = false
    @State private var uploading = false
    @State private var uploadError: String?
    @State private var mediaKind = "file"
    @State private var showAlerts = false
    @State private var showingLiveMap = false
    @State private var editingMatch = false
    @State private var planDraft: GMPlanDraft?

    var body: some View {
        NavigationSplitView {
            List(selection: $page) {
                Section("主持台") {
                    ForEach(GMPage.allCases) { item in
                        Label(item.rawValue, systemImage: item.icon)
                            .badge(item == .reviews ? pendingCount : 0)
                            .tag(item)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 196, max: 240)
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    SyncIndicator(state: session.syncState)
                    Button("关闭当前房间", systemImage: "rectangle.portrait.and.arrow.right") { session.clearSession() }
                        .disabled(session.busy)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
        } detail: {
            ScrollViewReader { scroll in
                RoomScroll(width: 850) {
                    ScreenHeading((page ?? .overview).rawValue)
                    SessionFeedback(session: session)
                    switch page ?? .overview {
                    case .overview: overview { scroll.scrollTo("playerRoster", anchor: .top) }
                    case .plan:
                        GMMatchPlan(room: room, session: session, editing: $planDraft,
                                    openSettings: { selectedEditor = .location }, newTask: { selectedEditor = .task(nil) })
                    case .tasks: tasks
                    case .cards: cards
                    case .location: location
                    case .reviews: reviews
                    case .announcements: announcements
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                GMMatchStatusBar(room: room, session: session) { showPendingReviews(.all) }
                if session.pendingGMExit != nil {
                    HStack {
                        Label("本机已停止发送，正在撤回主持人位置。", systemImage: "location.slash")
                        Spacer()
                        Button("立即重试") { Task { await session.retryGMExit() } }
                    }.padding(10)
                }
            }
            .toolbar {
                Menu("设置", systemImage: "gearshape") {
                    Button(room.status == .active ? "查看位置共享设置" : "位置共享设置") { selectedEditor = .location }
                        .disabled(!room.canConfigure)
                    Button("前往位置共享") { page = .location }
                    Button("通知设置") { showAlerts = true }
                }
                Button("刷新房间", systemImage: "arrow.clockwise") {
                    Task { await session.refresh() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        .task(id: session.pendingGMExit) {
            guard let window = session.pendingGMExit else { return }
            while !Task.isCancelled && session.pendingGMExit == window {
                await session.retryGMExit()
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            }
        }
        .sheet(isPresented: $editingMatch) {
            GMPausedMatch(session: session, room: room)
        }
        .sheet(item: $planDraft) { draft in
            GMPlanEditor(session: session, draft: draft) {
                publishSelection.removeAll()
            }
        }
        .sheet(isPresented: $showingLiveMap) {
            GMLiveMap(session: session)
        }
        .sheet(item: $selectedReview) { review in
            ReviewSheet(session: session, room: room, review: review, filteredNextPending: nextPendingReview) {
                selectedReview = $0
            }
            .id(review.id)
        }
        .sheet(isPresented: $showBatchReviews) {
            GMReviewBatch(session: session, candidates: filteredReviews)
        }
        .sheet(isPresented: $showAlerts) { RoomAlertSettings() }
        .sheet(item: $selectedEditor) { editor in
            switch editor {
            case let .task(task): GMTaskEditor(session: session, room: room, task: task)
            case let .copyTask(task): GMTaskEditor(session: session, room: room, task: task, copying: true)
            case .batchPlayers: GMBatchPlayerEditor(session: session, room: room)
            case let .card(card): GMCardEditor(session: session, card: card)
            case let .player(player): GMPlayerEditor(session: session, room: room, player: player)
            case .location: GMLocationSettings(session: session, room: room)
            case let .attachment(kind):
                GMInlineAttachmentEditor(kind: kind, cards: room.cards ?? []) { attachment in
                    guard !sendingAnnouncement, noticeAttachments.count < 8 else { return }
                    noticeAttachments.append(attachment)
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: importTypes) { result in
            switch result {
            case let .success(url):
                guard !sendingAnnouncement, !uploading, noticeAttachments.count < 8 else { return }
                let kind = mediaKind
                uploading = true
                uploadError = nil
                Task { await upload(url, kind: kind) }
            case let .failure(error): uploadError = error.localizedDescription
            }
        }
        .confirmationDialog("结束这局游戏？", isPresented: $requestEnd, titleVisibility: .visible) {
            Button("结束并结算", role: .destructive) {
                Task { await control(.end) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("游戏将进入结算，玩家无法继续领取和提交任务。")
        }
        .confirmationDialog("现在开始游戏？", isPresented: Binding(
            get: { startConfirmation != nil }, set: { if !$0 { startConfirmation = nil } }
        ), titleVisibility: .visible, presenting: startConfirmation) { confirmation in
            Button("仍然开始") {
                Task { await control(.start, expectedRevision: confirmation.revision) }
            }
            Button("取消", role: .cancel) {}
        } message: { confirmation in
            Text("还有 \(confirmation.unreadyCount) 名玩家未准备。")
        }
    }

    private var pendingCount: Int {
        room.reviewItems.filter { $0.status == .pending }.count
    }

    private func overview(showRoster: @escaping () -> Void) -> some View {
        let readyIDs = room.readyPlayerIds.map { Set($0) }
        return Group {
            Panel {
                Text(room.name).font(.title.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("房间码 \(room.code)").font(.callout.monospaced())
                    .foregroundStyle(.secondary).textSelection(.enabled)
                HStack(spacing: 24) {
                    teamScore(.human, score: room.scores.human)
                    teamScore(.ghost, score: room.scores.ghost)
                }
            }
            if let result = room.result {
                ResultPanel(result: result)
                if room.locationSharing?.retainLastPoint == true || (room.locationHistoryCount ?? 0) > 0 {
                    Button("查看各轮共享位置", systemImage: "clock.arrow.circlepath") { page = .location }
                }
                settlement
            } else if room.status == .waiting {
                preparation(readyIDs: readyIDs, showRoster: showRoster)
            } else {
                matchActions
            }
            if !room.status.controls.isEmpty {
                Panel {
                    SectionTitle("游戏控制")
                    HStack(spacing: 10) {
                        ForEach(room.status.controls.filter { $0 == .start || $0 == .end }) { action in
                            Button(action.label, systemImage: action.icon, role: action == .end ? .destructive : nil) {
                                if action == .end { requestEnd = true }
                                else { beginStart(readyIDs: readyIDs) }
                            }
                            .controlSize(.large)
                            .disabled(session.busy || (action == .start && activePlayers <= room.ghostCount))
                        }
                        Spacer()
                        if room.status == .waiting {
                            Menu("邀请玩家", systemImage: "person.badge.plus") {
                                if let invite = invitationText {
                                    Button("复制服务器地址和房间码") {
                                        copyInvitation(invite, feedback: "已复制服务器地址和房间码。")
                                    }
                                    ShareLink(item: invite) { Label("分享邀请文字", systemImage: "square.and.arrow.up") }
                                }
                                Button("复制房间码") {
                                    copyInvitation(room.code, feedback: "已复制房间码。")
                                }
                                if let invite = inviteURL {
                                    Button("复制网页邀请链接") {
                                        copyInvitation("https://insetext.com/ghost/#join=\(room.code)", feedback: "已复制网页邀请链接。")
                                    }
                                    ShareLink(item: invite, message: Text("加入鬼抓人房间 \(room.code)")) {
                                        Label("分享应用邀请链接", systemImage: "link")
                                    }
                                }
                            }.controlSize(.large)
                        }
                    }
                    if room.status == .waiting, activePlayers <= room.ghostCount {
                        Text("当前有 \(activePlayers) 人，至少需要 \(room.ghostCount + 1) 人才能开始。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Panel {
                HStack {
                    SectionTitle("玩家 · \(activePlayers) 人在房间")
                    Spacer()
                    if room.connectedPlayerIds != nil {
                        Button("批量管理") { selectedEditor = .batchPlayers }
                            .disabled(!room.canConfigure || activePlayers == 0)
                    }
                }
                if room.status != .waiting, let connected = room.connectedPlayerIds {
                    Text("实时连接 \(room.players.filter { $0.active && connected.contains($0.id) }.count) 人")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if room.players.isEmpty { Text("请把房间码发给玩家。").foregroundStyle(.secondary) }
                ForEach(room.players) { player in
                    HStack {
                        PlayerRow(player: player)
                        if room.status == .waiting, player.active, let readyIDs {
                            let isReady = readyIDs.contains(player.id)
                            StatusPill(text: isReady ? "已准备" : "未准备", symbol: isReady ? "checkmark.circle" : nil)
                        }
                        if player.active, let connected = room.connectedPlayerIds {
                            StatusPill(text: connected.contains(player.id) ? "实时连接" : "未建立实时连接")
                        }
                        Button("管理玩家") { selectedEditor = .player(player) }
                            .disabled(!room.canConfigure)
                    }
                    if player.id != room.players.last?.id { Divider() }
                }
            }.id("playerRoster")
        }
    }

    private func preparation(readyIDs: Set<String>?, showRoster: @escaping () -> Void) -> some View {
        let players = room.players.filter(\.active)
        let readyCount = readyIDs.map { ids in players.filter { ids.contains($0.id) }.count }
        let readyLabel = readyCount.map { "\($0)/\(players.count) 人已准备" } ?? "\(players.count) 人在房间"
        let published = room.tasks.filter(\.published)
        let expiredCount = published.filter { $0.expired == true }.count
        return Panel {
            SectionTitle("赛前准备")
            HStack(spacing: 12) {
                Button(readyLabel, systemImage: "person.2", action: showRoster)
                    .help("查看玩家名单")
                if let connected = room.connectedPlayerIds {
                    Text("实时连接 \(players.filter { connected.contains($0.id) }.count) 人")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 12) {
                Button("开场可用任务 · \(published.count - expiredCount) 项", systemImage: "checklist") {
                    taskFilter = ""
                    publication = "已发布"
                    page = .tasks
                }
                if expiredCount > 0 {
                    Label("\(expiredCount) 项已截止", systemImage: "exclamationmark.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                Button(preparationLocationLabel, systemImage: "location") { selectedEditor = .location }
                Spacer()
                ExportOpeningPreset(room: room)
            }
            planShortcut
            if published.count == expiredCount, room.planEvents?.contains(where: { ($0.taskCount ?? 0) > 0 }) == false {
                Label("还没有可玩的任务。可先发布开场任务，或在计划中安排放题。", systemImage: "lightbulb")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var planShortcut: some View {
        if let events = room.planEvents, room.canConfigure {
            HStack {
                Button("比赛计划 · \(events.count) 个事件", systemImage: "calendar.badge.clock") { page = .plan }
                if let next = events.first {
                    let group = events.prefix { $0.minute == next.minute }
                    Text(group.compactMap { GMEventKind(rawValue: $0.kind)?.label }.joined(separator: "、"))
                    Spacer()
                    GMPlanClock(event: next, room: room, receivedAt: session.receivedAt)
                }
            }
        }
    }

    private var preparationLocationLabel: String {
        guard let sharing = room.locationSharing, sharing.sharingDisabled != true else { return "位置共享已关闭" }
        if !sharing.enabled { return sharing.liveTracking == true ? "位置共享 · 仅主持人可见" : "位置共享已关闭" }
        return switch sharing.publicationMode {
        case "rounds": "分轮公开 · 每 \(sharing.intervalMinutes) 分钟"
        case "manual": "位置共享 · 手动开启"
        case "timetable": "共享时刻表 · \(sharing.scheduleMinutes?.count ?? 0) 个时刻"
        case "automatic": sharing.startsAt == nil ? "位置共享 · 比赛期间开放" : "位置共享 · 按时段开放"
        default: "位置共享 · 队友和主持人"
        }
    }

    private func beginStart(readyIDs: Set<String>?) {
        let revision = readyIDs == nil ? nil : room.revision
        if let revision, let readyIDs {
            let unreadyCount = room.players.filter { $0.active && !readyIDs.contains($0.id) }.count
            if unreadyCount > 0 {
                startConfirmation = StartConfirmation(revision: revision, unreadyCount: unreadyCount)
                return
            }
        }
        Task { await control(.start, expectedRevision: revision) }
    }

    private func teamScore(_ role: GameRole, score: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            RoleBadge(role: role)
            Text("\(score.formatted()) 分").font(.title.weight(.semibold).monospacedDigit())
        }
        .accessibilityElement(children: .combine)
    }

    private var activePlayers: Int { room.players.filter(\.active).count }

    private var invitationText: String? {
        guard let host = session.saved?.host else { return nil }
        return "加入鬼抓人房间\n服务器地址：\(host)\n房间码：\(room.code)"
    }

    private func copyInvitation(_ text: String, feedback: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        session.feedback = feedback
    }

    private var inviteURL: URL? {
        guard session.saved?.host == PlayerInvitation.standardServer else { return nil }
        return URL(string: "ghosttag://join?room=\(room.code)")
    }

    private var matchActions: some View {
        let captures = room.reviewItems.filter { $0.status == .pending && $0.kind == "capture" }
        let others = room.reviewItems.filter { $0.status == .pending && $0.kind != "capture" }
        let soon = room.tasks.filter(dueSoon)
        return Panel {
            SectionTitle("本局待处理")
            planShortcut
            if !captures.isEmpty {
                Button("抓捕待审 · \(captures.count) 条", systemImage: "flag") { showPendingReviews(.kind("capture")) }
                    .buttonStyle(.borderedProminent)
            }
            Button("其他待审 · \(others.count) 条") { showPendingReviews(.nonCapture) }
            Button("5 分钟内截止 · \(soon.count) 项") {
                taskFilter = ""
                publication = "即将截止"
                page = .tasks
            }
            if room.status == .active && room.locationSharing?.publicActive == true {
                Button("加入实时地图", systemImage: "map") { showingLiveMap = true }
            } else if room.status == .paused {
                HStack {
                    if room.locationSharing?.scheduleMinutes != nil {
                        Button("修改名称与总时长", systemImage: "timer") { editingMatch = true }
                    }
                    Button("调整位置共享与时刻表", systemImage: "calendar.badge.clock") { selectedEditor = .location }
                }
                Text("暂停期间可编辑时刻表和共享名单，也可在下方管理玩家。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func showPendingReviews(_ kind: GMReviewKind) {
        reviewFilter = ""
        pendingReviewsOnly = true
        reviewKind = kind
        page = .reviews
    }

    private var settlement: some View {
        Panel {
            SectionTitle("结算明细")
            ForEach([GameRole.human, .ghost], id: \.rawValue) { role in
                let players = room.players.filter { $0.role == role }
                DisclosureGroup(role.label + " · \(role == .human ? room.scores.human : room.scores.ghost) 分") {
                    ForEach(players) { player in
                        Text("\(player.nickname) · \(player.score) 分")
                        ForEach(room.reviewItems.filter { $0.kind == "score" && $0.playerId == player.id }) { review in
                            Text("\(review.title) · \(review.delta ?? 0) 分 · \(review.status.label)")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Button("复制赛果") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("\(room.name)\n\(room.result?.headline ?? "")\n人类 \(room.scores.human) 分 · 鬼 \(room.scores.ghost) 分", forType: .string)
                session.feedback = "已复制赛果。"
            }
        }
    }

    private var tasks: some View {
        Group {
            Panel {
                HStack(spacing: 12) {
                    TextField("搜索任务名称或类别", text: $taskFilter)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("搜索任务名称或类别")
                    Picker("发布状态", selection: $publication) {
                        Text("全部").tag("全部")
                        Text("未发布").tag("未发布")
                        if room.planVersion != nil { Text("已排期").tag("已排期") }
                        Text("已发布").tag("已发布")
                        Text("即将截止").tag("即将截止")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 385)
                }
                Button("新建任务", systemImage: "plus") { selectedEditor = .task(nil) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!room.canConfigure)
                Text("已发布 \(room.tasks.filter(\.published).count) / \(room.tasks.count)")
                    .font(.subheadline).foregroundStyle(.secondary)
                if room.connectedPlayerIds != nil && !batchTasks.isEmpty {
                    HStack {
                        Button("立即发布 · \(batchTasks.count) 项…") { confirmBatch = true }
                        if room.planVersion != nil {
                            Button("安排放题…", systemImage: "calendar.badge.plus") {
                                planDraft = GMPlanDraft(room: room, selected: Set(batchTasks.map(\.id)))
                            }.disabled(batchTasks.contains { $0.releaseMinute != nil || $0.endsAt != nil })
                        }
                        Button("取消选择") { publishSelection.removeAll() }
                    }.disabled(session.busy || !room.canConfigure || batchTasks.count > 100)
                    if batchTasks.contains(where: { $0.releaseMinute != nil }) {
                        Text("已排期的任务可在比赛计划中改期。立即发布会取消该任务原有的排期。").foregroundStyle(.secondary)
                    } else if batchTasks.contains(where: { $0.endsAt != nil }) {
                        Text("指定日历截止的任务需先改为限时或不限时，才能安排放题。").foregroundStyle(.secondary)
                    }
                }
            }
            if filteredTasks.isEmpty {
                Panel { Text("没有匹配的任务牌。").foregroundStyle(.secondary) }
            }
            ForEach(filteredTasks) { task in
                Panel {
                    HStack(alignment: .center, spacing: 24) {
                        VStack(alignment: .leading, spacing: 6) {
                            TaskCardText(task: task, reward: task.rewardCardId.map(room.cardName))
                            if let minutes = task.estimatedMinutes, minutes > 0 {
                                Label("预计 \(minutes) 分钟", systemImage: "clock")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if task.hintAvailable == true {
                                Label("已配置任务提示", systemImage: "lightbulb")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                        VStack(alignment: .trailing, spacing: 8) {
                            if !task.published, let minute = task.releaseMinute,
                               let event = room.planEvents?.first(where: { $0.kind == "tasks" && $0.minute == minute }) {
                                Button("第 \(minute) 分钟放题", systemImage: "calendar.badge.clock") {
                                    planDraft = GMPlanDraft(room: room, event: event)
                                }
                            } else {
                                StatusPill(text: task.expired == true ? "已截止" : task.published ? "已发布" : "未发布")
                            }
                            Button("编辑任务") { selectedEditor = .task(task) }
                            Button("复制任务") { selectedEditor = .copyTask(task) }
                            if !task.published {
                                if room.connectedPlayerIds != nil {
                                    Toggle("选择任务", isOn: Binding(
                                        get: { publishSelection.contains(task.id) },
                                        set: { if $0 { publishSelection.insert(task.id) } else { publishSelection.remove(task.id) } }
                                    )).disabled(!publishSelection.contains(task.id) && batchTasks.count >= 100)
                                } else {
                                    Button("发布任务") {
                                        Task { await session.action("/tasks/\(task.id)/publish", success: "「\(task.title)」已发布。") }
                                    }
                                }
                            }
                        }
                        .controlSize(.large)
                        .disabled(!room.canConfigure || session.busy || task.expired == true)
                    }
                }
            }
        }
        .alert("确认发布 \(batchTasks.count) 项任务", isPresented: $confirmBatch) {
            Button("取消", role: .cancel) {}
            Button("发布") {
                Task {
                    if await session.action("/v2/tasks/publish-batch", ["taskIds": batchTasks.map(\.id)], success: "选中的任务已发布。") {
                        publishSelection.removeAll()
                    }
                }
            }
        } message: {
            Text(batchTasks.prefix(12).map(\.title).joined(separator: "、") + (batchTasks.count > 12 ? "等" : ""))
        }
    }

    private var batchTasks: [GameTask] {
        room.tasks.filter { !$0.published && $0.expired != true && publishSelection.contains($0.id) }
    }

    private func dueSoon(_ task: GameTask) -> Bool {
        guard task.published, task.expired != true, let end = task.endsAt.flatMap(RoomSnapshot.date),
              let now = RoomSnapshot.date(room.pausedAt ?? room.serverNow) else { return false }
        return end.timeIntervalSince(now) <= 300
    }

    private var filteredTasks: [GameTask] {
        room.tasks.filter { task in
            let keyword = taskFilter.trimmed
            let matches = keyword.isEmpty || task.title.localizedStandardContains(keyword)
                || task.categoryLabel.localizedStandardContains(keyword)
                || task.tags?.contains { $0.localizedStandardContains(keyword) } == true
            guard matches else { return false }
            switch publication {
            case "即将截止": return dueSoon(task)
            case "已排期": return !task.published && task.releaseMinute != nil && room.canConfigure
            case "全部": return true
            default: return task.published == (publication == "已发布")
            }
        }
    }

    private var reviews: some View {
        let sorted = filteredReviews(in: room)
        let kinds = reviewKindOptions(in: room)
        return Group {
            Panel {
                TextField("搜索玩家或审核标题", text: $reviewFilter).textFieldStyle(.roundedBorder)
                HStack {
                    Picker("审核类型", selection: $reviewKind) {
                        Text("全部").tag(GMReviewKind.all)
                        Text("非抓捕").tag(GMReviewKind.nonCapture)
                        ForEach(kinds, id: \.kind) { option in
                            Text(option.label).tag(GMReviewKind.kind(option.kind))
                        }
                    }
                    Toggle("仅待审", isOn: $pendingReviewsOnly)
                }
                if room.supportsReviewBatch == true && [.active, .paused].contains(room.status) {
                    let pendingTasks = sorted.filter(GMReviewSelection.eligible).count
                    HStack {
                        Button("批量审核任务…", systemImage: "checklist") { showBatchReviews = true }
                            .disabled(pendingTasks == 0 || session.busy)
                        Text("当前筛选下 \(pendingTasks) 条待审任务 · 抓捕须单独确认")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if sorted.isEmpty {
                Panel {
                    Text(room.reviewItems.isEmpty ? "暂无审核记录。" : "没有符合当前条件的审核。")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(sorted) { item in
                Panel {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).font(.headline)
                            Text("\(item.kindLabel) · \(room.playerName(item.playerId))").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        StatusPill(text: item.status.label)
                        Button("查看详情") { selectedReview = item }.controlSize(.large)
                    }
                }
            }
        }
    }

    private func reviewKindOptions(in snapshot: RoomSnapshot) -> [(kind: String, label: String)] {
        var labels = ["capture": "抓捕", "task": "任务", "purchase": "购卡", "redeem": "用卡申请", "score": "积分", "change": "玩家调整"]
        for item in snapshot.reviewItems { labels[item.kind] = item.kindLabel }
        if case let .kind(kind) = reviewKind, labels[kind] == nil { labels[kind] = kind }
        return labels.map { (kind: $0.key, label: $0.value) }
            .sorted { $0.label == $1.label ? $0.kind < $1.kind : $0.label < $1.label }
    }

    private func filteredReviews(in snapshot: RoomSnapshot) -> [RoomReview] {
        let query = reviewFilter.trimmed
        return snapshot.reviewItems.filter { item in
            (!pendingReviewsOnly || item.status == .pending) && reviewKind.matches(item) &&
            (query.isEmpty || item.title.localizedStandardContains(query) ||
             snapshot.playerName(item.playerId).localizedStandardContains(query))
        }
        .sorted { (reviewRank($0), $0.id) < (reviewRank($1), $1.id) }
    }

    private func nextPendingReview(in snapshot: RoomSnapshot, after reviewID: String) -> RoomReview? {
        let candidates = filteredReviews(in: snapshot).filter {
            $0.kind != "capture" && $0.status == .pending &&
            ($0.kind == "score" || [.active, .paused].contains(snapshot.status))
        }
        guard let next = candidates.first(where: { $0.id > reviewID }) else {
            return candidates.first { $0.id != reviewID }
        }
        return next
    }

    private func reviewRank(_ item: RoomReview) -> Int {
        guard item.status == .pending else { return 2 }
        return item.kind == "capture" ? 0 : 1
    }

    private var cards: some View {
        Group {
            Panel {
                Button("新建卡片", systemImage: "plus") { selectedEditor = .card(nil) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!room.canConfigure)
                if room.cards?.isEmpty != false { Text("还没有卡片。").foregroundStyle(.secondary) }
            }
            ForEach(room.cards ?? []) { card in
                Panel {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(card.title).font(.headline)
                            Text("\(card.price) 积分").foregroundStyle(.secondary)
                            if !card.description.isEmpty { Text(card.description) }
                            if let effect = card.effect, let label = ["bonus3":"仅奖励 · +3 分", "skipShare":"免下一轮共享", "stay3":"对手滞留 3 分钟"][effect] {
                                Text(label).font(.callout).foregroundStyle(.secondary)
                            }
                            if card.effect == "taskHint" {
                                Label("可解锁任务提示", systemImage: "lightbulb")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        CardStatusPill(status: card.status)
                        Button("编辑卡片") { selectedEditor = .card(card) }.disabled(!room.canConfigure)
                    }
                }
            }
        }
    }

    private var location: some View {
        Group {
            if room.canConfigure {
                Panel {
                    if let sharing = room.locationSharing, sharing.sharingDisabled != true {
                        TimelineView(.periodic(from: .now, by: 1)) { tick in
                            let expiry = room.liveMapExpiry(receivedAt: session.receivedAt)
                            LiveLocationStatus(room: room, sharing: sharing, receivedAt: session.receivedAt,
                                               expired: expiry.map { $0 <= tick.date } ?? false)
                        }
                        if sharing.enabled {
                            if let ids = sharing.participantIds { Text("指定名单 · \(ids.count) 名玩家") }
                            else { Text("房间内所有玩家均可加入") }
                            GMSharingControl(session: session, room: room, sharing: sharing)
                        }
                        if room.status == .active && (sharing.liveTracking == true || sharing.enabled) {
                            Button("加入实时地图", systemImage: "map") { showingLiveMap = true }
                                .controlSize(.large).buttonStyle(.borderedProminent)
                            Text("查看已收到的位置。进入地图不会公开主持人的位置。")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    } else {
                        SectionTitle("位置共享已关闭")
                    }
                    if room.status == .active {
                        Label("暂停后可编辑共享时刻表和玩家名单。", systemImage: "pause.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Button("设置位置共享与时刻表", systemImage: "gearshape") { selectedEditor = .location }
                            .controlSize(.large)
                    }
                }
            }
            if room.locationSharing?.retainLastPoint == true || (room.locationHistoryCount ?? 0) > 0 {
                GMHistoryPanel(room: room, session: session).id(room.code)
            } else if !room.canConfigure || room.locationSharing?.scheduleMinutes != nil {
                Panel {
                    Label("本局未开启按轮回看", systemImage: "clock.arrow.circlepath")
                        .foregroundStyle(.secondary)
                }
            }
            RoomLocationContent(room: room, showMap: false, receivedAt: session.receivedAt)
        }
    }

    private var announcements: some View {
        Group {
            Panel {
                SectionTitle("发布公告")
                TextField("公告内容", text: $announcement, axis: .vertical)
                    .lineLimit(3...6)
                    .textFieldStyle(.roundedBorder)
                    .disabled(sendingAnnouncement)
                if announcement.trimmed.unicodeScalars.count > 500 {
                    Text("公告最多 500 个字符。").font(.callout)
                }
                if !noticeAttachments.isEmpty {
                    ForEach(Array(noticeAttachments.enumerated()), id: \.offset) { index, attachment in
                        HStack {
                            Text(announcementAttachmentLabel(attachment))
                            Spacer()
                            Button("移除") { noticeAttachments.remove(at: index) }
                                .disabled(sendingAnnouncement)
                        }
                    }
                }
                Menu("添加附件", systemImage: "paperclip") {
                    Button("照片") { beginImport("photo") }
                    Button("视频") { beginImport("video") }
                    Button("文件") { beginImport("file") }
                    Button("位置") { selectedEditor = .attachment("location") }
                    Button("游戏红包") { selectedEditor = .attachment("redPacket") }
                        .disabled(room.status != .active || noticeAttachments.contains { $0.kind == "redPacket" })
                }
                .disabled(sendingAnnouncement || importing || uploading || noticeAttachments.count >= 8)
                if uploading { ProgressView("正在上传附件…") }
                if sendingAnnouncement { ProgressView("正在发送公告…") }
                if let uploadError { Text(uploadError).font(.callout).foregroundStyle(.secondary) }
                Button("发送给房间玩家", systemImage: "paperplane") {
                    guard !announcementSendDisabled else { return }
                    let message = announcement.trimmed
                    let attachments = noticeAttachments.map(\.payload)
                    sendingAnnouncement = true
                    Task {
                        defer { sendingAnnouncement = false }
                        if await session.action("/v2/announcements", ["message": message, "attachments": attachments], success: "公告已发布。") {
                            announcement = ""
                            noticeAttachments = []
                            uploadError = nil
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(announcementSendDisabled)
            }
            AnnouncementList(announcements: room.announcements, session: session)
        }
    }

    private var announcementSendDisabled: Bool {
        if case .attachment? = selectedEditor { return true }
        return sendingAnnouncement || importing || uploading || session.busy ||
            !(1...500).contains(announcement.trimmed.unicodeScalars.count)
    }

    private func announcementAttachmentLabel(_ attachment: AnnouncementAttachment) -> String {
        let type = ["photo": "照片", "video": "视频", "file": "文件", "location": "位置", "redPacket": "游戏红包"][attachment.kind] ?? "附件"
        guard let name = attachment.name, !name.isEmpty else { return type }
        return "\(type) · \(name)"
    }

    private var importTypes: [UTType] {
        switch mediaKind {
        case "photo": [.image]
        case "video": [.movie]
        default: [.item]
        }
    }

    private func beginImport(_ kind: String) {
        mediaKind = kind
        importing = true
    }

    private func upload(_ url: URL, kind: String) async {
        defer { uploading = false }
        do { noticeAttachments.append(try await session.upload(url, kind: kind)) }
        catch { uploadError = error.localizedDescription }
    }

    private func control(_ action: RoomControl, expectedRevision: Int? = nil) async {
        var payload: [String: Any] = ["action": action.rawValue]
        if let expectedRevision { payload["expectedRevision"] = expectedRevision }
        await session.action("/control", payload)
    }
}

private struct GMMatchStatusBar: View {
    let room: RoomSnapshot
    @ObservedObject var session: GameSession
    var openReviews: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                StatusPill(text: room.status.label, symbol: room.status == .active ? "waveform" : "clock")
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    let seconds = room.remaining(at: timeline.date, receivedAt: session.receivedAt)
                    Text(String(format: "%02d:%02d", seconds / 60, seconds % 60))
                        .font(.system(.headline, design: .monospaced))
                        .monospacedDigit()
                        .accessibilityLabel("剩余 \(seconds / 60) 分 \(seconds % 60) 秒")
                }
                Spacer(minLength: 0)
                if let openReviews {
                    Button(action: openReviews) { pendingLabel }
                        .help("打开待审队列")
                } else {
                    pendingLabel.foregroundStyle(.secondary)
                }
                if let action = room.status.controls.first(where: { $0 == .pause || $0 == .resume }) {
                    Button(action.label, systemImage: action.icon) {
                        Task {
                            guard session.room?.status.controls.contains(action) == true else { return }
                            await session.action("/control", ["action": action.rawValue])
                        }
                    }
                    .disabled(session.busy)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            Divider()
        }
        .background(.bar)
    }

    private var pendingLabel: some View {
        let count = room.reviewItems.filter { $0.status == .pending }.count
        return Label("\(count) 条待审", systemImage: "checkmark.seal")
            .font(.callout)
    }
}

private struct ReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    let review: RoomReview
    let filteredNextPending: (RoomSnapshot, String) -> RoomReview?
    let nextReview: (RoomReview?) -> Void
    @State private var note = ""
    @State private var confirm = false
    @State private var captureToConfirm: RoomReview?
    @State private var evidenceChanged = false

    private var currentRoom: RoomSnapshot { session.room ?? room }
    private var currentItem: RoomReview? { currentRoom.reviewItems.first { $0.id == review.id } }
    private var item: RoomReview { currentItem ?? review }

    var body: some View {
        GMEditorShell(title: item.title, session: session) {
            if currentItem == nil {
                Panel {
                    Text("这条记录暂不可审核。玩家可能已将它改回草稿。")
                }
            } else {
                Panel {
                    Text("\(item.kindLabel) · \(currentRoom.playerName(item.playerId))").font(.headline)
                    StatusPill(text: item.status.label)
                    if let target = item.targetId { Text("目标 · \(currentRoom.playerName(target))") }
                    if item.status == .pending { decisionImpact }
                    if let score = item.delta { Text("积分变动 \(score.formatted(.number.sign(strategy: .always())))") }
                    if let previous = item.note, !previous.isEmpty { Text(previous) }
                    if evidenceChanged {
                        Label("这份凭证已修改，请查看当前版本后再审核。", systemImage: "exclamationmark.circle")
                            .font(.callout)
                    }
                    ReviewEvidence(item: item, session: session)
                        .id(item.revision ?? 0)
                }
                if item.status == .pending {
                    Panel {
                        TextField("审核说明", text: $note, axis: .vertical).lineLimit(2...4).textFieldStyle(.roundedBorder)
                        if note.trimmed.unicodeScalars.count > 250 {
                            Text("审核说明最多 250 字。").font(.callout).foregroundStyle(.secondary)
                        }
                        HStack {
                            Button(approveTitle, systemImage: "checkmark") {
                                if item.kind == "capture" {
                                    captureToConfirm = item
                                    confirm = true
                                } else { decide("approve", reviewed: item) }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!mayApprove)
                            if item.kind != "capture", let next = nextPending {
                                Button("通过并查看下一条") { decide("approve", reviewed: item, next: next) }.disabled(!mayApprove)
                            }
                            Button(item.kind == "score" ? "驳回并撤销积分" : "驳回", role: .destructive) { decide("reject", reviewed: item) }
                                .disabled(!mayReject)
                        }
                        .controlSize(.large)
                        .disabled(session.busy || note.trimmed.unicodeScalars.count > 250)
                    }
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            GMMatchStatusBar(room: currentRoom, session: session)
        }
        .onChange(of: currentItem?.revision) { _ in
            evidenceChanged = true
            confirm = false
        }
        .alert("确认这次抓捕？", isPresented: $confirm, presenting: captureToConfirm) { reviewed in
            Button("确认抓捕", role: .destructive) { decide("confirm", reviewed: reviewed) }
            Button("取消", role: .cancel) {}
        } message: { reviewed in
            Text("\(currentRoom.playerName(reviewed.playerId)) 报告抓到 \(reviewed.targetId.map(currentRoom.playerName) ?? "未知玩家")。确认后将结束本局并判定鬼获胜。")
        }
    }

    private var approveTitle: String {
        switch item.kind {
        case "capture": "确认抓捕"
        case "redeem": "通过并核销 1 张"
        case "purchase": "通过并扣分购卡"
        default: "通过"
        }
    }

    private var card: MarketCard? { currentRoom.cards?.first { $0.id == item.cardId } }
    private var holder: Player? { currentRoom.players.first { $0.id == item.playerId } }
    private var quantity: Int {
        currentRoom.playerSettings?.first { $0.playerId == item.playerId }?
            .inventory.first { $0.cardId == item.cardId }?.quantity ?? 0
    }

    @ViewBuilder private var decisionImpact: some View {
        if item.kind == "redeem" {
            if let card, !card.description.isEmpty { Text(card.description).foregroundStyle(.secondary) }
            if mayApprove {
                Label("核验后「\(card?.title ?? "卡片")」从 \(quantity) 张减为 \(quantity - 1) 张，积分不变。", systemImage: "ticket")
            } else {
                Label("玩家已离开、卡片不足或效果已变更，请核对后驳回。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        } else if item.kind == "purchase", let card, let holder {
            Text("当前售价 \(card.price) 分 · 玩家现有 \(holder.score) 分")
            if !mayApprove { Text("卡片已停售或积分不足。").foregroundStyle(.orange) }
        } else if item.kind == "task", let task = currentRoom.tasks.first(where: { $0.id == item.taskId }) {
            let reward = task.rewardCardId.map { "发放「\(currentRoom.cardName($0))」1 张" } ?? "奖励 \(task.points) 分"
            Text("按当前任务配置\(reward)").foregroundStyle(.secondary)
        }
    }

    private var reviewOpen: Bool {
        item.kind == "score" || [.active, .paused].contains(currentRoom.status) || (item.kind == "capture" && currentRoom.status == .settling)
    }

    private var mayApprove: Bool {
        guard reviewOpen else { return false }
        if item.kind == "redeem" {
            return holder?.active == true && quantity > 0 && card != nil && (card?.effect ?? "").isEmpty
        }
        if item.kind == "purchase", let card, let holder {
            return card.status != .blocked && holder.score >= card.price && card.effect != "bonus3"
        }
        return true
    }

    private var mayReject: Bool {
        reviewOpen && (item.kind != "score" || currentRoom.canConfigure)
    }

    private var nextPending: RoomReview? {
        filteredNextPending(currentRoom, item.id)
    }

    private func decide(_ decision: String, reviewed: RoomReview, next: RoomReview? = nil) {
        guard let currentItem, reviewed.id == currentItem.id,
              reviewed.revision == currentItem.revision, currentItem.status == .pending else {
            evidenceChanged = true
            return
        }
        var body: [String: Any] = ["decision": decision, "note": note.trimmed]
        if let revision = reviewed.revision { body["expectedRevision"] = revision }
        Task {
            if await session.action("/v2/reviews/\(reviewed.id)/decision", body, success: "审核已保存。") {
                if let next { nextReview(next) }
                else { dismiss() }
            } else {
                await session.refresh(showError: false)
            }
        }
    }
}
#endif
