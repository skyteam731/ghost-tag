#if os(macOS)
import Foundation
import Testing
@testable import PlayerLogicProbe

struct GMReviewBatchTests {
    private func room(status: String = "active", version: String = "v1", first: Int = 0,
                      includeSecond: Bool = true, kind: String = "task") throws -> RoomSnapshot {
        let second = includeSecond ? #",{"id":"b","status":"pending","kind":"task","revision":4,"playerId":"one","title":"接力"}"# : ""
        let raw = """
        {"code":"ABCDEF","name":"审核","status":"\(status)","revision":10,
         "serverNow":"2026-12-18T06:00:00Z","remainingSeconds":32,"durationMinutes":15,"ghostCount":1,
         "viewer":{"id":"gm","nickname":"裁判","role":"gm","active":true},"players":[],
         "scores":{"human":0,"ghost":0},"announcements":[],"captures":[],"submissions":[],"tasks":[],
         "supportsReviewBatch":true,"planVersion":"\(version)",
         "reviews":[{"id":"a","status":"pending","kind":"\(kind)","revision":\(first),"playerId":"one","title":"观察"}\(second)]}
        """
        return try JSONDecoder().decode(RoomSnapshot.self, from: Data(raw.utf8))
    }

    private func pair(_ room: RoomSnapshot) -> GMReviewSelection {
        var choice = GMReviewSelection()
        for item in room.reviewItems { choice.select(item, on: true, plan: room.planVersion ?? "") }
        return choice
    }

    @Test func keepsOriginalAnswerVersionsAndTrimsNote() throws {
        let original = try room()
        let choice = pair(original)
        let body = try #require(choice.payload(in: original, decision: "approve", note: "  通过  "))
        #expect(body["note"] as? String == "通过")
        #expect(body["expectedPlanVersion"] as? String == "v1")
        let items = try #require(body["items"] as? [[String: Any]])
        #expect(items.compactMap { $0["expectedRevision"] as? Int } == [0, 4])
        #expect(choice.payload(in: original, decision: "confirm", note: "") == nil)
        #expect(choice.payload(in: original, decision: "reject", note: String(repeating: "字", count: 251)) == nil)
        #expect(try choice.payload(in: room(first: 1), decision: "approve", note: "") == nil)
        #expect(try choice.payload(in: room(status: "settling"), decision: "approve", note: "") == nil)
        #expect(try choice.payload(in: room(version: "v2"), decision: "reject", note: "") == nil)
    }

    @Test func refreshNeverSilentlyAcceptsANewSubmission() throws {
        var choice = try pair(room())
        let revised = try room(first: 1)
        #expect(choice.reconcile(revised) != nil)
        #expect(choice.sortedIDs == ["b"])
        #expect(choice.valid(in: revised))
        let withdrawn = try room(first: 2, includeSecond: false)
        #expect(choice.reconcile(withdrawn) != nil)
        #expect(choice.count == 0)
        choice = pair(revised)
        let changed = try room(version: "v2")
        #expect(choice.reconcile(changed) != nil)
        #expect(choice.count == 0)
    }

    @Test func noTerminalOrFinancialActionsCanBeSelected() throws {
        for kind in ["capture", "purchase", "score", "redeem", "change"] {
            let current = try room(status: "paused", kind: kind)
            let selection = pair(current)
            #expect(selection.sortedIDs == ["b"])
            #expect(selection.valid(in: current))
        }
        var choice = GMReviewSelection()
        for i in 1...51 {
            choice.select(RoomReview(id: String(i), kind: "task", status: .pending, playerId: "test", title: "用例"),
                          on: true, plan: "p")
        }
        #expect(choice.count == 50)
    }
}
#endif
