import Foundation
import Testing
@testable import PlayerLogicProbe

// Build this suite in a SwiftPM test target, with the app sources in the
// PlayerLogicProbe library target and the app's @main removed in the test copy.
struct PlayerFlowTests {
    private let receivedAt = Date(timeIntervalSince1970: 1_000)

    @Test func recommendationPrefersEditableWorkThenClaimedTasks() throws {
        let tasks = [
            task("short", minutes: 1), task("claimed", minutes: 2, claimed: true),
            task("returned", claimed: true), task("local", minutes: 1)
        ]
        let withRejected = try snapshot(tasks: tasks, reviews: [review("r", kind: "task", status: "rejected", target: "returned")])
        let rejected = pick(withRejected)
        #expect(rejected?.task.id == "returned")
        #expect(rejected?.reason == "根据审核意见继续修改")
        let withoutRejected = try snapshot(tasks: tasks)
        #expect(pick(withoutRejected)?.task.id == "claimed")
        #expect(pick(withoutRejected, drafts: ["local"])?.state == .localDraft)

        let withDraft = try snapshot(tasks: tasks, reviews: [review("r", kind: "task", status: "draft", target: "short")])
        #expect(pick(withDraft)?.state == .draft)
    }

    @Test func recommendationChecksBothDeadlinesAndAllowsUnknownEstimates() throws {
        let tasks = [
            task("past", endsAt: "2026-12-17T10:59:59Z"),
            task("task-too-long", minutes: 2, endsAt: "2026-12-17T11:01:30Z"),
            task("game-too-long", minutes: 6),
            task("unknown")
        ]
        let room = try snapshot(tasks: tasks)
        #expect(pick(room, drafts: ["past", "task-too-long", "game-too-long"])?.task.id == "unknown")
        #expect(pick(room, after: 300) == nil)
        let exact = try snapshot(tasks: [task("exact", minutes: 1, endsAt: "2026-12-17T11:01:00Z")])
        #expect(pick(exact)?.task.id == "exact")
        #expect(pick(exact, after: 0.01) == nil)
    }

    @Test func recommendationBreaksTiesByEstimatePresenceDeadlineDurationAndID() throws {
        let tasks = [
            task("unknown-near", endsAt: "2026-12-17T11:00:10Z"),
            task("known-far", minutes: 1, endsAt: "2026-12-17T11:04:00Z"),
            task("near-slow", minutes: 2, endsAt: "2026-12-17T11:03:00Z"),
            task("near-z", minutes: 1, endsAt: "2026-12-17T11:03:00Z"),
            task("near-a", minutes: 1, endsAt: "2026-12-17T11:03:00Z")
        ]
        #expect(pick(try snapshot(tasks: tasks))?.task.id == "near-a")
    }

    @Test func recommendationExcludesUnavailableAndAlreadyReviewedTasks() throws {
        let tasks = [
            task("unpublished", minutes: 1, fields: ["published": false]),
            task("ineligible", minutes: 1, fields: ["eligible": false]),
            task("expired", minutes: 1, fields: ["expired": true]),
            task("team-taken", minutes: 1, fields: ["teamTaken": true]),
            task("pending", minutes: 1), task("approved", minutes: 1), task("valid")
        ]
        let records = [
            review("p", kind: "task", status: "pending", target: "pending"),
            review("a", kind: "task", status: "approved", target: "approved"),
            review("other", kind: "task", status: "approved", target: "valid", player: "other"),
            review("hint", kind: "change", status: "approved", target: "valid")
        ]
        #expect(pick(try snapshot(tasks: tasks, reviews: records), drafts: Set(tasks.dropLast().compactMap { $0["id"] as? String }))?.task.id == "valid")
        #expect(pick(try snapshot(status: "paused", tasks: tasks)) == nil)
        #expect(pick(try snapshot(tasks: tasks, fields: ["viewer": viewer(active: false)])) == nil)
    }

    @Test func pausedSnapshotFreezesGameStayWaveAndTimedTask() throws {
        let room = try snapshot(status: "paused", tasks: [
            task("elapsed", endsAt: "2026-12-17T10:59:20Z", fields: ["durationMinutes": 1]),
            task("calendar", endsAt: "2026-12-17T10:59:20Z")
        ], fields: [
            "pausedAt": "2026-12-17T10:59:00Z", "stayUntil": "2026-12-17T10:59:30Z",
            "nextWave": ["minute": 5, "count": 2, "inSeconds": 21]
        ])
        let later = receivedAt.addingTimeInterval(900)
        #expect(room.remaining(at: later, receivedAt: receivedAt) == 300)
        #expect(room.playerStaySeconds(elapsed: 900) == 30)
        let slot = try #require(room.playerPlanSlots.first)
        #expect(room.playerPlanSeconds(for: slot, at: later, receivedAt: receivedAt) == 21)
        #expect(room.pausedTaskDeadlineSeconds(room.tasks[0]) == 20)
        #expect(room.pausedTaskDeadlineSeconds(room.tasks[1]) == nil)
        #expect(slot.events.first?.taskCount == 2)
        #expect(slot.minute == 5)
    }

    @Test func activeSnapshotAdvancesStayAndWaveAndAcceptsMissingWave() throws {
        let room = try snapshot(fields: [
            "stayUntil": "2026-12-17T11:05:00Z", "stayRemainingSeconds": 24,
            "nextWave": ["minute": 5, "count": 2, "inSeconds": 12]
        ])
        #expect(room.playerStaySeconds(elapsed: 6.5) == 18)
        #expect(room.playerStaySeconds(elapsed: 27) == 0)
        let slot = try #require(room.playerPlanSlots.first)
        #expect(room.playerPlanSeconds(for: slot, at: receivedAt.addingTimeInterval(7), receivedAt: receivedAt) == 5)
        #expect(room.playerPlanSeconds(for: slot, at: receivedAt.addingTimeInterval(27), receivedAt: receivedAt) == 0)
        let oldRoom = try snapshot()
        #expect(oldRoom.playerPlanSlots.isEmpty)
        let cancelled = try snapshot(fields: ["nextWave": ["minute": 0, "count": 2, "inSeconds": 0]])
        #expect(cancelled.playerPlanSlots.isEmpty)
    }

    @Test func planGroupsSimultaneousEventsAndDecodesPublicDetails() throws {
        let taskEvent = planEvent("tasks", minute: 0, seconds: 0, fields: [
            "taskCount": 1, "title": "开场题", "note": "看完整计划前可以先签到。",
            "details": [["title": "找标志", "category": "photo", "prompt": "拍下地标", "points": 3,
                         "estimatedMinutes": 2, "durationMinutes": 4, "rewardCardTitle": "提示卡", "teamOnce": true]]
        ])
        let locationEvent = planEvent("location", minute: 0, seconds: 0)
        let noticeEvent = planEvent("notice", minute: 4, seconds: 240, fields: ["title": "集合提示"])
        let room = try snapshot(status: "waiting", fields: ["planEvents": [noticeEvent, taskEvent, locationEvent]])
        #expect(room.playerPlanSlots.map(\.minute) == [0, 4])
        let opening = try #require(room.playerPlanSlots.first)
        #expect(opening.heading == "开赛时")
        #expect(opening.events.map(\.id) == ["0-tasks", "0-location"])
        let task = try #require(opening.events.first)
        #expect(task.title == "开场题")
        #expect(task.note == "看完整计划前可以先签到。")
        #expect(task.taskCount == 1)
        #expect(task.details?.first == PlanTaskPreview(title: "找标志", category: "photo", prompt: "拍下地标", points: 3,
                                                      estimatedMinutes: 2, durationMinutes: 4, rewardCardTitle: "提示卡", teamOnce: true))
        #expect(task.details?.first?.categoryLabel == "拍照")
        #expect(opening.startsAt == nil)
    }

    @Test func planSnapshotSupersedesLegacyWaveIncludingWhenEditedOrCleared() throws {
        let legacy = ["minute": 3, "count": 8, "inSeconds": 180]
        let first = planEvent("tasks", minute: 3, seconds: 180, fields: ["title": "任务批次", "note": "到桥边集合"])
        let changed = planEvent("tasks", minute: 3, seconds: 180, fields: ["title": "改到广场", "taskCount": 0])
        let original = try snapshot(fields: ["planEvents": [first], "nextWave": legacy])
        let updated = try snapshot(fields: ["planEvents": [changed], "nextWave": legacy])
        let cleared = try snapshot(fields: ["planEvents": [], "nextWave": legacy])
        #expect(original.playerPlanSlots.first?.events.count == 1)
        #expect(original.playerPlanSlots.first?.events.first?.note == "到桥边集合")
        #expect(updated.playerPlanSlots.first?.events.first?.title == "改到广场")
        #expect(updated.playerPlanSlots.first?.events.first?.note == nil)
        #expect(updated.playerPlanSlots.first?.events.first?.taskCount == 0)
        #expect(cleared.nextWave?.count == 8)
        #expect(cleared.playerPlanSlots.isEmpty)
    }

    @Test func activePlanUsesServerTimeForCountdownAndReachesZero() throws {
        let wireTime = "2026-12-17T11:00:12.500Z"
        let versioned = planEvent("notice", minute: 5, seconds: 13, fields: ["startsAt": wireTime])
        let room = try snapshot(fields: ["planEvents": [versioned]])
        let slot = try #require(room.playerPlanSlots.first)
        #expect(slot.startsAt == RoomSnapshot.date(wireTime))
        #expect(room.playerPlanSeconds(for: slot, at: receivedAt.addingTimeInterval(12), receivedAt: receivedAt) == 1)
        #expect(room.playerPlanSeconds(for: slot, at: receivedAt.addingTimeInterval(12.5), receivedAt: receivedAt) == 0)
        #expect(room.playerPlanSeconds(for: slot, at: receivedAt.addingTimeInterval(40), receivedAt: receivedAt) == 0)
        let malformed = try snapshot(fields: ["planEvents": [planEvent("notice", minute: 5, seconds: 13, fields: ["startsAt": "invalid"]) ]])
        let fallback = try #require(malformed.playerPlanSlots.first)
        #expect(fallback.startsAt == nil)
        #expect(malformed.playerPlanSeconds(for: fallback, at: receivedAt.addingTimeInterval(12), receivedAt: receivedAt) == 1)
    }

    @Test func nonActivePlanFreezesAndSuppressesWallClock() throws {
        let event = planEvent("location", minute: 5, seconds: 30, fields: ["startsAt": "2026-12-17T11:00:30Z"])
        let fields = ["planEvents": [event]]
        for status in ["waiting", "paused"] {
            let room = try snapshot(status: status, fields: fields)
            let slot = try #require(room.playerPlanSlots.first)
            #expect(slot.startsAt == nil)
            #expect(room.playerPlanSeconds(for: slot, at: receivedAt.addingTimeInterval(90), receivedAt: receivedAt) == 30)
        }
        for status in ["settling", "ended"] {
            #expect(try snapshot(status: status, fields: fields).playerPlanSlots.isEmpty)
        }
    }

    @Test func heldHintCardsAreAllOfferedUntilReviewOrUnlock() throws {
        let available: [String: Any] = ["title": "自选提示卡", "description": "", "price": 0, "status": "available", "effect": "taskHint"]
        let fields = [
            "cards": ["one", "two", "used"].map { id in available.merging(["id": id]) { _, new in new } },
            "inventory": [["cardId": "one", "quantity": 1], ["cardId": "two", "quantity": 2], ["cardId": "used", "quantity": 0]]
        ]
        let room = try snapshot(tasks: [
            task("play", claimed: true, fields: ["hintAvailable": true]),
            task("unlocked", claimed: true, fields: ["hintAvailable": true, "hint": "已取得提示"])
        ], fields: fields)
        let task = room.tasks[0]
        #expect(room.playerHintCards(for: task, reviews: []).map(\.id) == ["one", "two"])
        #expect(room.playerHintCards(for: task, reviews: [RoomReview(id: "p", kind: "task", status: .pending, playerId: "me", title: "审核中")]).isEmpty)
        #expect(room.playerHintCards(for: room.tasks[1], reviews: []).isEmpty)
    }

    @Test func manualCardUsesOriginalIDAndPermitsOnlyOnePendingApplication() throws {
        let records = [
            review("pending", kind: "redeem", status: "pending", target: "held"),
            review("draft", kind: "redeem", status: "draft", target: "held"),
            review("returned", kind: "redeem", status: "rejected", target: "empty"),
            review("someone-else", kind: "redeem", status: "draft", target: "held", player: "other")
        ]
        let room = try snapshot(reviews: records, fields: cardFields)
        #expect(room.editableRedemption(for: "held")?.id == "pending")
        #expect(room.playerRedemptionRequest(cardID: "held", reviewID: nil, action: .submit) == nil)
        #expect(room.playerRedemptionRequest(cardID: "held", reviewID: "draft", action: .submit) == nil)
        #expect(room.playerRedemptionRequest(cardID: "held", reviewID: "someone-else", action: .draft) == nil)
        #expect(room.playerRedemptionRequest(cardID: "empty", reviewID: "draft", action: .draft) == nil)
        #expect(room.playerRedemptionRequest(cardID: "held", reviewID: "pending", action: .submit, answer: " 说明 ") ==
                ["kind": "redeem", "action": "submit", "cardId": "held", "id": "pending", "answer": "说明"])
        #expect(room.playerRedemptionRequest(cardID: "empty", reviewID: "returned", action: .submit)?["id"] == "returned")
        #expect(room.playerRedemptionRequest(cardID: "builtin", reviewID: nil, action: .draft) == nil)
        #expect(room.playerRedemptionRequest(cardID: "missing", reviewID: nil, action: .draft) == nil)
    }

    @Test func pausedCardDraftAcceptsOptionalTextAndDeletesWithoutStock() throws {
        let records = [review("draft", kind: "redeem", status: "draft", target: "held")]
        let room = try snapshot(status: "paused", reviews: records, fields: cardFields)
        #expect(room.playerRedemptionRequest(cardID: "held", reviewID: "draft", action: .submit) == nil)
        #expect(room.playerRedemptionRequest(cardID: "held", reviewID: "draft", action: .draft)?["answer"] == "")
        #expect(room.playerRedemptionRequest(cardID: "held", reviewID: "draft", action: .draft, answer: String(repeating: "字", count: 1_000)) != nil)
        #expect(room.playerRedemptionRequest(cardID: "held", reviewID: "draft", action: .draft, answer: String(repeating: "字", count: 1_001)) == nil)
        let noStock = try snapshot(status: "paused", reviews: records)
        #expect(noStock.playerRedemptionRequest(cardID: "held", reviewID: "draft", action: .delete) ==
                ["kind": "redeem", "action": "delete", "cardId": "held", "id": "draft"])
        #expect(noStock.playerRedemptionRequest(cardID: "held", reviewID: nil, action: .draft) == nil)
    }

    @Test func closedRoomRejectsServerPositionsEvenIfSnapshotContainsThem() throws {
        let point: [String: Any] = [
            "playerId": "other", "nickname": "另一个玩家", "latitude": 20.0, "longitude": 30.0,
            "accuracy": 4, "updatedAt": "2026-12-17T11:00:00Z", "mode": "live"
        ]
        let settings: [String: Any] = [
            "enabled": true, "intervalMinutes": 1, "sharingDisabled": true,
            "liveTracking": true, "publicActive": true
        ]
        let room = try snapshot(fields: ["positions": [point], "locationSharing": settings, "canViewLive": true])
        #expect(room.positions?.count == 1)
        #expect(room.visibleMapPositions(at: receivedAt, timestamps: ["other": receivedAt]).isEmpty)
        #expect(room.liveMapIdentity(receivedAt: receivedAt, now: receivedAt) == nil)
    }

    private func pick(_ room: RoomSnapshot, drafts: Set<String> = [], after: TimeInterval = 0) -> PlayerTaskRecommendation? {
        PlayerTaskRecommendation.pick(in: room, localDraftIDs: drafts, now: receivedAt.addingTimeInterval(after), receivedAt: receivedAt)
    }

    private func snapshot(status: String = "active", tasks: [[String: Any]] = [], reviews: [[String: Any]] = [],
                          fields: [String: Any] = [:]) throws -> RoomSnapshot {
        let base: [String: Any] = [
            "code": "ABCDEF", "name": "联机测试", "status": status, "revision": 1,
            "serverNow": "2026-12-17T11:00:00Z", "deadline": "2026-12-17T11:05:00Z",
            "remainingSeconds": 300, "durationMinutes": 10, "ghostCount": 1,
            "viewer": viewer(), "players": [], "scores": ["human": 0, "ghost": 0],
            "tasks": tasks, "announcements": [], "submissions": [], "captures": [], "reviews": reviews
        ]
        return try JSONDecoder().decode(RoomSnapshot.self, from: JSONSerialization.data(withJSONObject: base.merging(fields) { _, new in new }))
    }

    private func viewer(active: Bool = true) -> [String: Any] {
        ["id": "me", "nickname": "我", "role": "human", "active": active]
    }

    private func planEvent(_ kind: String, minute: Int, seconds: Int, fields: [String: Any] = [:]) -> [String: Any] {
        ["kind": kind, "minute": minute, "inSeconds": seconds].merging(fields) { _, new in new }
    }

    private func task(_ id: String, minutes: Int? = nil, endsAt: String? = nil, claimed: Bool = false,
                      fields: [String: Any] = [:]) -> [String: Any] {
        var base: [String: Any] = [
            "id": id, "title": id, "category": "quiz", "prompt": "", "points": 3,
            "published": true, "claimed": claimed
        ]
        base["estimatedMinutes"] = minutes
        base["endsAt"] = endsAt
        return base.merging(fields) { _, new in new }
    }

    private func review(_ id: String, kind: String, status: String, target: String, player: String = "me") -> [String: Any] {
        ["id": id, "kind": kind, "status": status, "title": id, "playerId": player,
         kind == "redeem" ? "cardId" : "taskId": target]
    }

    private var cardFields: [String: Any] {
        let ordinary: [String: Any] = ["title": "道具卡", "description": "", "price": 0, "status": "available"]
        return [
            "manualCardReview": true,
            "cards": [
                ordinary.merging(["id": "held"]) { _, new in new },
                ordinary.merging(["id": "empty", "effect": ""]) { _, new in new },
                ordinary.merging(["id": "builtin", "effect": "bonus3"]) { _, new in new },
                ordinary.merging(["id": "missing"]) { _, new in new }
            ],
            "inventory": [["cardId": "held", "quantity": 1], ["cardId": "empty", "quantity": 1],
                          ["cardId": "builtin", "quantity": 1], ["cardId": "missing", "quantity": 0]]
        ]
    }
}
