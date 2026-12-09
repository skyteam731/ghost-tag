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

struct GMRoomView: View {
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    @State private var page: GMPage? = .overview
    @State private var requestEnd = false
    @State private var taskFilter = ""
    @State private var publication = "全部"
    @State private var publishSelection: Set<String> = []
    @State private var confirmBatch = false
    @State private var announcement = ""
    @State private var selectedReview: RoomReview?
    @State private var reviewFilter = ""
    @State private var reviewKind = "全部"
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
            RoomScroll(width: 850) {
                ScreenHeading((page ?? .overview).rawValue)
                SessionFeedback(session: session)
                switch page ?? .overview {
                case .overview: overview
                case .tasks: tasks
                case .cards: cards
                case .location: location
                case .reviews: reviews
                case .announcements: announcements
                }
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
            ReviewSheet(session: session, room: room, review: review) { selectedReview = $0 }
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
                GMInlineAttachmentEditor(kind: kind, cards: room.cards ?? []) { noticeAttachments.append($0) }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: importTypes) { result in
            switch result {
            case let .success(url): Task { await upload(url) }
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
    }

    private var pendingCount: Int {
        room.reviewItems.filter { $0.status == .pending }.count
    }

    private var overview: some View {
        Group {
            RoomSummary(room: room, receivedAt: session.receivedAt)
            if let result = room.result {
                ResultPanel(result: result)
                settlement
            } else {
                matchActions
            }
            if !room.status.controls.isEmpty {
                Panel {
                    SectionTitle("游戏控制")
                    HStack(spacing: 10) {
                        ForEach(room.status.controls) { action in
                            Button(action.label, systemImage: action.icon, role: action == .end ? .destructive : nil) {
                                if action == .end { requestEnd = true }
                                else { Task { await control(action) } }
                            }
                            .controlSize(.large)
                            .disabled(session.busy || (action == .start && activePlayers <= room.ghostCount))
                        }
                        Spacer()
                        Button("复制房间码") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(room.code, forType: .string)
                            session.feedback = "已复制房间码。"
                        }
                        .controlSize(.large)
                        if let invite = inviteURL {
                            ShareLink(item: invite, message: Text("加入鬼抓人房间 \(room.code)")) {
                                Label("分享邀请", systemImage: "square.and.arrow.up")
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
                if let connected = room.connectedPlayerIds {
                    Text("实时连接 \(room.players.filter { $0.active && connected.contains($0.id) }.count) 人")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if room.players.isEmpty { Text("请把房间码发给玩家。").foregroundStyle(.secondary) }
                ForEach(room.players) { player in
                    HStack {
                        PlayerRow(player: player)
                        if player.active, let connected = room.connectedPlayerIds {
                            StatusPill(text: connected.contains(player.id) ? "实时连接" : "未建立实时连接")
                        }
                        Button("管理玩家") { selectedEditor = .player(player) }
                            .disabled(!room.canConfigure)
                    }
                    if player.id != room.players.last?.id { Divider() }
                }
            }
        }
    }

    private var activePlayers: Int { room.players.filter(\.active).count }

    private var inviteURL: URL? {
        guard let host = session.saved?.host, URL(string: host)?.host == "ghost.insetext.com" else { return nil }
        return URL(string: "ghosttag://join?room=\(room.code)")
    }

    private var matchActions: some View {
        let captures = room.reviewItems.filter { $0.status == .pending && $0.kind == "capture" }
        let others = room.reviewItems.filter { $0.status == .pending && $0.kind != "capture" }
        let soon = room.tasks.filter { $0.published && $0.expired != true &&
            ($0.endsAt.flatMap(RoomSnapshot.date)?.timeIntervalSinceNow ?? .infinity) <= 300 }
        return Panel {
            SectionTitle("本局待处理")
            if let capture = captures.first {
                Button("处理抓捕报告 · \(captures.count) 条", systemImage: "flag") { selectedReview = capture }
                    .buttonStyle(.borderedProminent)
            }
            Button("其他待审 · \(others.count) 条") { reviewKind = "待审"; page = .reviews }
            Button("5 分钟内截止 · \(soon.count) 项") { page = .tasks }
            if room.locationSharing?.publicActive == true {
                Button("全场位置共享中") { page = .location }
            }
        }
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
                        TaskCardText(task: task, reward: task.rewardCardId.map(room.cardName))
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
        let sorted = room.reviewItems.filter { item in
            (reviewKind == "全部" || (reviewKind == "待审" ? item.status == .pending : item.kindLabel == reviewKind)) &&
            (reviewFilter.trimmed.isEmpty || item.title.localizedStandardContains(reviewFilter.trimmed) ||
             room.playerName(item.playerId).localizedStandardContains(reviewFilter.trimmed))
        }.sorted { reviewRank($0) < reviewRank($1) }
        return Group {
            Panel {
                TextField("搜索玩家或审核标题", text: $reviewFilter).textFieldStyle(.roundedBorder)
                Picker("审核筛选", selection: $reviewKind) {
                    ForEach(["全部", "待审"] + Set(room.reviewItems.map(\.kindLabel)).sorted(), id: \.self) {
                        Text($0).tag($0)
                    }
                }
            }
            if sorted.isEmpty { Panel { Text("暂无审核记录。").foregroundStyle(.secondary) } }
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
                                await session.action("/v2/location/consent", ["scope": "liveJoin", "enabled": enabled])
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
                if announcement.trimmed.unicodeScalars.count > 500 {
                    Text("公告最多 500 个字符。").font(.callout)
                }
                if !noticeAttachments.isEmpty {
                    ForEach(Array(noticeAttachments.enumerated()), id: \.offset) { index, attachment in
                        HStack {
                            Text(attachment.name ?? "游戏红包")
                            Spacer()
                            Button("移除") { noticeAttachments.remove(at: index) }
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
                .disabled(uploading || noticeAttachments.count >= 8)
                if uploading { ProgressView("正在上传附件…") }
                if let uploadError { Text(uploadError).font(.callout).foregroundStyle(.secondary) }
                Button("发送给房间玩家", systemImage: "paperplane") {
                    let message = announcement.trimmed
                    let attachments = noticeAttachments.map(\.payload)
                    Task {
                        if await session.action("/v2/announcements", ["message": message, "attachments": attachments], success: "公告已发布。") {
                            announcement = ""
                            noticeAttachments = []
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(uploading || session.busy || announcement.trimmed.isEmpty || announcement.trimmed.unicodeScalars.count > 500)
            }
            AnnouncementList(announcements: room.announcements, session: session)
        }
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

    private func upload(_ url: URL) async {
        uploading = true
        uploadError = nil
        defer { uploading = false }
        do { noticeAttachments.append(try await session.upload(url, kind: mediaKind)) }
        catch { uploadError = error.localizedDescription }
    }

    private func control(_ action: RoomControl) async {
        await session.action("/control", ["action": action.rawValue])
    }
}

private struct ReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    let review: RoomReview
    let nextReview: (RoomReview?) -> Void
    @State private var note = ""
    @State private var confirm = false

    private var currentRoom: RoomSnapshot { session.room ?? room }
    private var item: RoomReview { currentRoom.reviewItems.first { $0.id == review.id } ?? review }

    var body: some View {
        GMEditorShell(title: item.title, session: session) {
            Panel {
                Text("\(item.kindLabel) · \(currentRoom.playerName(item.playerId))").font(.headline)
                StatusPill(text: item.status.label)
                if let target = item.targetId { Text("目标 · \(currentRoom.playerName(target))") }
                if let score = item.delta { Text("积分变动 \(score.formatted(.number.sign(strategy: .always())))") }
                if let previous = item.note, !previous.isEmpty { Text(previous) }
                ReviewEvidence(item: item, session: session)
            }
            if item.status == .pending {
                Panel {
                    TextField("审核说明", text: $note, axis: .vertical).lineLimit(2...4).textFieldStyle(.roundedBorder)
                    HStack {
                        Button(item.kind == "capture" ? "确认抓捕" : "通过", systemImage: "checkmark") {
                            if item.kind == "capture" { confirm = true }
                            else { decide("approve") }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!mayApprove)
                        if item.kind != "capture", let next = nextPending {
                            Button("通过并查看下一条") { decide("approve", next: next) }.disabled(!mayApprove)
                        }
                        Button(item.kind == "score" ? "驳回并撤销积分" : "驳回", role: .destructive) { decide("reject") }
                            .disabled(!mayReject)
                    }
                    .controlSize(.large)
                    .disabled(session.busy || note.trimmed.unicodeScalars.count > 250)
                }
            }
        }
        .alert("确认这次抓捕？", isPresented: $confirm) {
            Button("确认抓捕", role: .destructive) { decide("confirm") }
            Button("取消", role: .cancel) {}
        } message: {
            Text("\(currentRoom.playerName(item.playerId)) 报告抓到 \(item.targetId.map(currentRoom.playerName) ?? "未知玩家")。确认后将结束本局并判定鬼获胜。")
        }
    }

    private var mayApprove: Bool {
        item.kind == "score" || [.active, .paused].contains(currentRoom.status) || (item.kind == "capture" && currentRoom.status == .settling)
    }

    private var mayReject: Bool {
        mayApprove && (item.kind != "score" || currentRoom.canConfigure)
    }

    private var nextPending: RoomReview? {
        currentRoom.reviewItems.first { $0.id != item.id && $0.kind != "capture" && $0.status == .pending }
    }

    private func decide(_ decision: String, next: RoomReview? = nil) {
        Task {
            if await session.action("/v2/reviews/\(item.id)/decision", ["decision": decision, "note": note.trimmed], success: "审核已保存。") {
                if let next { nextReview(next) }
                else { dismiss() }
            }
        }
    }
}
#endif
