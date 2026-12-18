#if os(macOS)
import Foundation
import Testing
@testable import PlayerLogicProbe

struct ActivityPresetTests {
    private func waiting(_ status: String = "waiting", limited: Bool = false) throws -> RoomSnapshot {
        let restrictions = limited ? #","participantIds":["PERSONAL-ID"]"# : ""
        let raw = """
        {
          "name":"跨局复用", "durationMinutes":25, "ghostCount":1, "status":"\(status)",
          "code":"ABCDEF","serverNow":"2026-04-13T06:55:00Z", "revision":8,"remainingSeconds":1500,
          "viewer":{"id":"gm","nickname":"裁判","role":"gm","active":true},
          "players":[{"id":"PERSONAL-ID","nickname":"旧玩家","active":true,"role":"unassigned","score":55}],
          "scores":{"human":55,"ghost":0}, "announcements":[],"captures":[],"submissions":[],
          "playerSettings":[{"playerId":"PERSONAL-ID","inventory":[],"claimedTaskIds":[],"blockedTaskIds":["blocked"]}],
          "cards":[{"id":"ORIGINAL-CARD","title":"助攻","price":3,"status":"waitlist","description":"问一题","effect":"taskHint"}],
          "locationSharing":{"publicationMode":"timetable","scheduleMinutes":[7],"enabled":true,
                             "retainLastPoint":true,"audienceRule":"reciprocal","intervalMinutes":1\(restrictions)},
          "tasks":[
            {"id":"t01","title":"默认","category":"分类","prompt":"默认说明","points":2,"claimed":false,"published":true},
            {"id":"t02","title":"已改","category":"观察","prompt":"改过题面","points":4,"claimed":false,"published":false},
            {"id":"OLD-TASK","title":"自定义","category":"观察","prompt":"保留题面","tags":["接力"],"points":0,
             "rewardCardId":"ORIGINAL-CARD","durationMinutes":3,"estimatedMinutes":2,"hint":"可选线索","teamOnce":true,
             "claimed":false,"published":false,"releaseMinute":7},
            {"id":"absolute","title":"限日","category":"观察","prompt":"固定日历","points":4,"claimed":false,"published":true,"endsAt":"2026-04-13T07:00:00Z"},
            {"id":"blocked","title":"受限","category":"观察","prompt":"限制领取","points":4,"claimed":false,"published":false,"releaseMinute":10},
            {"id":"zone","title":"处罚","category":"观察","prompt":"区域题","points":4,"claimed":false,"published":true,
             "penalty":{"latitude":30.1,"longitude":125.4,"radiusMeters":90,"durationMinutes":5,"effect":"deductPoints","points":1}}
          ],
          "planEvents":[
            {"kind":"tasks","minute":7,"inSeconds":420,"title":"七分钟","taskCount":1,"note":"秘密地点","showNote":false,"showDetails":true},
            {"kind":"location","minute":7,"inSeconds":420,"title":"第一轮"},
            {"kind":"notice","minute":7,"inSeconds":420,"title":"集合","note":"公开文字","showNote":true},
            {"kind":"tasks","minute":10,"inSeconds":600,"taskCount":1,"title":"被移除的事件"},
            {"kind":"tasks","minute":11,"inSeconds":660,"title":"空档"}
          ]
        }
        """
        return try JSONDecoder().decode(RoomSnapshot.self, from: Data(raw.utf8))
    }

    @Test func exportRewritesReferencesAndDoesNotCarryPrivateData() throws {
        let catalog = [OpeningPreset.Entry(id: "t01", title: "默认", category: "分类", points: 2, prompt: "默认说明")]
        let preview = try ActivityPreview.export(waiting(), catalog: catalog)
        let result = preview.kit
        let body = try result.encoded()
        let output = String(decoding: body, as: UTF8.self)
        for text in ["PERSONAL-ID", "旧玩家", "ORIGINAL-CARD", "OLD-TASK", "ABCDEF", "秘密地点", "latitude",
                     "longitude", "限制领取", "固定日历", "被移除的事件", "区域题", "默认说明"] {
            #expect(!output.contains(text))
        }
        #expect(try OpeningPreset.decode(body) == result)
        #expect(result.cards?.first?.ref == "c1")
        #expect(result.tasks?.map(\.ref) == ["t02", "q1"])
        #expect(result.tasks?.last?.rewardRef == "c1")
        #expect(result.tasks?.last?.teamOnce == true)
        #expect(result.tasks?.last?.durationMinutes == 3)
        #expect(result.taskIds == ["t01"])
        #expect(result.releaseMinutes == ["q1": 7])
        #expect(result.timeline.map(\.minute) == [7, 7, 7, 11])
        #expect(result.timeline.first { $0.kind == "notice" }?.publicNote == "公开文字")
        #expect(result.hasHints && !result.removingHints().hasHints)
        #expect(preview.warnings.count == 2)
        #expect(result.locationMode == .timetable)
        #expect(result.retainLastPoint == true)
        #expect(result.audienceRule == "reciprocal")
        let payload = try result.makePayload()
        #expect(payload["name"] == nil && payload["durationMinutes"] == nil && payload["ghostCount"] == nil)
        #expect(payload["tasks"] != nil && payload["cards"] != nil && payload["events"] != nil)
    }

    @Test func neverBroadenARosterOrReplayAnActiveGame() throws {
        let kit = try ActivityPreview.export(waiting(limited: true)).kit
        #expect(kit.locationMode == .manual && kit.scheduleMinutes == nil)
        #expect(!kit.timeline.contains { $0.kind == "location" })
        #expect(throws: PresetError.self) { try ActivityPreview.export(waiting("active")) }
    }

    @Test func portalAndNativeTemplatesAreCompatible() throws {
        let v1 = Data(#"{"version":1,"name":"  旧版  ","durationMinutes":60,"ghostCount":1,"locationMode":"timetable","scheduleMinutes":[15,10,15],"taskIds":["t52","t02"]}"#.utf8)
        let basic = try OpeningPreset.decode(v1)
        #expect(basic.name == "旧版")
        #expect(basic.scheduleMinutes == [10, 15])
        #expect(try basic.makePayload()["cards"] == nil)
        let relay = OpeningPreset.relay
        #expect(try OpeningPreset.decode(relay.encoded()) == relay)
        #expect(!relay.hasValidSchedule(for: 35))
        #expect(relay.hasValidSchedule(for: 36))
        var updated = relay
        updated.changeSharing(.timetable, schedule: [10, 28])
        #expect(updated.timeline.map(\.minute) == [8, 10, 23, 28, 35])
        #expect(updated.timeline.first { $0.minute == 10 }?.title == nil)
        updated.changeSharing(.off, schedule: [])
        #expect(try updated.validated().timeline.map(\.minute) == [8, 23, 35])
    }

    @Test func malformedAndNonPortableFilesFailBeforeCreate() throws {
        let raw = try OpeningPreset.relay.encoded()
        let dict = try #require(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        for key in ["tasks", "events", "cards"] {
            var invalid = dict
            var records = try #require(dict[key] as? [[String: Any]])
            records[0]["playerId"] = "unexpected"
            invalid[key] = records
            let bytes = try JSONSerialization.data(withJSONObject: invalid)
            #expect(throws: PresetError.self) { try OpeningPreset.decode(bytes) }
            invalid.removeValue(forKey: key)
            let missing = try JSONSerialization.data(withJSONObject: invalid)
            #expect(throws: PresetError.self) { try OpeningPreset.decode(missing) }
        }
        let changes: [(inout OpeningPreset) -> Void] = [
            { $0.taskIds.append("q2") }, { $0.taskIds.append("q3") }, { $0.taskIds.append("t99") },
            { $0.cards = [] }, { $0.events?.append(.init(kind: "tasks", minute: 8)) },
            { $0.events?.append(.init(kind: "location", minute: 6)) },
            { $0.events?.append(.init(kind: "notice", minute: 19, title: " ")) },
            { $0.events?.append(.init(kind: "tasks", minute: 16, showDetails: true)) },
            { $0.scheduleMinutes = [28,12] }, { $0.durationMinutes = 35 }
        ]
        for change in changes {
            var broken = OpeningPreset.relay
            change(&broken)
            #expect(throws: PresetError.self) { try broken.makePayload() }
        }
        #expect(throws: PresetError.self) { try OpeningPreset.decode(Data(count: OpeningPreset.maxBytes + 1)) }
    }
}
#endif
