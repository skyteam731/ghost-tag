#if os(macOS)
import Foundation
import Testing
@testable import PlayerLogicProbe

struct GMPlanTests {
    private let receivedAt = Date(timeIntervalSince1970: 1_000)

    private func snapshot(status: String = "active", version: String = "original") throws -> RoomSnapshot {
        let json = """
        {
          "code":"ABCDEF", "name":"计划测试", "status":"\(status)", "revision":1,
          "serverNow":"2026-12-13T23:56:00Z", "deadline":"2026-12-14T00:06:00Z",
          "remainingSeconds":600, "durationMinutes":15, "ghostCount":1,
          "viewer":{"id":"gm","nickname":"裁判","role":"gm","active":true},
          "players":[], "scores":{"human":0,"ghost":0}, "announcements":[], "captures":[],
          "submissions":[], "planVersion":"\(version)",
          "tasks":[
            {"id":"a","title":"原任务","category":"观察","prompt":"题目","points":2,"claimed":false,"published":false,"releaseMinute":7},
            {"id":"b","title":"新任务","category":"观察","prompt":"题目","points":2,"claimed":false,"published":false},
            {"id":"c","title":"已发任务","category":"观察","prompt":"题目","points":2,"claimed":false,"published":true}
          ],
          "planEvents":[{"kind":"tasks","minute":7,"inSeconds":120,"showDetails":true,"showNote":false,"note":"场控备注","taskCount":1}]
        }
        """
        return try JSONDecoder().decode(RoomSnapshot.self, from: Data(json.utf8))
    }

    @Test func clockAdvancesThroughMidnightAndFreezesWhenPaused() throws {
        let active = try snapshot()
        let paused = try snapshot(status: "paused")
        let later = receivedAt.addingTimeInterval(61)
        #expect(active.firstPlanMinute(at: later, receivedAt: receivedAt) == 7)
        #expect(paused.firstPlanMinute(at: later, receivedAt: receivedAt) == 6)
        #expect(active.estimatedStart(minute: 10) == RoomSnapshot.date("2026-12-14T00:01:00Z"))
        #expect(paused.estimatedStart(minute: 10) == nil)
    }

    @Test func editingTasksPreservesSelectionAndVisibility() throws {
        let room = try snapshot()
        let event = try #require(room.planEvents?.first)
        var draft = GMPlanDraft(room: room, event: event)
        #expect(draft.taskIDs == ["a"])
        #expect(draft.note == "场控备注")
        #expect(!draft.showNote && draft.showDetails)
        draft.minute = "8"
        draft.taskIDs.insert("b")
        #expect(draft.problem(in: room, first: 6) == nil)
        let body = draft.payload()
        #expect(body["minute"] as? Int == 8)
        #expect(body["previousMinute"] as? Int == 7)
        #expect(body["taskIds"] as? [String] == ["a","b"])
        #expect(body["showNote"] as? Bool == false)
        #expect(body["expectedPlanVersion"] as? String == room.planVersion)
        let removal = draft.payload(remove: true)
        #expect(removal["minute"] as? Int == 7)
        #expect(removal["remove"] as? Bool == true)
        #expect(removal["note"] == nil && removal["taskIds"] == nil)
        draft.taskIDs = []
        #expect(draft.payload()["showDetails"] as? Bool == false)
    }

    @Test func conflictsAndImpossibleTimesBlockSaving() throws {
        let room = try snapshot()
        let changed = try snapshot(version: "newer")
        var draft = GMPlanDraft(room: room)
        for minute in ["5", "7", "15", "not-a-minute"] {
            draft.minute = minute
            #expect(draft.problem(in: room, first: 6) != nil)
        }
        draft.minute = "8"
        #expect(draft.problem(in: room, first: 6) == nil)
        #expect(draft.problem(in: changed, first: 6) != nil)
        for task in ["a","c","missing"] {
            draft.taskIDs = [task]
            #expect(draft.problem(in: room, first: 6) != nil)
        }
        var notice = GMPlanDraft(room: room, kind: .notice)
        notice.minute = "7"
        #expect(notice.problem(in: room, first: 6) != nil)
        notice.title = "同时提醒"
        #expect(notice.problem(in: room, first: 6) == nil)
        notice.note = String(repeating: "字", count: 401)
        #expect(notice.problem(in: room, first: 6) != nil)
    }
}
#endif
