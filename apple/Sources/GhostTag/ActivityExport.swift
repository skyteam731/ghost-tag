#if os(macOS)
import Foundation

/// The sheet works from a frozen copy so a refresh cannot change what the GM accepts.
struct ActivityPreview: Identifiable {
    enum Purpose { case apply, save }
    let id = UUID()
    let kit: OpeningPreset
    let purpose: Purpose
    var warnings: [String] = []

    static func export(_ room: RoomSnapshot, catalog: [OpeningPreset.Entry] = OpeningPreset.catalog) throws -> Self {
        guard room.status == .waiting, room.viewer.role == .gm else {
            throw PresetError("请在比赛开始前从主持台导出预设。")
        }
        var warnings: [String] = []
        let sharing = room.locationSharing
        let restricted = sharing?.participantIds != nil || sharing?.startsAt != nil || sharing?.endsAt != nil
        let mode: OpeningPreset.LocationMode
        if sharing?.sharingDisabled == true { mode = .off }
        else if restricted || sharing?.publicationMode == "rounds" {
            mode = .manual
            warnings.append("指定名单、日历时段或分轮设置仅适用于原房间。新房改为主持人手动发起共享。")
        } else if sharing?.enabled == true, sharing?.publicationMode == "timetable" { mode = .timetable }
        else if sharing?.enabled == true, sharing?.publicationMode == "automatic" { mode = .automatic }
        else { mode = .manual }
        let schedule = mode == .timetable ? sharing?.scheduleMinutes : nil
        let cards = room.cards ?? []
        var rewardRefs: [String: String] = [:]
        let pool = cards.enumerated().map { index, card in
            let ref = "c\(index + 1)"
            rewardRefs[card.id] = ref
            return OpeningPreset.KitCard(ref: ref, title: card.title, description: card.description,
                                         price: card.price, status: card.status.rawValue, effect: card.effect)
        }

        let blocked = Set((room.playerSettings ?? []).flatMap(\.blockedTaskIds))
        var excluded = [String]()
        var opening = [String]()
        var tasks = [OpeningPreset.KitTask]()
        var waves = [Int: [String]]()
        var customCount = 0
        for task in room.tasks {
            guard task.expired != true, task.penalty == nil, task.endsAt == nil, !blocked.contains(task.id) else {
                excluded.append(task.title)
                continue
            }
            let builtin = OpeningPreset.allowedIDs.contains(task.id)
            if !builtin { customCount += 1 }
            let ref = builtin ? task.id : "q\(customCount)"
            if task.published { opening.append(ref) }
            else if let minute = task.releaseMinute, minute > 0 { waves[minute, default: []].append(ref) }
            let base = catalog.first { $0.id == task.id }
            let reward = task.rewardCardId.flatMap { rewardRefs[$0] }
            if task.rewardCardId?.isEmpty == false && reward == nil {
                throw PresetError("「\(task.title)」缺少对应的奖励卡。请核对后重新导出。")
            }
            if builtin, let base, base.title == task.title, base.prompt == task.prompt,
               base.category == task.category, base.points == task.points,
               base.estimatedMinutes ?? 0 == task.estimatedMinutes ?? 0,
               task.tags?.isEmpty != false, task.hint?.isEmpty != false, task.teamOnce != true,
               (task.durationMinutes ?? 0) == 0, reward == nil { continue }
            tasks.append(.init(ref: ref, title: task.title, category: task.category,
                               prompt: task.prompt, points: task.points, tags: task.tags, rewardRef: reward,
                               durationMinutes: task.durationMinutes, estimatedMinutes: task.estimatedMinutes ?? 0,
                               hint: task.hint, teamOnce: task.teamOnce))
        }
        if !excluded.isEmpty {
            warnings.append("已排除 \(excluded.count) 项带区域处罚、日历截止、个人限制或已结束的任务。\(excluded.joined(separator: "、"))")
        }

        var events: [OpeningPreset.KitEvent] = []
        var privateNotes = 0
        for e in room.planEvents ?? [] {
            if e.kind == "location" && schedule?.contains(e.minute) != true { continue }
            let ids = e.kind == "tasks" ? waves.removeValue(forKey: e.minute) : nil
            if e.kind == "tasks", (e.taskCount ?? 0) > 0, ids == nil { continue }
            if e.showNote != true && e.note?.isEmpty == false { privateNotes += 1 }
            events.append(.init(kind: e.kind, minute: e.minute, title: e.title,
                                publicNote: e.showNote == true ? e.note : nil,
                                showDetails: e.showDetails == true && ids != nil ? true : nil, taskIds: ids))
        }
        for minute in waves.keys.sorted() {
            events.append(.init(kind: "tasks", minute: minute, taskIds: waves[minute]))
        }
        if privateNotes > 0 { warnings.append("已略去 \(privateNotes) 条仅主持人可见的备注。") }

        let kit = OpeningPreset(version: 2, name: room.name, durationMinutes: room.durationMinutes,
                                ghostCount: room.ghostCount, locationMode: mode, taskIds: opening,
                                scheduleMinutes: schedule, audienceRule: sharing?.audienceRule,
                                retainLastPoint: sharing?.retainLastPoint, cards: pool, tasks: tasks, events: events)
        return Self(kit: try kit.validated(), purpose: .save, warnings: warnings)
    }
}
#endif
