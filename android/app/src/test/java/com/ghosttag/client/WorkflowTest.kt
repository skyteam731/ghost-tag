package com.ghosttag.client

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

internal fun fixture() = JSONObject("""
    {"code":"BJA526","name":"北京城市探索赛","status":"active","revision":12,
     "serverNow":"2026-12-12T05:00:00Z","remainingSeconds":2100,"durationMinutes":45,
     "viewer":{"id":"p","nickname":"小路","role":"ghost","active":true,"score":6},
     "players":[{"id":"p","nickname":"小路","role":"ghost","active":true,"score":6},
        {"id":"q","nickname":"北海","role":"human","active":true,"score":15}],
     "scores":{"human":15,"ghost":6},
     "tasks":[
        {"id":"1","title":"砖缝的节拍","category":"城市观察","prompt":"找一段重复图案，写出排列顺序。","points":2,"estimatedMinutes":2,"published":true},
        {"id":"2","title":"北京灰调色盘","category":"城市观察","prompt":"给一件灰色物品起个名字。","points":4,"estimatedMinutes":6,"published":true,"claimed":true,"endsAt":"2026-12-12T05:05:00Z"},
        {"id":"3","title":"玻璃里的天色","category":"自然","prompt":"描述云的颜色。","points":2,"published":true,"claimed":true},
        {"id":"4","title":"过期任务","prompt":"已截止","points":4,"published":true,"expired":true}
     ],
     "reviews":[{"id":"r2","kind":"task","status":"rejected","taskId":"2","title":"北京灰调色盘","note":"请补充色调"},
                {"id":"r3","kind":"task","status":"pending","taskId":"3","title":"玻璃里的天色"}]}
""").toRoom()

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class WorkflowTest {
    @Test fun roundSkipAndStayLeaveIndependentActionsIntact() {
        val room = fixture()
        val shared = room.copy(liveAutoConsent = true, liveLocationJoined = true, liveLocationEligible = true,
            locationSharing = room.locationSharing.copy(enabled = true, liveTracking = true, publicActive = true,
                publicationMode = PublicationMode.parse("rounds")))
        assertEquals(PublicationMode.ROUNDS, shared.locationSharing.publicationMode)
        assertEquals(LiveReportMode.PUBLIC, shared.copy(skipSharePending = true).liveReportMode())
        val skipped = shared.copy(skipShareActive = true)
        assertNull(skipped.liveReportMode())
        assertTrue(skipped.waitForShareResume())
        assertFalse(skipped.copy(liveAutoConsent = false).waitForShareResume())
        assertFalse(skipped.copy(phase = Phase.ENDED).waitForShareResume())
        assertFalse(shared.waitForShareResume())
        val held = room.copy(stayUntil = room.serverNow.plusSeconds(180))
        val response = ReviewEditorState("task", "答题", taskId = "2", answer = "说明")
        assertTrue(response.canSubmit(room))
        assertFalse(response.canSubmit(held))
        assertTrue(response.canSubmit(held.copy(serverNow = room.serverNow.plusSeconds(180))))
        assertTrue(ReviewEditorState("capture", "抓捕", targetId = "q", hasSavedPhoto = true).canSubmit(held))
        assertTrue(room.players.last().isOpponentOf(room.viewer))
        assertFalse(room.players.last().copy(role = room.viewer.role).isOpponentOf(room.viewer))
        assertFalse(room.players.last().copy(active = false).isOpponentOf(room.viewer))
    }

}
