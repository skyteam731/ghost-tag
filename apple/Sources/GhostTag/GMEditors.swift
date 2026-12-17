#if os(macOS)
import MapKit
import SwiftUI

enum GMEditor: Identifiable {
    case task(GameTask?)
    case copyTask(GameTask)
    case batchPlayers
    case card(MarketCard?)
    case player(Player)
    case location
    case attachment(String)

    var id: String {
        switch self {
        case let .task(task): "task-\(task?.id ?? "new")"
        case let .copyTask(task): "copy-task-\(task.id)"
        case .batchPlayers: "batch-players"
        case let .card(card): "card-\(card?.id ?? "new")"
        case let .player(player): "player-\(player.id)"
        case .location: "location"
        case let .attachment(kind): "attachment-\(kind)"
        }
    }
}

struct GMEditorShell<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    var session: GameSession? = nil
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            RoomScroll(width: 585) {
                ScreenHeading(title)
                if let session { SessionFeedback(session: session) }
                content
            }
            Divider()
            Button("关闭") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
                .padding(12)
                .disabled(session?.busy == true)
        }
        .frame(minWidth: 550, idealWidth: 610, minHeight: 435, idealHeight: 620)
        .interactiveDismissDisabled(session?.busy == true)
    }
}

struct GMTaskEditor: View {
    private enum Deadline: String, CaseIterable, Identifiable {
        case none = "不限时"
        case absolute = "指定时刻"
        case relative = "限时"
        var id: Self { self }
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    let task: GameTask?
    let copying: Bool
    @State private var openingVersion: String?
    @State private var title = ""
    @State private var prompt = ""
    @State private var category = "自定义"
    @State private var tags = ""
    @State private var estimatedMinutes = 0
    @State private var hint = ""
    @State private var points = 10
    @State private var teamOnce = false
    @State private var rewardCard = ""
    @State private var deadline = Deadline.none
    @State private var date = Date.now.addingTimeInterval(600)
    @State private var minutes = 15
    @State private var published = false
    @State private var hasZone = false
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var radius = 100
    @State private var penaltyMinutes = 5
    @State private var effect = ZoneEffect.deductPoints
    @State private var penaltyPoints = 10
    @State private var penaltyCard = ""

    init(session: GameSession, room: RoomSnapshot, task: GameTask?, copying: Bool = false) {
        self.session = session
        self.room = room
        self.task = task
        self.copying = copying
        _openingVersion = State(initialValue: room.planVersion)
        guard let task else { return }
        _title = State(initialValue: copying ? String(task.title.prefix(76)) + "（副本）" : task.title)
        _prompt = State(initialValue: task.prompt)
        _category = State(initialValue: task.category)
        _tags = State(initialValue: (task.tags ?? []).joined(separator: "，"))
        _estimatedMinutes = State(initialValue: task.estimatedMinutes ?? 0)
        _hint = State(initialValue: task.hint ?? "")
        _points = State(initialValue: task.points)
        _teamOnce = State(initialValue: task.teamOnce == true)
        _rewardCard = State(initialValue: task.rewardCardId ?? "")
        _published = State(initialValue: task.published && !copying)
        if let value = task.durationMinutes, value > 0 {
            _deadline = State(initialValue: .relative)
            _minutes = State(initialValue: value)
        } else if let ends = task.endsAt.flatMap(RoomSnapshot.date), !copying || ends > .now {
            _deadline = State(initialValue: .absolute)
            _date = State(initialValue: ends)
        }
        if let rule = task.penalty {
            _hasZone = State(initialValue: true)
            _latitude = State(initialValue: String(rule.latitude))
            _longitude = State(initialValue: String(rule.longitude))
            _radius = State(initialValue: rule.radiusMeters)
            _penaltyMinutes = State(initialValue: rule.durationMinutes)
            _effect = State(initialValue: rule.effect)
            _penaltyPoints = State(initialValue: rule.points ?? 10)
            _penaltyCard = State(initialValue: rule.cardId ?? "")
        }
    }

    private var tagList: [String] {
        tags.split(whereSeparator: { "，,、\n".contains($0) }).map { String($0).trimmed }.filter { !$0.isEmpty }
    }

    var body: some View {
        GMEditorShell(title: copying ? "复制任务" : task == nil ? "新建任务" : "编辑任务", session: session) {
            Panel {
                if task == nil {
                    Menu("从城市追逐预设填写", systemImage: "tram") {
                        ForEach(["站牌侦探", "路线挑战", "城市支线", "双队博弈"], id: \.self) { group in
                            Menu(group) {
                                ForEach(CityTaskPreset.all.filter { $0.category == group }, id: \.title) { choice in
                                    Button("\(choice.title) · \(choice.points) 分 · \(choice.minutes) 分钟") {
                                        title = choice.title; prompt = choice.prompt
                                        hint = choice.hint; category = choice.category
                                        estimatedMinutes = choice.minutes; points = choice.points
                                        rewardCard = ""; published = false
                                        teamOnce = choice.category == "双队博弈"
                                    }
                                }
                            }
                        }
                    }
                }
                editorText("任务名称", text: $title)
                editorText("分类", text: $category)
                editorText("标签（逗号分隔）", text: $tags)
                Text("任务说明").font(.subheadline.weight(.medium))
                TextField("任务说明", text: $prompt, axis: .vertical)
                    .lineLimit(3...7).textFieldStyle(.roundedBorder)
                integerField("预计耗时（分钟）", value: $estimatedMinutes)
                Text((0...180).contains(estimatedMinutes) ? "填 0 可省略预计耗时。" : "请输入 0 至 180 分钟。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Panel {
                SectionTitle("任务提示")
                TextField("填写提示（可选）", text: $hint, axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("任务提示")
                Text(hint.trimmed.unicodeScalars.count > 400 ? "提示最多 400 字。" : "玩家使用提示券后可查看。留空表示此任务没有提示。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Panel {
                SectionTitle("任务奖励")
                Toggle("每队限一份通过的答案", isOn: $teamOnce)
                if teamOnce { Text("队友送审后占用名额，撤回或驳回后释放。").font(.callout).foregroundStyle(.secondary) }
                cardPicker("奖励卡片", empty: "使用积分奖励", selection: $rewardCard, cards: room.cards ?? [])
                if rewardCard.isEmpty { integerField("奖励积分", value: $points) }
            }
            Panel {
                SectionTitle("截止时间")
                Picker("方式", selection: $deadline) {
                    ForEach(Deadline.allCases) { mode in Text(mode.rawValue).tag(mode) }
                }
                .pickerStyle(.segmented)
                if deadline == .absolute { DatePicker("截止时刻", selection: $date, displayedComponents: [.date, .hourAndMinute]) }
                if deadline == .relative {
                    integerField("可用分钟数（1–720）", value: $minutes)
                    Text(room.status == .waiting && room.supportsTaskWaves == true
                         ? "赛前发布的任务从开赛时计时，赛中发布的任务从发布时计时。"
                         : "从发布时计时，比赛暂停时冻结。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if deadline != .none { Toggle("逾期应用区域处罚", isOn: $hasZone) }
                if deadline != .none, hasZone { zoneFields }
            }
            Panel {
                if let validationMessage { Text(validationMessage).font(.callout).foregroundStyle(.secondary) }
                Toggle("向玩家发布", isOn: $published)
                if !copying, task?.published == false, let minute = task?.releaseMinute {
                    Label(published ? "立即发布将取消原定的第 \(minute) 分钟放题。" : "保留第 \(minute) 分钟的安排。若已公开题面，保存后玩家会看到改动。", systemImage: "calendar.badge.clock")
                        .font(.callout).foregroundStyle(.secondary)
                } else if !published && room.planVersion != nil {
                    Text("保存后可在「比赛计划」中定时放题。").foregroundStyle(.secondary)
                }
                Button("保存任务", systemImage: "checkmark") { Task { await save() } }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(validationMessage != nil || session.busy || session.room?.canConfigure == false)
            }
        }
    }

    private var zoneFields: some View {
        Group {
            HStack {
                editorText("区域中心纬度", text: $latitude)
                editorText("区域中心经度", text: $longitude)
            }
            GMPlacePicker(latitude: $latitude, longitude: $longitude, radius: radius)
            integerField("区域半径（米，20–20000）", value: $radius)
            integerField("限制时长（分钟，1–120）", value: $penaltyMinutes)
            Picker("越界后", selection: $effect) {
                ForEach(ZoneEffect.allCases) { item in Text(item.label).tag(item) }
            }
            if effect.usesPoints { integerField("积分数量", value: $penaltyPoints) }
            else { cardPicker("处罚卡片", empty: "请选择卡片", selection: $penaltyCard, cards: room.cards ?? []) }
        }
    }

    private var validationMessage: String? {
        if task != nil, !copying, openingVersion != session.room?.planVersion {
            return "任务或计划已有变化，请重新打开核对后再保存。"
        }
        if !copying, task?.published == false, task?.releaseMinute != nil, !published, deadline == .absolute {
            return "已排期的任务可选择限时或不限时。"
        }
        if title.trimmed.isEmpty { return "请填写任务名称" }
        if title.trimmed.unicodeScalars.count > 80 { return "任务名称最多 80 字" }
        if !(1...24).contains(category.trimmed.unicodeScalars.count) { return "分类需填写 1 至 24 字" }
        if tagList.count > 8 || tagList.contains(where: { $0.unicodeScalars.count > 20 }) {
            return "最多 8 个标签，每个最多 20 字"
        }
        if prompt.trimmed.isEmpty { return "请填写任务说明" }
        if prompt.trimmed.unicodeScalars.count > 1200 { return "任务说明最多 1200 字" }
        if !(0...180).contains(estimatedMinutes) { return "预计耗时应为 0 至 180 分钟" }
        if hint.trimmed.unicodeScalars.count > 400 { return "提示最多 400 字" }
        if rewardCard.isEmpty && !(0...10000).contains(points) { return "奖励应为 0 至 10000 分" }
        if deadline == .absolute, !(Date.now...Date.now.addingTimeInterval(604800)).contains(date) {
            return "截止时刻应在未来 7 天内"
        }
        if deadline == .relative, !(1...720).contains(minutes) { return "发布后计时应为 1 至 720 分钟" }
        if teamOnce, deadline != .none, hasZone { return "每队限次与个人区域处罚只能选择一种" }
        if deadline != .none, hasZone, zonePayload == nil { return "请检查区域范围、时长和处罚设置" }
        return nil
    }

    private var zonePayload: [String: Any]? {
        guard let coordinate = editorCoordinates(latitude, longitude),
              (20...20000).contains(radius), (1...120).contains(penaltyMinutes),
              effect.usesPoints ? (1...10000).contains(penaltyPoints) : !penaltyCard.isEmpty else { return nil }
        return ["latitude": coordinate.0, "longitude": coordinate.1, "radiusMeters": radius,
                "durationMinutes": penaltyMinutes, "effect": effect.rawValue,
                "points": effect.usesPoints ? penaltyPoints : 0, "cardId": effect.usesPoints ? "" : penaltyCard]
    }

    private func save() async {
        var body: [String: Any] = [
            "title": title.trimmed, "prompt": prompt.trimmed, "category": category.trimmed, "tags": tagList,
            "teamOnce": teamOnce, "points": rewardCard.isEmpty ? points : 0, "rewardCardId": rewardCard, "published": published
        ]
        if let task, !copying {
            body["id"] = task.id
            if let openingVersion { body["expectedPlanVersion"] = openingVersion }
        }
        if estimatedMinutes > 0 || (!copying && task?.estimatedMinutes != nil) {
            body["estimatedMinutes"] = estimatedMinutes
        }
        let hintText = hint.trimmed
        if !hintText.isEmpty || (!copying && task?.hint != nil) { body["hint"] = hintText }
        if deadline == .absolute { body["endsAt"] = ISO8601DateFormatter().string(from: date) }
        if deadline == .relative { body["durationMinutes"] = minutes }
        if deadline != .none, hasZone { body["penalty"] = zonePayload }
        if await session.action("/v2/tasks", body, success: "任务已保存。") { dismiss() }
    }
}

struct GMCardEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: GameSession
    let card: MarketCard?
    @State private var title: String
    @State private var description: String
    @State private var price: Int
    @State private var status: CardAvailability
    @State private var effect: String

    init(session: GameSession, card: MarketCard?) {
        self.session = session
        self.card = card
        _title = State(initialValue: card?.title ?? "")
        _description = State(initialValue: card?.description ?? "")
        _price = State(initialValue: card?.price ?? 0)
        _status = State(initialValue: card?.status ?? .blocked)
        _effect = State(initialValue: card?.effect ?? "")
    }

    var body: some View {
        GMEditorShell(title: card == nil ? "新建卡片" : "编辑卡片", session: session) {
            Panel {
                if card == nil {
                    Menu("从预设填写", systemImage: "text.badge.plus") {
                        Button("线索票 · 1 分（自动）") {
                            preset("线索票", "选择已领取且带提示的任务，使用后解锁本题提示。", price: 1, effect: "taskHint")
                        }
                        Button("免共享卡 · 4 分") {
                            preset("免共享卡", "免除下一次入选的整轮公开共享，不影响独立区域核验。", price: 4, effect: "skipShare")
                        }
                        Button("积分补给 · 仅奖励") {
                            preset("积分补给", "使用后获得 3 分，计入本队总分。", price: 0, effect: "bonus3")
                        }
                        Button("原地滞留 · 5 分") {
                            preset("原地滞留", "指定一名在场对手，3 分钟内暂停领取与送审任务。可移动到安全处并保存草稿。", price: 5, effect: "stay3")
                        }
                        Menu("城市追逐 · 主持人核验") {
                            ForEach(CityCardPreset.manual, id: \.title) { choice in
                                Button("\(choice.title) · \(choice.price) 分") {
                                    preset(choice.title, "主持人核验：" + choice.detail, price: choice.price)
                                }
                            }
                        }
                        Divider()
                        Button("补给券") { preset("补给券", "向主持人出示，领取本局约定的补给。", price: 10) }
                        Button("提示券") { preset("提示券", "使用一张，解锁一项已领取任务的提示。", price: 15, effect: "taskHint") }
                        Button("活动资格") { preset("活动资格", "向主持人出示，登记参加本局约定的附加活动。", price: 0) }
                    }
                }
                editorText("卡片名称", text: $title)
                TextField("卡片说明", text: $description, axis: .vertical).lineLimit(2...6).textFieldStyle(.roundedBorder)
                if effect != "bonus3" { integerField("价格（积分）", value: $price) }
                Picker("卡片效果", selection: $effect) {
                    Text("无自动效果").tag("")
                    Text("解锁任务提示").tag("taskHint")
                    Text("免下一轮共享").tag("skipShare")
                    Text("获得 3 分").tag("bonus3")
                    Text("对手滞留 3 分钟").tag("stay3")
                }
                if effect == "bonus3" {
                    Text("仅作奖励发放，无法购买。").foregroundStyle(.secondary)
                } else {
                    Picker("状态", selection: $status) {
                        ForEach(CardAvailability.allCases) { option in Text(option.label).tag(option) }
                    }.pickerStyle(.segmented)
                    CardStatusPill(status: status)
                }
                Button("保存卡片", systemImage: "checkmark") { Task { await save() } }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(session.busy || !(1...80).contains(title.trimmed.unicodeScalars.count)
                              || description.unicodeScalars.count > 600 || (effect != "bonus3" && !(0...10000).contains(price)))
            }
        }
    }

    private func preset(_ title: String, _ description: String, price: Int, effect: String = "") {
        self.title = title
        self.description = description
        self.price = price
        self.effect = effect
        status = .blocked
    }

    private func save() async {
        var body: [String: Any] = ["title": title.trimmed, "description": description.trimmed, "price": effect == "bonus3" ? 0 : price, "status": effect == "bonus3" ? "blocked" : status.rawValue]
        if let card { body["id"] = card.id }
        if !effect.isEmpty || card?.effect != nil { body["effect"] = effect }
        if await session.action("/v2/cards", body, success: "卡片已保存。") { dismiss() }
    }
}

struct GMPlayerEditor: View {
    private enum Edit: String, CaseIterable, Identifiable {
        case profile = "资料"
        case score = "积分"
        case task = "任务"
        case card = "卡片"
        var id: Self { self }
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    let player: Player
    @State private var edit = Edit.profile
    @State private var nickname = ""
    @State private var role = ""
    @State private var delta = 0
    @State private var taskFilter = ""
    @State private var showCatalog = false
    @State private var operation: GMPlayerInventoryOperation?
    @State private var reason = ""

    private var currentRoom: RoomSnapshot { session.room ?? room }
    private var currentPlayer: Player { currentRoom.players.first { $0.id == player.id } ?? player }
    private var settings: GMPlayerSettings? { currentRoom.playerSettings?.first { $0.playerId == player.id } }

    init(session: GameSession, room: RoomSnapshot, player: Player) {
        self.session = session
        self.room = room
        self.player = player
        _nickname = State(initialValue: player.nickname)
    }

    var body: some View {
        GMEditorShell(title: "管理 \(player.nickname)", session: session) {
            Panel {
                PlayerRow(player: player)
                Picker("调整项目", selection: $edit) {
                    ForEach(Edit.allCases) { item in Text(item.rawValue).tag(item) }
                }.pickerStyle(.segmented)
                if edit == .profile || edit == .score {
                    editor
                    TextField("操作原因（必填）", text: $reason, axis: .vertical)
                        .lineLimit(2...4).textFieldStyle(.roundedBorder)
                    Button("应用调整", systemImage: "checkmark") { Task { await save() } }
                        .buttonStyle(.borderedProminent).controlSize(.large)
                        .disabled(session.busy || !currentRoom.canConfigure || payload == nil
                                  || !(1...250).contains(reason.trimmed.unicodeScalars.count))
                }
            }
            if edit == .task { taskList }
            if edit == .card { cardList }
        }
        .sheet(item: $operation) { operation in
            GMPlayerInventoryAction(session: session, route: "/v2/players/\(player.id)", operation: operation)
        }
    }

    @ViewBuilder
    private var editor: some View {
        switch edit {
        case .profile:
            editorText("昵称", text: $nickname)
            if room.status != .waiting {
                Picker("阵营", selection: $role) {
                    Text("保持当前阵营").tag("")
                    Text("人类").tag("human")
                    Text("鬼").tag("ghost")
                }
            }
        case .score:
            integerField("加减积分（负数为扣除）", value: $delta)
        case .task, .card:
            EmptyView()
        }
    }

    private var taskList: some View {
        Group {
            TextField("搜索任务名称", text: $taskFilter).textFieldStyle(.roundedBorder)
            let tasks = currentRoom.tasks.filter { taskFilter.trimmed.isEmpty || $0.title.localizedStandardContains(taskFilter.trimmed) }
            if tasks.isEmpty { Text("没有匹配的任务。").foregroundStyle(.secondary) }
            ForEach(tasks) { task in
                let blocked = settings?.blockedTaskIds.contains(task.id) == true
                let claimed = settings?.claimedTaskIds.contains(task.id) == true
                Panel {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(task.title).font(.headline)
                            Text(task.expired == true ? "已截止" : task.published
                                 ? "\(claimed ? "已领取" : "未领取") · \(blocked ? "禁止领取" : "允许领取")"
                                 : "未发布")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(claimed ? "撤销领取" : "代为领取") {
                            openTask(task, label: claimed ? "撤销领取" : "代为领取", key: "claim", value: !claimed)
                        }.disabled(blocked && !claimed)
                        Button(blocked ? "允许领取" : "禁止领取") {
                            openTask(task, label: blocked ? "允许领取" : "禁止领取", key: "eligible", value: blocked)
                        }
                    }.disabled(!currentRoom.canConfigure || session.busy || !task.published || task.expired == true)
                }
            }
        }
    }

    private var cardList: some View {
        Group {
            Panel {
                Button(showCatalog ? "收起卡片目录" : "添加卡片", systemImage: showCatalog ? "chevron.up" : "plus") {
                    showCatalog.toggle()
                }.disabled(!currentRoom.canConfigure || session.busy)
                if showCatalog {
                    if currentRoom.cards?.isEmpty != false { Text("请先在卡片目录创建卡片。").foregroundStyle(.secondary) }
                    ForEach(currentRoom.cards ?? []) { card in
                        HStack {
                            Text(card.title)
                            Spacer()
                            Button("添加") { openCard(card.id, "添加", "add", quantity: 1) }
                                .disabled(!currentRoom.canConfigure || session.busy)
                        }
                    }
                }
            }
            if settings?.inventory.isEmpty != false {
                Text("这名玩家还没有卡片。").foregroundStyle(.secondary)
            }
            ForEach(settings?.inventory ?? [], id: \.cardId) { item in
                Panel {
                    Text(currentRoom.cardName(item.cardId)).font(.headline)
                    if item.quantity > 0 {
                        holdingRow(item.cardId, status: "available", count: item.quantity)
                    }
                    if let used = item.usedQuantity, used > 0 {
                        holdingRow(item.cardId, status: "used", count: used)
                    }
                }
            }
        }
    }

    private func holdingRow(_ id: String, status: String, count: Int) -> some View {
        let used = status == "used"
        return HStack {
            Text("\(used ? "已使用" : "可用") · \(count) 张")
            Spacer()
            Button("编辑数量") { openCard(id, "编辑数量", "edit", status: status, count: count, quantity: count) }
            if let effect = currentRoom.cards?.first(where: { $0.id == id })?.effect,
               ["skipShare", "bonus3", "stay3"].contains(effect) {
                if used { Text("已结算").foregroundStyle(.secondary) }
                else {
                    activateButton(id, effect: effect, count: count)
                        .disabled(currentRoom.status != .active || !currentPlayer.active)
                }
            } else {
                Button(used ? "恢复一张" : "使用一张") {
                    openCard(id, used ? "恢复一张" : "标记一张已使用", used ? "restore" : "use", status: status, count: count)
                }
            }
            Button("删除", role: .destructive) {
                openCard(id, used ? "删除全部已使用卡片" : "删除全部可用卡片", "delete", status: status, count: count)
            }
        }.disabled(!currentRoom.canConfigure || session.busy)
    }

    @ViewBuilder private func activateButton(_ id: String, effect: String, count: Int) -> some View {
        if effect == "stay3" {
            let opponents = currentRoom.players.filter { $0.active && $0.role != currentPlayer.role && [.human, .ghost].contains($0.role) }
            Menu("选择对手") {
                ForEach(opponents) { opponent in
                    Button(opponent.nickname) { play(id, effect, count, opponent) }
                }
            }.disabled(opponents.isEmpty)
        } else {
            Button(effect == "bonus3" ? "使用并加 3 分" : "免下一轮共享") { play(id, effect, count, nil) }
        }
    }

    private func play(_ id: String, _ effect: String, _ count: Int, _ target: Player?) {
        let label = target.map { "对 " + $0.nickname + " 使用滞留卡" } ?? (effect == "bonus3" ? "使用并加 3 分" : "免下一轮共享")
        operation = .init(label: label, itemName: currentRoom.cardName(id),
                          fields: ["cardId": id, "cardOperation": "activate", "playEffect": effect,
                                   "expectedCardQuantity": count, "targetId": target?.id ?? ""])
    }

    private func openTask(_ task: GameTask, label: String, key: String, value: Bool) {
        operation = .init(label: label, itemName: task.title, fields: ["taskId": task.id, key: value])
    }

    private func openCard(_ id: String, _ label: String, _ command: String,
                          status: String? = nil, count: Int? = nil, quantity: Int? = nil) {
        var fields: [String: Any] = ["cardId": id, "cardOperation": command]
        if let status { fields["cardStatus"] = status }
        if let count { fields["expectedCardQuantity"] = count }
        operation = .init(label: label, itemName: currentRoom.cardName(id), fields: fields,
                          quantity: quantity, destructive: command == "delete")
    }

    private var payload: [String: Any]? {
        switch edit {
        case .profile:
            let name = nickname.trimmed
            guard (1...24).contains(name.unicodeScalars.count), name != player.nickname || (!role.isEmpty && role != player.role.rawValue) else { return nil }
            var fields: [String: Any] = [:]
            if name != player.nickname { fields["nickname"] = name }
            if !role.isEmpty, role != player.role.rawValue { fields["role"] = role }
            return fields
        case .score:
            return delta != 0 && (-10000...10000).contains(delta) ? ["delta": delta] : nil
        case .task, .card:
            return nil
        }
    }

    private func save() async {
        guard var payload else { return }
        payload["reason"] = reason.trimmed
        if await session.action("/v2/players/\(player.id)", payload, success: "玩家调整已保存。") { dismiss() }
    }
}

private struct GMPlayerInventoryOperation: Identifiable {
    let id = UUID()
    let label: String
    let itemName: String
    let fields: [String: Any]
    var quantity: Int? = nil
    var destructive = false
}

private struct GMPlayerInventoryAction: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: GameSession
    let route: String
    let operation: GMPlayerInventoryOperation
    @State private var reason = ""
    @State private var quantity = 1

    private var validQuantity: Bool {
        guard let initial = operation.quantity else { return true }
        if let previous = operation.fields["expectedCardQuantity"] as? Int {
            return quantity > 0 && quantity != initial && (max(1, previous - 100)...(previous + 100)).contains(quantity)
        }
        return (1...100).contains(quantity)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle(operation.label)
            Text(operation.itemName)
            if operation.quantity != nil { integerField("张数", value: $quantity) }
            editorText("操作原因（必填）", text: $reason)
            SessionFeedback(session: session)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(operation.destructive ? "确认删除" : "应用", role: operation.destructive ? .destructive : nil) {
                    Task {
                        var fields = operation.fields
                        fields["reason"] = reason.trimmed
                        if operation.quantity != nil { fields["cardQuantity"] = quantity }
                        if await session.action(route, fields, success: "玩家调整已保存。") { dismiss() }
                    }
                }.buttonStyle(.borderedProminent)
                    .disabled(session.busy || session.room?.canConfigure != true || !validQuantity
                              || !(1...250).contains(reason.trimmed.unicodeScalars.count))
            }
        }.padding(20).frame(width: 420)
            .onAppear { quantity = operation.quantity ?? 1 }
            .interactiveDismissDisabled(session.busy)
    }
}

struct GMLocationSettings: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    @State private var enabled: Bool
    @State private var interval: Int
    @State private var roomSharing: Bool
    @State private var publicationMode: String
    @State private var scheduled: Bool
    @State private var startsAt: Date
    @State private var endsAt: Date
    @State private var allPlayers: Bool
    @State private var selectedPlayers: Set<String>
    @State private var scheduleMinutes: [Int]
    @State private var audience: String
    @State private var retainLastPoint: Bool
    @State private var openingVersion: String?

    private var current: RoomSnapshot { session.room ?? room }
    private var supportsSchedule: Bool { current.locationSharing?.scheduleMinutes != nil }
    private var canEdit: Bool { [.waiting, .paused].contains(current.status) }
    private var valid: Bool {
        guard canEdit, !session.busy, openingVersion == current.planVersion else { return false }
        if !roomSharing || !enabled { return true }
        switch publicationMode {
        case "automatic": return !scheduled || endsAt > startsAt
        case "timetable":
            return supportsSchedule && !scheduleMinutes.isEmpty &&
                scheduleMinutes.allSatisfy { $0 > 0 && $0 < current.durationMinutes }
        default: return true
        }
    }

    init(session: GameSession, room: RoomSnapshot) {
        self.session = session
        self.room = room
        _scheduleMinutes = State(initialValue: Set(room.locationSharing?.scheduleMinutes ?? []).sorted())
        _openingVersion = State(initialValue: room.planVersion)
        _audience = State(initialValue: room.locationSharing?.audienceRule ?? "all")
        _retainLastPoint = State(initialValue: room.locationSharing?.retainLastPoint == true)
        _enabled = State(initialValue: room.locationSharing?.enabled == true)
        _interval = State(initialValue: min(60, max(1, room.locationSharing?.intervalMinutes ?? 1)))
        _roomSharing = State(initialValue: room.locationSharing?.sharingDisabled != true)
        _publicationMode = State(initialValue: room.locationSharing?.publicationMode ?? "manual")
        _scheduled = State(initialValue: room.locationSharing?.publicationMode == "automatic" && room.locationSharing?.startsAt != nil)
        _startsAt = State(initialValue: room.locationSharing?.startsAt.flatMap(RoomSnapshot.date) ?? .now.addingTimeInterval(600))
        _endsAt = State(initialValue: room.locationSharing?.endsAt.flatMap(RoomSnapshot.date) ?? .now.addingTimeInterval(1800))
        _allPlayers = State(initialValue: room.locationSharing?.participantIds == nil)
        _selectedPlayers = State(initialValue: Set(room.locationSharing?.participantIds ?? room.players.filter(\.active).map(\.id)))
    }

    var body: some View {
        VStack(alignment: .trailing) {
            Form {
                Section("房间位置共享") {
                    Toggle("允许房间位置回传", isOn: $roomSharing)
                    if !roomSharing { Text("保存后会清除房间共享坐标和共享授权，独立区域核验不受影响。").font(.callout) }
                    Toggle("启用公开共享", isOn: $enabled).disabled(!roomSharing)
                    if roomSharing && !enabled {
                        Text("仅开启自动回传的玩家向主持人发送位置。").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if supportsSchedule {
                    Section("本局规则") {
                        GMLocationRules(audience: $audience, retainLastPoint: $retainLastPoint, locked: current.status != .waiting)
                    }
                }
                Section("公开计划") {
                    if room.locationSharing?.liveTracking != true {
                        Stepper("自动回传间隔 \(interval) 分钟", value: $interval, in: 1...60)
                    }
                    Picker("共享方式", selection: $publicationMode) {
                        Text("手动").tag("manual")
                        Text("自动展示").tag("automatic")
                        Text("分轮公开").tag("rounds")
                        if supportsSchedule { Text("时刻表").tag("timetable") }
                    }.pickerStyle(.segmented)
                    .onChange(of: publicationMode) { mode in
                        if mode == "rounds", ![5,10,20,30].contains(interval) { interval = room.durationMinutes <= 30 ? 5 : 20 }
                    }
                    if publicationMode == "timetable" {
                        GMLocationSchedule(minutes: $scheduleMinutes, duration: current.durationMinutes,
                            elapsedSeconds: current.status == .waiting ? 0 : max(0, current.durationMinutes * 60 - current.remainingSeconds))
                    }
                    if publicationMode == "rounds" {
                        Picker("公开间隔", selection: $interval) {
                            ForEach([5,10,20,30], id: \.self) { n in Text("\(n) 分钟").tag(n) }
                        }.pickerStyle(.segmented)
                        Text("开赛、恢复或更改间隔后，等一个间隔再公开 1 分钟。暂停时关闭本轮。")
                        if interval * 60 >= room.remainingSeconds {
                            Text("按剩余比赛时间，将没有下一轮公开。").foregroundStyle(.orange)
                        }
                    }
                    if publicationMode == "automatic", room.locationSharing?.liveTracking == true {
                        Toggle("指定开始和结束时间", isOn: $scheduled)
                        if scheduled {
                            DatePicker("开始时间", selection: $startsAt)
                            DatePicker("结束时间", selection: $endsAt)
                        }
                    }
                    Text("加入本轮后约每 5 秒更新位置。其他时段，开启自动共享的玩家约每 30 秒只向主持人回传。")
                        .font(.callout).foregroundStyle(.secondary)
                }.disabled(!roomSharing || !enabled)
                Section("共享名单") {
                    Toggle("允许房间内所有玩家加入", isOn: $allPlayers)
                    if !allPlayers {
                        ForEach(current.players.filter(\.active)) { player in
                            Toggle("\(player.nickname) · \(player.role.label)", isOn: Binding(
                                get: { selectedPlayers.contains(player.id) },
                                set: { enabled in
                                    if enabled { selectedPlayers.insert(player.id) }
                                    else { selectedPlayers.remove(player.id) }
                                }
                            ))
                        }
                    }
                    Text("名单只决定谁可以加入。玩家仍需主动加入或已开启自动共享，主持人自行决定是否共享。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                SessionFeedback(session: session)
            }.formStyle(.grouped).disabled(!canEdit || session.busy)
            HStack {
                if !canEdit { Text("请在开赛前或暂停时调整设置。").foregroundStyle(.secondary) }
                else if openingVersion != current.planVersion {
                    Text("比赛计划已更新，请重新打开设置核对。").foregroundStyle(.orange)
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    Task {
                        guard valid else { return }
                        var payload: [String: Any] = ["enabled": roomSharing && enabled, "sharingDisabled": !roomSharing, "intervalMinutes": interval,
                            "publicationMode": roomSharing && enabled ? publicationMode : "manual",
                            "publicActive": publicationMode == "manual" && current.locationSharing?.publicationMode == "manual" && current.locationSharing?.publicActive == true]
                        if supportsSchedule {
                            payload["scheduleMinutes"] = roomSharing && enabled && publicationMode == "timetable" ? scheduleMinutes : []
                            payload["audienceRule"] = current.status == .waiting ? audience : current.locationSharing?.audienceRule ?? "all"
                            payload["retainLastPoint"] = current.status == .waiting ? retainLastPoint : current.locationSharing?.retainLastPoint == true
                        }
                        if current.liveLocationEligible != nil {
                            if allPlayers { payload["allPlayers"] = true }
                            else {
                                let activeIDs = Set(current.players.filter(\.active).map(\.id))
                                payload["participantIds"] = selectedPlayers.intersection(activeIDs).sorted()
                            }
                        }
                        if roomSharing, enabled, publicationMode == "automatic", scheduled, room.locationSharing?.liveTracking == true {
                            let formatter = ISO8601DateFormatter()
                            payload["startsAt"] = formatter.string(from: startsAt)
                            payload["endsAt"] = formatter.string(from: endsAt)
                        }
                        if let openingVersion { payload["expectedPlanVersion"] = openingVersion }
                        if await session.action("/v2/location/settings", payload,
                                                success: "位置共享设置已保存。") {
                            dismiss()
                        }
                    }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!valid)
            }.padding()
        }.frame(width: 565, height: 620).interactiveDismissDisabled(session.busy)
    }
}

struct GMBatchPlayerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: GameSession
    let room: RoomSnapshot
    @State private var selected: Set<String> = []
    @State private var action = "card"
    @State private var cardID = ""
    @State private var taskID = ""
    @State private var allow = true
    @State private var quantity = 1
    @State private var reason = ""
    @State private var confirming = false

    private var currentRoom: RoomSnapshot { session.room ?? room }
    private var targets: [Player] { currentRoom.players.filter { $0.active && selected.contains($0.id) } }
    private var operationName: String {
        if action == "card" { return "每人发放 \(quantity) 张「\(currentRoom.cardName(cardID))」" }
        return "\(allow ? "允许" : "禁止")领取「\(currentRoom.taskTitle(taskID))」"
    }

    var body: some View {
        GMEditorShell(title: "批量管理玩家", session: session) {
            Panel {
                Picker("操作", selection: $action) {
                    Text("发放卡片").tag("card")
                    Text("任务领取资格").tag("task")
                }.pickerStyle(.segmented)
                if action == "card" {
                    cardPicker("卡片", empty: "请选择卡片", selection: $cardID, cards: currentRoom.cards ?? [])
                    integerField("每人发放张数", value: $quantity)
                } else {
                    Picker("任务", selection: $taskID) {
                        Text("请选择任务").tag("")
                        ForEach(currentRoom.tasks.filter { $0.published && $0.expired != true }) { Text($0.title).tag($0.id) }
                    }
                    Toggle("允许领取", isOn: $allow)
                }
                editorText("操作原因", text: $reason)
                Button("预览调整 · \(targets.count) 人") { confirming = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(targets.isEmpty || !currentRoom.canConfigure || session.busy ||
                              !(1...250).contains(reason.trimmed.unicodeScalars.count) ||
                              (action == "card" ? cardID.isEmpty || !(1...100).contains(quantity) : taskID.isEmpty))
            }
            Panel {
                HStack {
                    SectionTitle("选择玩家")
                    Spacer()
                    Button("全选") { selected = Set(currentRoom.players.filter(\.active).map(\.id)) }
                    Button("清空") { selected.removeAll() }
                }
                ForEach(currentRoom.players.filter(\.active)) { player in
                    Toggle("\(player.nickname) · \(player.role.label)", isOn: Binding(
                        get: { selected.contains(player.id) },
                        set: { if $0 { selected.insert(player.id) } else { selected.remove(player.id) } }
                    ))
                }
            }
        }
        .alert("确认批量调整", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("应用到 \(targets.count) 人") { Task { await apply() } }
        } message: {
            Text("\(operationName)\n\(targets.map(\.nickname).joined(separator: "、"))")
        }
    }

    private func apply() async {
        var change: [String: Any] = ["reason": reason.trimmed]
        if action == "card" {
            change["cardId"] = cardID
            change["cardQuantity"] = quantity
            change["cardOperation"] = "add"
        } else {
            change["taskId"] = taskID
            change["eligible"] = allow
        }
        if await session.action("/v2/players/batch", ["playerIds": targets.map(\.id), "change": change], success: "批量调整已保存。") {
            dismiss()
        }
    }
}

struct GMInlineAttachmentEditor: View {
    @Environment(\.dismiss) private var dismiss
    let kind: String
    let cards: [MarketCard]
    let add: (AnnouncementAttachment) -> Void
    @State private var name = ""
    @State private var latitude = ""
    @State private var longitude = ""
    @State private var points = 0
    @State private var card = ""

    var body: some View {
        GMEditorShell(title: kind == "location" ? "添加位置" : "添加游戏红包") {
            Panel {
                if kind == "location" {
                    editorText("位置名称", text: $name)
                    editorText("纬度", text: $latitude)
                    editorText("经度", text: $longitude)
                    GMPlacePicker(latitude: $latitude, longitude: $longitude)
                } else {
                    integerField("红包积分（0–1000）", value: $points)
                    cardPicker("红包卡片", empty: "不发卡片", selection: $card, cards: cards)
                }
                Button("加入公告", systemImage: "plus") {
                    if let attachment { add(attachment); dismiss() }
                }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(attachment == nil)
            }
        }
    }

    private var attachment: AnnouncementAttachment? {
        if kind == "location" {
            guard (1...120).contains(name.trimmed.unicodeScalars.count), let coordinate = editorCoordinates(latitude, longitude) else { return nil }
            return AnnouncementAttachment(kind: kind, name: name.trimmed, latitude: coordinate.0, longitude: coordinate.1)
        }
        guard (0...1000).contains(points), points > 0 || !card.isEmpty else { return nil }
        return AnnouncementAttachment(kind: kind, points: points, cardId: card)
    }
}

private func editorText(_ title: String, text: Binding<String>) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title).font(.subheadline.weight(.medium))
        TextField(title, text: text).textFieldStyle(.roundedBorder)
    }
}

private func integerField(_ title: String, value: Binding<Int>) -> some View {
    HStack {
        Text(title)
        Spacer()
        TextField(title, value: value, format: .number.grouping(.never))
            .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 96)
    }
}

private func cardPicker(_ title: String, empty: String, selection: Binding<String>, cards: [MarketCard]) -> some View {
    Picker(title, selection: selection) {
        Text(empty).tag("")
        ForEach(cards) { card in Text(card.title).tag(card.id) }
    }
}

private func editorCoordinates(_ latitude: String, _ longitude: String) -> (Double, Double)? {
    guard let lat = Double(latitude.trimmed), let lon = Double(longitude.trimmed),
          (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
    return (lat, lon)
}

private struct GMPlacePicker: View {
    @Binding var latitude: String
    @Binding var longitude: String
    var radius: Int? = nil
    @State private var picking = false
    @State private var region = MKCoordinateRegion(
        center: CLLocationCoordinate2D(latitude: 35, longitude: 105),
        span: MKCoordinateSpan(latitudeDelta: 28, longitudeDelta: 38)
    )
    @StateObject private var sampler = RoomLocationSampler()
    @State private var error: String?

    var body: some View {
        Button("在地图上选位置", systemImage: "map") {
            if let coordinate = editorCoordinates(latitude, longitude) {
                centerMap(latitude: coordinate.0, longitude: coordinate.1)
            }
            picking = true
        }
        .sheet(isPresented: $picking) {
            VStack(alignment: .leading, spacing: 12) {
                Text("移动地图，让准星对准目标").font(.headline)
                Map(coordinateRegion: $region)
                    .overlay {
                        GeometryReader { geometry in
                            if let radius {
                                let meters = max(1, region.span.latitudeDelta * 111_000)
                                let diameter = Double(radius) * 2 * geometry.size.height / meters
                                Circle().fill(.blue.opacity(0.12))
                                    .overlay { Circle().strokeBorder(.blue, lineWidth: 2) }
                                    .frame(width: diameter, height: diameter)
                                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                            }
                        }.clipped().allowsHitTesting(false)
                    }
                    .overlay { Image(systemName: "scope").font(.title).allowsHitTesting(false) }
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                if let error { Text(error).font(.callout).foregroundStyle(.secondary) }
                HStack {
                    Button("移到当前位置", systemImage: "location") {
                        Task {
                            do {
                                let location = try await sampler.sample().coordinate
                                centerMap(latitude: location.latitude, longitude: location.longitude)
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                    Spacer()
                    Button("取消") { picking = false }.keyboardShortcut(.cancelAction)
                    Button("使用此位置") { saveCenter() }.buttonStyle(.borderedProminent)
                }
            }.padding(16).frame(width: 510, height: 425)
        }
    }

    private func centerMap(latitude: Double, longitude: Double) {
        let display = chinaDisplayCoordinate(latitude: latitude, longitude: longitude)
        region = MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: display.latitude, longitude: display.longitude),
                                    span: MKCoordinateSpan(latitudeDelta: 0.01, longitudeDelta: 0.01))
    }

    private func saveCenter() {
        let center = region.center
        var lat = center.latitude
        var lon = center.longitude
        for _ in 0..<3 {
            let displayed = chinaDisplayCoordinate(latitude: lat, longitude: lon)
            lat += center.latitude - displayed.latitude
            lon += center.longitude - displayed.longitude
        }
        latitude = String(lat)
        longitude = String(lon)
        picking = false
    }
}
#endif
