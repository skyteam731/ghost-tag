#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

private enum GMPage: String, CaseIterable, Identifiable {
    case overview = "总览"
    case tasks = "任务"
    case cards = "卡片目录"
    case location = "位置共享"
    case reviews = "审核"
    case announcements = "公告"

    var id: Self { self }

    var icon: String {
        switch self {
        case .overview: "rectangle.grid.2x2"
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
    @State private var locating = false
    @State private var locationError: String?
    @StateObject private var sampler = RoomLocationSampler()
    @Environment(\.scenePhase) private var scenePhase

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
            }
            .toolbar {
                Menu("设置", systemImage: "gearshape") {
                    Button("位置共享设置") { selectedEditor = .location }
                    Button("前往位置共享") { page = .location }
                    Button("通知设置") { showAlerts = true }
                }
                Button("刷新房间", systemImage: "arrow.clockwise") {
                    Task { await session.refresh() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }
        .task(id: room.liveLocationJoined == true && scenePhase == .active ? room.code : "") {
            if room.liveLocationJoined == true && scenePhase == .active { await shareLiveLocation() }
        }
        .sheet(item: $selectedReview) { review in
            ReviewSheet(session: session, room: room, review: review, filteredNextPending: nextPendingReview) {
                selectedReview = $0
            }
            .id(review.id)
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
        }
    }

    private var preparationLocationLabel: String {
        guard let sharing = room.locationSharing, sharing.sharingDisabled != true else { return "位置共享已关闭" }
        if !sharing.enabled { return sharing.liveTracking == true ? "位置共享 · 仅主持人可见" : "位置共享已关闭" }
        return switch sharing.publicationMode {
        case "rounds": "分轮公开 · 每 \(sharing.intervalMinutes) 分钟"
        case "manual": "全场共享 · 手动开启"
        case "automatic": sharing.startsAt == nil ? "全场共享 · 比赛期间开放" : "全场共享 · 按时段开放"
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
        let soon = room.tasks.filter { $0.published && $0.expired != true &&
            ($0.endsAt.flatMap(RoomSnapshot.date)?.timeIntervalSinceNow ?? .infinity) <= 300 }
        return Panel {
            SectionTitle("本局待处理")
            if !captures.isEmpty {
                Button("抓捕待审 · \(captures.count) 条", systemImage: "flag") { showPendingReviews(.kind("capture")) }
                    .buttonStyle(.borderedProminent)
            }
            Button("其他待审 · \(others.count) 条") { showPendingReviews(.nonCapture) }
            Button("5 分钟内截止 · \(soon.count) 项") { page = .tasks }
            if room.locationSharing?.publicActive == true {
                Button("全场位置共享中") { page = .location }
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
                        Text("已发布").tag("已发布")
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 245)
                }
                Button("新建任务", systemImage: "plus") { selectedEditor = .task(nil) }
                    .buttonStyle(.borderedProminent).controlSize(.large).disabled(!room.canConfigure)
                Text("已发布 \(room.tasks.filter(\.published).count) / \(room.tasks.count)")
                    .font(.subheadline).foregroundStyle(.secondary)
                if room.connectedPlayerIds != nil && !batchTasks.isEmpty {
                    Button("预览发布 · \(batchTasks.count) 项") { confirmBatch = true }
                        .disabled(session.busy || !room.canConfigure)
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
                            StatusPill(text: task.expired == true ? "已截止" : task.published ? "已发布" : "未发布")
                            Button("编辑任务") { selectedEditor = .task(task) }
                            Button("复制任务") { selectedEditor = .copyTask(task) }
                            if !task.published {
                                if room.connectedPlayerIds != nil {
                                    Toggle("选择发布", isOn: Binding(
                                        get: { publishSelection.contains(task.id) },
                                        set: { if $0 { publishSelection.insert(task.id) } else { publishSelection.remove(task.id) } }
                                    ))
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

    private var filteredTasks: [GameTask] {
        room.tasks.filter { task in
            let keyword = taskFilter.trimmed
            let matches = keyword.isEmpty || task.title.localizedStandardContains(keyword)
                || task.categoryLabel.localizedStandardContains(keyword)
                || task.tags?.contains { $0.localizedStandardContains(keyword) } == true
            return matches && (publication == "全部" || task.published == (publication == "已发布"))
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
        var labels = ["capture": "抓捕", "task": "任务", "purchase": "购卡", "score": "积分", "change": "玩家调整"]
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
            Panel {
                let sharing = room.locationSharing
                StatusPill(text: sharing?.publicActive == true ? "全场共享进行中" : "全场共享未开启", symbol: "location")
                if sharing?.enabled == true, sharing?.publicationMode != nil {
                    if let sharing, sharing.publicationMode == "rounds" {
                        Text("每 \(sharing.intervalMinutes) 分钟公开 1 分钟")
                    }
                    if let ids = sharing?.participantIds { Text("指定名单 · \(ids.count) 名玩家") }
                    else { Text("房间内所有玩家均可加入") }
                    if let start = sharing?.startsAt.flatMap(RoomSnapshot.date), start > .now {
                        Text("将于 \(start.formatted()) 开启")
                    }
                    if let end = sharing?.endsAt.flatMap(RoomSnapshot.date), sharing?.publicActive == true {
                        Text("将于 \(end.formatted()) 结束")
                    }
                    if let sharing, sharing.publicationMode == "manual", [.active, .paused].contains(room.status) {
                        Button(sharing.publicActive == true ? "结束全场展示" : "开始全场展示") {
                            Task {
                                await session.action("/v2/location/settings", ["enabled": true,
                                    "intervalMinutes": sharing.intervalMinutes, "publicationMode": "manual",
                                    "publicActive": sharing.publicActive != true], success: "全场展示已更新。")
                            }
                        }.disabled(session.busy)
                    }
                }
                Button("设置位置共享", systemImage: "gearshape") { selectedEditor = .location }
                    .controlSize(.large).disabled(!room.canConfigure)
                if sharing?.liveTracking == true, sharing?.publicActive == true {
                    Toggle("加入位置共享", isOn: Binding(
                        get: { room.liveLocationJoined == true },
                        set: { enabled in
                            Task {
                                var request: [String: Any] = ["scope": "liveJoin", "enabled": enabled]
                                if let id = room.liveWindowId { request["windowId"] = id }
                                await session.action("/v2/location/consent", request)
                            }
                        }
                    )).disabled(session.busy)
                    Text("加入后，每 5 秒向房间内两队玩家共享主持人的位置。").font(.callout)
                } else if sharing?.liveTracking != true, sharing?.enabled == true, [.active, .paused].contains(room.status) {
                    Button("共享一次当前位置", systemImage: "location.circle") {
                        Task { await shareLocation() }
                    }.controlSize(.large).disabled(locating || session.busy)
                }
                if locating { ProgressView("正在获取位置…") }
                if let locationError { Text(locationError).font(.callout).foregroundStyle(.secondary) }
            }
            RoomLocationContent(room: room)
        }
    }

    private func shareLocation() async {
        locating = true
        locationError = nil
        defer { locating = false }
        do { try await session.sendLocation(sampler.sample(), mode: "once") }
        catch { locationError = error.localizedDescription }
    }

    private func shareLiveLocation() async {
        let clock = ContinuousClock()
        while !Task.isCancelled {
            let next = clock.now + .seconds(5)
            do {
                let position = try await sampler.sample()
                guard !Task.isCancelled else { return }
                locationError = nil
                await session.sendLocation(position, mode: "live")
            } catch {
                if !Task.isCancelled { locationError = error.localizedDescription }
            }
            do { try await clock.sleep(until: next) }
            catch { return }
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
                            Button(item.kind == "capture" ? "确认抓捕" : "通过", systemImage: "checkmark") {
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

    private var mayApprove: Bool {
        item.kind == "score" || [.active, .paused].contains(currentRoom.status) || (item.kind == "capture" && currentRoom.status == .settling)
    }

    private var mayReject: Bool {
        mayApprove && (item.kind != "score" || currentRoom.canConfigure)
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
