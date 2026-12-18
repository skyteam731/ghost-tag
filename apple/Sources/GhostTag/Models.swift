import Foundation

enum GameRole: String, Decodable {
    case gm, human, ghost, unassigned

    var label: String {
        switch self {
        case .gm: "主持人"
        case .human: "人类"
        case .ghost: "鬼"
        case .unassigned: "待分配"
        }
    }
}

enum RoomStatus: String, Decodable {
    case waiting, active, paused, settling, ended

    var label: String {
        switch self {
        case .waiting: "等待开始"
        case .active: "进行中"
        case .paused: "已暂停"
        case .settling: "结算中"
        case .ended: "已结束"
        }
    }

    var acceptsDrafts: Bool { self != .settling && self != .ended }

    var controls: [RoomControl] {
        switch self {
        case .waiting: [.start]
        case .active: [.pause, .end]
        case .paused: [.resume, .end]
        case .settling, .ended: []
        }
    }
}

enum RoomControl: String, Identifiable {
    case start, pause, resume, end

    var id: Self { self }
    var label: String {
        switch self {
        case .start: "开始游戏"
        case .pause: "暂停"
        case .resume: "继续"
        case .end: "结束并结算"
        }
    }
    var icon: String {
        switch self {
        case .start, .resume: "play.fill"
        case .pause: "pause.fill"
        case .end: "stop.fill"
        }
    }
}

enum ReviewStatus: String, Decodable {
    case draft, pending, approved, rejected, confirmed, closed

    var label: String {
        switch self {
        case .draft: "草稿"
        case .pending: "待审核"
        case .approved: "已通过"
        case .rejected: "已拒绝"
        case .confirmed: "已确认"
        case .closed: "已关闭"
        }
    }
}

struct TaskWave: Decodable, Equatable {
    let minute: Int
    let count: Int
    let inSeconds: Int
}

struct PlanEvent: Codable, Identifiable, Equatable {
    let kind: String
    let minute: Int
    let inSeconds: Int
    let startsAt: String?
    let title: String?
    let note: String?
    let taskCount: Int?
    let details: [PlanTaskPreview]?
    var showNote: Bool? = nil
    var showDetails: Bool? = nil

    var id: String { "\(minute)-\(kind)" }
}

struct PlanTaskPreview: Codable, Equatable {
    let title: String
    let category: String
    let prompt: String
    let points: Int
    let estimatedMinutes: Int?
    let durationMinutes: Int?
    let rewardCardTitle: String?
    let teamOnce: Bool?

    var categoryLabel: String { GameTask.categoryLabel(for: category) }
}

struct RoomSnapshot: Decodable {
    let code: String
    let name: String
    let status: RoomStatus
    let revision: Int
    let serverNow: String
    let deadline: String?
    let remainingSeconds: Int
    let durationMinutes: Int
    let ghostCount: Int
    let viewer: Viewer
    let players: [Player]
    let scores: Scores
    let tasks: [GameTask]
    let announcements: [Announcement]
    let submissions: [Submission]
    let captures: [Capture]
    let result: GameResult?
    let cards: [MarketCard]?
    let inventory: [CardHolding]?
    let reviews: [RoomReview]?
    let todos: [RoomTodo]?
    let positions: [SharedPosition]?
    let penalties: [ZonePenalty]?
    let skipSharePending: Bool?
    let skipShareActive: Bool?
    let stayUntil: String?
    let stayRemainingSeconds: Int?
    let pausedAt: String?
    let nextWave: TaskWave?
    let planEvents: [PlanEvent]?
    let planVersion: String?
    let manualCardReview: Bool?
    let canEndAutomaticWindow: Bool?
    let supportsTaskWaves: Bool?
    let supportsReviewBatch: Bool?
    let locationSharing: LocationSettings?
    let publicLocationConsent: Bool?
    let liveWindowId: String?
    let liveAutoConsent: Bool?
    let liveLocationJoined: Bool?
    let liveLocationEligible: Bool?
    let canViewLive: Bool?
    let historyConsent: Bool?
    let locationHistoryCount: Int?
    let historyExpiresAt: String?
    let connectedPlayerIds: [String]?
    let readyPlayerIds: [String]?
    let locationConsent: Bool?
    let penaltyLocationConsent: Bool?
    let playerSettings: [GMPlayerSettings]?

    var canConfigure: Bool { [.waiting, .active, .paused].contains(status) }
    var reviewItems: [RoomReview] {
        if let reviews { return reviews }
        return submissions.map {
            RoomReview(id: $0.id, kind: "task", status: $0.status, playerId: $0.playerId,
                       title: taskTitle($0.taskId), note: $0.note, taskId: $0.taskId, answer: $0.answer, hasPhoto: $0.hasPhoto)
        } + captures.map {
            RoomReview(id: $0.id, kind: "capture", status: $0.status, playerId: $0.ghostId,
                       title: "抓捕报告", note: $0.note, targetId: $0.targetId)
        }
    }

    func myTaskReviews(for taskID: String) -> [RoomReview] {
        // 使用提示卡也会产生带任务 ID 的操作记录。
        reviewItems.filter { $0.taskId == taskID && $0.kind == "task" && $0.playerId == viewer.id }
    }

    func cardName(_ id: String) -> String { cards?.first { $0.id == id }?.title ?? "卡片" }

    func playerName(_ id: String) -> String {
        players.first { $0.id == id }?.nickname ?? "玩家"
    }

    func taskTitle(_ id: String) -> String {
        tasks.first { $0.id == id }?.title ?? "任务"
    }

    func remaining(at date: Date, receivedAt: Date) -> Int {
        guard status == .active else { return max(0, remainingSeconds) }
        if let deadline, let serverDate = Self.date(serverNow), let endDate = Self.date(deadline) {
            let elapsed = date.timeIntervalSince(receivedAt)
            return max(0, Int(ceil(endDate.timeIntervalSince(serverDate) - elapsed)))
        }
        return max(0, remainingSeconds - max(0, Int(date.timeIntervalSince(receivedAt))))
    }

    static func date(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

struct Viewer: Decodable {
    let id: String
    let nickname: String
    let role: GameRole
    let active: Bool
    let score: Int?
}

struct Player: Decodable, Identifiable {
    let id: String
    let nickname: String
    let role: GameRole
    let active: Bool
    let score: Int
}

struct Scores: Decodable {
    let human: Int
    let ghost: Int
}

struct GameTask: Decodable, Identifiable, Hashable {
    let releaseMinute: Int?
    let teamOnce: Bool?
    let teamTaken: Bool?
    let id: String
    let title: String
    let category: String
    let prompt: String
    let points: Int
    let published: Bool
    let claimed: Bool
    let tags: [String]?
    let endsAt: String?
    let durationMinutes: Int?
    let rewardCardId: String?
    let eligible: Bool?
    let expired: Bool?
    let penalty: ZoneRule?
    let estimatedMinutes: Int?
    let hintAvailable: Bool?
    let hint: String?

    var categoryLabel: String { Self.categoryLabel(for: category) }

    static func categoryLabel(for category: String) -> String {
        ["quiz": "问答", "photo": "拍照", "action": "挑战"][category] ?? category
    }
}

struct Announcement: Decodable, Identifiable {
    let id: String
    let message: String
    let createdAt: String
    let attachments: [AnnouncementAttachment]?
    let packetClaimed: Bool?
}

enum CardAvailability: String, Decodable, CaseIterable, Identifiable {
    case waitlist, available, blocked
    var id: Self { self }
    var label: String {
        switch self {
        case .waitlist: "候补"
        case .available: "有票"
        case .blocked: "候补×"
        }
    }
}

struct MarketCard: Decodable, Identifiable {
    let id: String
    let title: String
    let description: String
    let price: Int
    let status: CardAvailability
    let effect: String?
}

struct CardHolding: Decodable {
    let cardId: String
    let quantity: Int
    let usedQuantity: Int?
}

struct GMPlayerSettings: Decodable {
    let playerId: String
    let inventory: [CardHolding]
    let claimedTaskIds: [String]
    let blockedTaskIds: [String]
}

struct RoomReview: Decodable, Identifiable {
    let id: String
    let kind: String
    let status: ReviewStatus
    let playerId: String
    let title: String
    var note: String? = nil
    var taskId: String? = nil
    var targetId: String? = nil
    var cardId: String? = nil
    var answer: String? = nil
    var hasPhoto: Bool? = nil
    var delta: Int? = nil
    var revision: Int? = nil

    var kindLabel: String {
        ["task": "任务", "capture": "抓捕", "purchase": "购卡", "redeem": "用卡申请", "score": "积分", "change": "玩家调整"][kind] ?? kind
    }

    var isEditable: Bool {
        ["task", "capture", "purchase", "redeem"].contains(kind) && [.draft, .pending, .rejected].contains(status)
    }
}

struct RoomTodo: Decodable, Identifiable {
    let id: String
    let kind: String
    let title: String
    let detail: String
    let targetId: String?
    let priority: Int
}

struct LocationHistoryReply: Decodable {
    let locationHistory: [LocationHistoryRound]
    let historyExpiresAt: String?
}

struct LocationHistoryRound: Decodable, Identifiable {
    let id: String
    let startedAt: String
    let endedAt: String
    let positions: [SharedPosition]
}

struct LocationSettings: Decodable {
    let scheduleMinutes: [Int]?
    let nextInSeconds: Int?
    let audienceRule: String?
    let retainLastPoint: Bool?
    let sharingDisabled: Bool?
    let enabled: Bool
    let intervalMinutes: Int
    let publicationMode: String?
    let publicActive: Bool?
    let liveTracking: Bool?
    let startsAt: String?
    let endsAt: String?
    let participantIds: [String]?
}

struct SharedPosition: Decodable, Identifiable {
    let playerId: String
    let nickname: String
    let latitude: Double
    let longitude: Double
    let accuracy: Double
    let updatedAt: String
    var mode: String? = nil
    var id: String { playerId }
}

enum ZoneEffect: String, Decodable, CaseIterable, Identifiable {
    case deductPoints, deductCard, grantOpponentPoints, grantOpponentCard
    var id: Self { self }
    var usesPoints: Bool { self == .deductPoints || self == .grantOpponentPoints }
    var label: String {
        switch self {
        case .deductPoints: "扣除积分"
        case .deductCard: "扣除卡片"
        case .grantOpponentPoints: "为对方阵营加分"
        case .grantOpponentCard: "为对方阵营发卡"
        }
    }
}

struct ZoneRule: Decodable, Hashable {
    let latitude: Double
    let longitude: Double
    let radiusMeters: Int
    let durationMinutes: Int
    let effect: ZoneEffect
    let points: Int?
    let cardId: String?
}

struct ZonePenalty: Decodable, Identifiable {
    let id: String
    let taskId: String
    let playerId: String
    let status: String
    let endsAt: String
    let latitude: Double
    let longitude: Double
    let radiusMeters: Int
    let effect: ZoneEffect

    var statusLabel: String {
        ["active": "进行中", "applied": "已执行", "cancelled": "已取消", "cleared": "已通过", "expired": "已结束",
         "violated": "已越界", "complete": "已完成", "unverified": "无法核实"][status] ?? status
    }
}

struct AnnouncementAttachment: Decodable {
    let kind: String
    var id: String? = nil
    var name: String? = nil
    var latitude: Double? = nil
    var longitude: Double? = nil
    var points: Int? = nil
    var cardId: String? = nil
    var size: Int64? = nil

    var payload: [String: Any] {
        var body: [String: Any] = ["kind": kind]
        if let id { body["id"] = id }
        if let name { body["name"] = name }
        if let latitude { body["latitude"] = latitude }
        if let longitude { body["longitude"] = longitude }
        if let points { body["points"] = points }
        if let cardId { body["cardId"] = cardId }
        return body
    }
}

struct Submission: Decodable, Identifiable {
    let id: String
    let taskId: String
    let playerId: String
    let status: ReviewStatus
    let answer: String?
    let hasPhoto: Bool
    let note: String?
}

struct Capture: Decodable, Identifiable {
    let id: String
    let ghostId: String
    let targetId: String
    let status: ReviewStatus
    let note: String?
}

struct GameResult: Decodable {
    let reason: String
    let winner: String
    let captureId: String?

    var headline: String {
        switch winner {
        case "human": "人类获胜"
        case "ghost": "鬼获胜"
        case "tie": "双方平局"
        default: "游戏结束"
        }
    }

    var detail: String { reason == "capture" ? "主持人已确认抓捕。" : "结果按双方最终积分结算。" }
}

struct JoinResponse: Decodable {
    let token: String
    let playerId: String
}

struct CodeResponse: Decodable { let code: String }
struct APIEnvelope: Decodable {
    let ok: Bool
    let accepted: Bool?
}
struct RoomEvent: Decodable { let revision: Int }
struct APIErrorBody: Decodable {
    struct Payload: Decodable {
        let code: String
        let message: String
    }
    let error: Payload
}
