import Foundation
import Testing
@testable import PlayerLogicProbe

struct MapRoundTests {
    private let receivedAt = Date(timeIntervalSince1970: 1_000)
    private let serverNow = "2026-12-18T09:30:00Z"

    @Test func joinedMapIdentityIsStableAcrossRefreshButChangesWithParticipationAndRound() throws {
        let joined = try snapshot(joined: true)
        let original = try #require(joined.liveMapIdentity(receivedAt: receivedAt, now: receivedAt))
        let refreshAt = receivedAt.addingTimeInterval(6)
        #expect(joined.liveMapIdentity(receivedAt: refreshAt, now: refreshAt) == original)

        let exited = try snapshot(joined: false)
        let nextRound = try snapshot(window: "round-2", joined: true)
        #expect(exited.liveMapIdentity(receivedAt: receivedAt, now: receivedAt) != original)
        #expect(nextRound.liveMapIdentity(receivedAt: receivedAt, now: receivedAt) != original)
        #expect(try snapshot(joined: false, canView: false, audience: "reciprocal")
            .liveMapIdentity(receivedAt: receivedAt, now: receivedAt) == nil)
        #expect(try snapshot(joined: true, canView: false, audience: "reciprocal")
            .liveMapIdentity(receivedAt: receivedAt, now: receivedAt) != nil)
    }

    @Test func pauseRoundEndAndDisabledSharingInvalidateMapIdentity() throws {
        for status in ["waiting", "paused", "settling", "ended"] {
            let state = try snapshot(status: status)
            #expect(state.liveMapExpiry(receivedAt: receivedAt) == nil)
            #expect(state.liveMapIdentity(receivedAt: receivedAt, now: receivedAt) == nil)
        }
        for state in [try snapshot(publicActive: false), try snapshot(disabled: true),
                      try snapshot(viewerActive: false)] {
            #expect(state.liveMapExpiry(receivedAt: receivedAt) == nil)
            #expect(state.liveMapIdentity(receivedAt: receivedAt, now: receivedAt) == nil)
        }
    }

    @Test func mapMustExpireAtEarliestServerBoundaryOrOfflineSafetyLimit() throws {
        let offlineLimit = try snapshot()
        let windowLimit = try snapshot(windowEnd: "2026-12-18T09:30:07Z")
        let matchLimit = try snapshot(deadline: "2026-12-18T09:30:11Z")
        for (state, seconds) in [(offlineLimit, 20.0), (windowLimit, 7.0), (matchLimit, 11.0)] {
            let expiry = receivedAt.addingTimeInterval(seconds)
            #expect(state.liveMapExpiry(receivedAt: receivedAt) == expiry)
            #expect(state.liveMapIdentity(receivedAt: receivedAt, now: expiry.addingTimeInterval(-0.1)) != nil)
            #expect(state.liveMapIdentity(receivedAt: receivedAt, now: expiry) == nil)
        }
    }

    @Test func reciprocalVisibilityRequiresFreshOwnPublicPositionOrExemption() throws {
        let room = try snapshot(audience: "reciprocal", positions: [point("me"), point("other"), point("private", mode: "background")])
        let times = ["me": receivedAt, "other": receivedAt.addingTimeInterval(15), "private": receivedAt]
        #expect(Set(room.visibleMapPositions(at: receivedAt.addingTimeInterval(19), timestamps: times).map(\.id)) == ["me", "other"])
        #expect(room.visibleMapPositions(at: receivedAt.addingTimeInterval(20), timestamps: times).isEmpty)

        let exempt = try snapshot(joined: false, audience: "reciprocal", skipShare: true, positions: [point("other")])
        #expect(exempt.visibleMapPositions(at: receivedAt.addingTimeInterval(20), timestamps: times).map(\.id) == ["other"])
        let denied = try snapshot(joined: true, canView: false, audience: "reciprocal", positions: [point("me"), point("other")])
        #expect(denied.visibleMapPositions(at: receivedAt.addingTimeInterval(19), timestamps: times).map(\.id) == ["me"])
    }

    @Test func mapSeparatesAllAudienceAndGMPrivateVisibilityAndFreshness() throws {
        let positions = [point("other"), point("private", mode: "background")]
        let times = ["other": receivedAt, "private": receivedAt]
        let player = try snapshot(joined: false, positions: positions)
        #expect(player.visibleMapPositions(at: receivedAt, timestamps: times).map(\.id) == ["other"])
        let gm = try snapshot(role: "gm", joined: false, positions: positions)
        #expect(Set(gm.visibleMapPositions(at: receivedAt, timestamps: times).map(\.id)) == ["other", "private"])
        #expect(gm.visibleMapPositions(at: receivedAt.addingTimeInterval(20), timestamps: times).map(\.id) == ["private"])
        #expect(gm.visibleMapPositions(at: receivedAt.addingTimeInterval(90), timestamps: times).isEmpty)
    }

    private func snapshot(status: String = "active", role: String = "human", window: String = "round-1",
                          joined: Bool = true, canView: Bool = true, audience: String = "all",
                          publicActive: Bool = true, disabled: Bool = false, viewerActive: Bool = true,
                          skipShare: Bool = false, windowEnd: String? = nil,
                          deadline: String = "2026-12-18T09:45:00Z",
                          positions: [[String: Any]] = []) throws -> RoomSnapshot {
        var sharing: [String: Any] = ["enabled": true, "intervalMinutes": 3, "liveTracking": true,
                                     "publicationMode": "timetable", "publicActive": publicActive,
                                     "sharingDisabled": disabled, "audienceRule": audience]
        sharing["endsAt"] = windowEnd
        let body: [String: Any] = [
            "code": "ABCDEF", "name": "地图轮次测试", "status": status, "revision": 1,
            "serverNow": serverNow, "deadline": deadline, "remainingSeconds": 900,
            "durationMinutes": 15, "ghostCount": 1,
            "viewer": ["id": "me", "nickname": "我", "role": role, "active": viewerActive],
            "players": [], "scores": ["human": 0, "ghost": 0], "tasks": [], "announcements": [],
            "submissions": [], "captures": [], "positions": positions, "locationSharing": sharing,
            "liveWindowId": window, "liveLocationJoined": joined, "canViewLive": canView, "skipShareActive": skipShare
        ]
        return try JSONDecoder().decode(RoomSnapshot.self, from: JSONSerialization.data(withJSONObject: body))
    }

    private func point(_ id: String, mode: String = "live") -> [String: Any] {
        ["playerId": id, "nickname": id, "latitude": 30.0, "longitude": 120.0,
         "accuracy": 10, "updatedAt": serverNow, "mode": mode]
    }
}
