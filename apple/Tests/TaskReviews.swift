import Foundation

// 在 apple 目录运行，独立测试不依赖 SwiftUI 或网络。
// xcrun swiftc Sources/GhostTag/Models.swift Tests/TaskReviews.swift -o "$TMPDIR/TaskReviews" && "$TMPDIR/TaskReviews"
@main
struct TaskReviews {
    static func main() throws {
        let json = """
        {
          "code":"ABCDEF", "name":"任务审核", "status":"active", "revision":1,
          "serverNow":"2026-12-13T00:00:00Z", "remainingSeconds":900, "durationMinutes":15, "ghostCount":1,
          "viewer":{"id":"me","nickname":"玩家","role":"human","active":true},
          "players":[], "scores":{"human":0,"ghost":0}, "tasks":[], "announcements":[], "captures":[],
          "submissions":[{"id":"legacy","taskId":"t","playerId":"me","status":"pending","hasPhoto":false}],
          "reviews":[
            {"id":"hint","kind":"change","title":"已使用提示卡","taskId":"t","playerId":"me","status":"approved"},
            {"id":"other","kind":"task","title":"任务","taskId":"t","playerId":"other","status":"approved"},
            {"id":"pass","kind":"task","title":"任务","taskId":"u","playerId":"me","status":"approved"},
            {"id":"retry","kind":"task","title":"任务","taskId":"t","playerId":"me","status":"rejected"}
          ]
        }
        """
        guard var snapshot = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            preconditionFailure("测试房间格式无效")
        }
        func room() throws -> RoomSnapshot {
            try JSONDecoder().decode(RoomSnapshot.self, from: JSONSerialization.data(withJSONObject: snapshot))
        }

        let current = try room()
        precondition(current.reviewItems.count == 4)
        precondition(current.myTaskReviews(for: "t").map(\.id) == ["retry"])
        precondition(current.myTaskReviews(for: "u").map(\.id) == ["pass"])

        snapshot["reviews"] = []
        let empty = try room()
        precondition(empty.myTaskReviews(for: "t").isEmpty)
        snapshot.removeValue(forKey: "reviews")
        let legacy = try room()
        precondition(legacy.myTaskReviews(for: "t").map(\.id) == ["legacy"])
        print("TaskReviews passed")
    }
}
