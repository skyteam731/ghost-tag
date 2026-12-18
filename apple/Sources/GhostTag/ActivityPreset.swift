#if os(macOS)
import Foundation

extension OpeningPreset {
    struct KitCard: Codable, Equatable, Identifiable {
        let ref: String
        let title: String
        let description: String
        let price: Int
        let status: String
        var effect: String?
        var id: String { ref }
    }

    struct KitTask: Codable, Equatable, Identifiable {
        let ref: String
        let title: String
        let category: String
        let prompt: String
        let points: Int
        var tags: [String]?
        var rewardRef: String?
        var durationMinutes: Int?
        var estimatedMinutes: Int?
        var hint: String?
        var teamOnce: Bool?
        var id: String { ref }
    }

    struct KitEvent: Codable, Equatable, Identifiable {
        let kind: String
        let minute: Int
        var title: String?
        var publicNote: String?
        var showDetails: Bool?
        var taskIds: [String]?
        var id: String { "\(kind)-\(minute)" }
    }

    static let relay = OpeningPreset(
        version: 2, name: "街区接力", durationMinutes: 40, ghostCount: 1,
        locationMode: .timetable, taskIds: ["t01", "t12", "q1"],
        scheduleMinutes: [12, 28], audienceRule: "reciprocal", retainLastPoint: false,
        cards: [
            KitCard(ref: "c1", title: "线索券", description: "为有提示的任务解锁一条线索。", price: 2,
                    status: "available", effect: "taskHint"),
            KitCard(ref: "c2", title: "接力补给", description: "从卡包使用后获得 3 分。", price: 0,
                    status: "blocked", effect: "bonus3")
        ],
        tasks: [
            KitTask(ref: "q1", title: "街角调色盘", category: "城市观察",
                    prompt: "原地观察，写下附近三种颜色和各自对应的物件。", points: 0,
                    tags: ["热身"], rewardRef: "c1", estimatedMinutes: 2),
            KitTask(ref: "q2", title: "同队接力诗", category: "团队合作",
                    prompt: "和队友各写一句，下一句的开头接上前一句的末字。单人队可独立完成两句。", points: 0,
                    tags: ["接力"], rewardRef: "c2", durationMinutes: 10, estimatedMinutes: 4,
                    hint: "例如「树影迎风，风吹落叶」。", teamOnce: true)
        ],
        events: [
            KitEvent(kind: "tasks", minute: 8, title: "接力开始", publicNote: "留一张线索券。",
                     showDetails: false, taskIds: ["q2", "t17"]),
            KitEvent(kind: "location", minute: 12, title: "第一轮共享"),
            KitEvent(kind: "tasks", minute: 23, title: "新一轮观察", showDetails: true, taskIds: ["t03", "t32"]),
            KitEvent(kind: "location", minute: 28, title: "第二轮共享"),
            KitEvent(kind: "notice", minute: 35, title: "最后 5 分钟", publicNote: "检查草稿，及时提交。")
        ])

    static func validKeys(_ document: [String: Any]) -> Bool {
        var allowed: Set<String> = ["version", "name", "durationMinutes", "ghostCount", "locationMode",
                                    "taskIds", "scheduleMinutes", "audienceRule", "retainLastPoint"]
        if document["version"] as? Int == 2 {
            let nested: [String: Set<String>] = [
                "cards": ["ref", "title", "description", "price", "status", "effect"],
                "tasks": ["ref", "title", "category", "prompt", "points", "tags", "rewardRef",
                          "durationMinutes", "estimatedMinutes", "hint", "teamOnce"],
                "events": ["kind", "minute", "title", "publicNote", "showDetails", "taskIds"]
            ]
            for (key, fields) in nested {
                guard let items = document[key] as? [[String: Any]],
                      items.allSatisfy({ fields.isSuperset(of: $0.keys) }) else { return false }
                allowed.insert(key)
            }
        }
        return allowed.isSuperset(of: document.keys)
    }

    func validateActivity() throws {
        guard let cards, let tasks, let events, cards.count <= 100, tasks.count <= 202, events.count <= 1071,
              taskIds.count <= 202 else { throw PresetError("活动预设缺少列表，或内容数量超出上限。") }
        let schedule = scheduleMinutes ?? []
        guard (locationMode == .timetable) == !schedule.isEmpty, schedule == Set(schedule).sorted() else {
            throw PresetError("共享时刻须按顺序排列，不能重复。其他共享模式请清空时刻表。")
        }
        func text(_ s: String, _ bounds: ClosedRange<Int>, singleLine: Bool = false) -> Bool {
            let value = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return bounds.contains(value.unicodeScalars.count) && !value.unicodeScalars.contains { u in
                u.properties.generalCategory == .control && (singleLine || (u != "\n" && u != "\t"))
            }
        }
        func ref(_ value: String, _ prefix: String, _ limit: Int) -> Bool {
            guard let n = Int(value.dropFirst()), (1...limit).contains(n) else { return false }
            return value == "\(prefix)\(n)"
        }
        var rewards = Set<String>()
        for (index, card) in cards.enumerated() {
            let effect = card.effect ?? ""
            guard ref(card.ref, "c", 100), rewards.insert(card.ref).inserted, text(card.title, 1...80),
                  text(card.description, 0...600), (0...10000).contains(card.price),
                  CardAvailability(rawValue: card.status) != nil, ["", "taskHint", "bonus3", "skipShare", "stay3"].contains(effect),
                  effect != "bonus3" || card.status == "blocked" else {
                throw PresetError("第 \(index + 1) 张卡片的编号、内容或售卖规则有误。")
            }
        }
        var declared = Set<String>()
        for (index, task) in tasks.enumerated() {
            let tags = task.tags ?? []
            guard (Self.allowedIDs.contains(task.ref) || ref(task.ref, "q", 150)), declared.insert(task.ref).inserted,
                  text(task.title, 1...80), text(task.category, 1...24), text(task.prompt, 1...1200),
                  tags.count <= 8, tags.allSatisfy({ text($0, 1...20) }), text(task.hint ?? "", 0...400),
                  (0...10000).contains(task.points), (0...720).contains(task.durationMinutes ?? 0),
                  (0...180).contains(task.estimatedMinutes ?? 0) else {
                throw PresetError("第 \(index + 1) 项任务的编号、内容、分数或用时有误。")
            }
            if let reward = task.rewardRef, !rewards.contains(reward) || task.points != 0 {
                throw PresetError("「\(task.title)」需要一张有效的奖励卡，且积分必须为 0。")
            }
        }
        let allowed = declared.union(Self.allowedIDs)
        var assigned = Set(taskIds)
        guard assigned.count == taskIds.count, allowed.isSuperset(of: assigned) else {
            throw PresetError("开场任务有重复或未知编号。")
        }
        var slots = Set<String>()
        var notices = 0
        for event in events {
            let ids = event.taskIds ?? []
            guard let kind = GMEventKind(rawValue: event.kind), slots.insert(event.id).inserted,
                  text(event.title ?? "", (event.kind == "notice" ? 1 : 0)...60, singleLine: true),
                  text(event.publicNote ?? "", 0...400), ids.count <= 100,
                  kind == .tasks || ids.isEmpty, !ids.isEmpty || event.showDetails != true,
                  kind != .location || schedule.contains(event.minute) else {
                throw PresetError("请检查第 \(event.minute) 分钟的事件。每类事件在同一时刻只能出现一次。")
            }
            if kind == .notice || (kind == .tasks && ids.isEmpty) { notices += 1 }
            for id in ids where !allowed.contains(id) || !assigned.insert(id).inserted {
                throw PresetError("第 \(event.minute) 分钟的任务 \(id) 不存在或已在其他时刻安排。")
            }
        }
        guard notices <= 150 else { throw PresetError("提醒和未配题的预告合计不能超过 150 条。") }
    }

    var entries: [Entry] {
        let changed = Set((tasks ?? []).map(\.ref))
        let overrides = (tasks ?? []).map {
            Entry(id: $0.ref, title: $0.title, category: $0.category, points: $0.points,
                  prompt: $0.prompt, estimatedMinutes: $0.estimatedMinutes)
        }
        return overrides + Self.catalog.filter { !changed.contains($0.id) }
    }

    var timeline: [KitEvent] {
        var list = events ?? []
        let included = Set(list.filter { $0.kind == "location" }.map(\.minute))
        for minute in scheduleMinutes ?? [] where !included.contains(minute) {
            list.append(KitEvent(kind: "location", minute: minute))
        }
        return list.sorted { ($0.minute, $0.kind) < ($1.minute, $1.kind) }
    }

    var releaseMinutes: [String: Int] {
        var result: [String: Int] = [:]
        for e in events ?? [] {
            for id in e.taskIds ?? [] { result[id] = e.minute }
        }
        return result
    }

    var hasHints: Bool { tasks?.contains { !($0.hint ?? "").isEmpty } == true }

    func removingHints() -> Self {
        var copy = self
        copy.tasks = tasks?.map { task in
            var clean = task
            clean.hint = nil
            return clean
        }
        return copy
    }

    mutating func changeSharing(_ mode: LocationMode, schedule: [Int]) {
        locationMode = mode
        scheduleMinutes = mode == .timetable ? Set(schedule).sorted() : nil
        events?.removeAll { $0.kind == "location" && (mode != .timetable || !schedule.contains($0.minute)) }
    }
}
#endif
