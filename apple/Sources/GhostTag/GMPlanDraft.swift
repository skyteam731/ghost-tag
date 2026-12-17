#if os(macOS)
import Foundation

enum GMEventKind: String, CaseIterable, Identifiable {
    case tasks, location, notice
    var id: Self { self }
    var label: String {
        switch self {
        case .tasks: "放题"
        case .location: "位置共享"
        case .notice: "定时提醒"
        }
    }
    var icon: String {
        switch self {
        case .tasks: "checklist"
        case .location: "location"
        case .notice: "bell"
        }
    }
}

extension RoomSnapshot {
    func firstPlanMinute(at now: Date, receivedAt: Date) -> Int {
        let used = durationMinutes * 60 - remaining(at: now, receivedAt: receivedAt)
        return max(1, used / 60 + 1)
    }

    func estimatedStart(minute: Int) -> Date? {
        guard status == .active, let end = deadline.flatMap(Self.date), (1..<durationMinutes).contains(minute) else { return nil }
        return end.addingTimeInterval(TimeInterval((minute - durationMinutes) * 60))
    }

    func plannedTasks(_ minute: Int) -> [GameTask] {
        tasks.filter { !$0.published && $0.expired != true && $0.releaseMinute == minute }
    }
}

struct GMPlanDraft: Identifiable {
    let id = UUID()
    let event: PlanEvent?
    let version: String
    var kind: GMEventKind
    var minute: String
    var title: String
    var note: String
    var showNote: Bool
    var showDetails: Bool
    var taskIDs: Set<String>

    init(room: RoomSnapshot, event: PlanEvent? = nil, kind: GMEventKind = .tasks, selected: Set<String> = []) {
        self.event = event
        self.kind = event.flatMap { GMEventKind(rawValue: $0.kind) } ?? kind
        version = room.planVersion ?? ""
        let first = max(1, (room.durationMinutes * 60 - room.remainingSeconds) / 60 + 1)
        let suggested = min(room.durationMinutes - 1, first + 4)
        minute = String(event?.minute ?? max(1, suggested))
        title = event?.title ?? ""
        note = event?.note ?? ""
        showNote = event?.showNote == true
        showDetails = event?.showDetails == true
        if let event, event.kind == "tasks" {
            taskIDs = Set(room.plannedTasks(event.minute).map(\.id))
        } else { taskIDs = selected }
    }

    func canAttach(_ task: GameTask) -> Bool {
        !task.published && task.expired != true && task.endsAt == nil &&
            (task.releaseMinute == nil || task.releaseMinute == event?.minute)
    }

    func problem(in room: RoomSnapshot, first: Int) -> String? {
        guard room.canConfigure, !version.isEmpty else { return "这场比赛已停止接受计划调整。" }
        if version != room.planVersion { return "比赛计划或设置有变化，请先核对最新安排。" }
        if let event, event.minute < first { return "原事件已到点，请关闭后查看最新安排。" }
        if first >= room.durationMinutes { return "本局已没有可安排的整分钟。" }
        guard let value = Int(minute), value >= first, value < room.durationMinutes else {
            return "请输入第 \(first) 至 \(room.durationMinutes - 1) 分钟。"
        }
        if value != event?.minute && room.planEvents?.contains(where: { $0.kind == kind.rawValue && $0.minute == value }) == true {
            return "这一分钟已有\(kind.label)，请直接编辑已有事件。"
        }
        if title.trimmed.unicodeScalars.count > 60 || title.trimmed.contains(where: { $0.isNewline || $0 == "\t" }) {
            return "标题限 60 字，不能换行。"
        }
        if note.trimmed.unicodeScalars.count > 400 { return "备注限 400 字。" }
        switch kind {
        case .tasks:
            if taskIDs.count > 100 { return "每次最多安排 100 项任务。" }
            if room.tasks.filter({ taskIDs.contains($0.id) && canAttach($0) }).count != taskIDs.count {
                return "选中的任务已发布、已有排期或设了日历截止。请重新选题。"
            }
        case .location:
            if room.locationSharing?.sharingDisabled == true { return "请先在位置共享设置中开启本局共享。" }
            if let mode = room.locationSharing?.publicationMode, !["", "manual", "timetable"].contains(mode) {
                return "请先在位置共享设置中切换至手动或时刻表模式。"
            }
        case .notice:
            if title.trimmed.isEmpty { return "请填写要定时发送的公开标题。" }
        }
        return nil
    }

    func payload(remove: Bool = false) -> [String: Any] {
        var body: [String: Any] = ["kind": kind.rawValue, "minute": Int(minute) ?? 0, "expectedPlanVersion": version]
        if let event { body["previousMinute"] = event.minute }
        if remove, let event {
            body["minute"] = event.minute
            body["remove"] = true
            return body
        }
        body["title"] = title.trimmed
        body["note"] = note.trimmed
        body["showNote"] = showNote && !note.trimmed.isEmpty
        if kind == .tasks {
            body["taskIds"] = taskIDs.sorted()
            body["showDetails"] = showDetails && !taskIDs.isEmpty
        }
        return body
    }
}
#endif
