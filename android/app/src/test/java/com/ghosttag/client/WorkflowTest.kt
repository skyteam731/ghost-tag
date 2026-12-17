package com.ghosttag.client

import androidx.test.core.app.ApplicationProvider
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

    @Test fun recommendationFiltersTasksBeyondEitherDeadlineAndKeepsUnknownEstimates() {
        val room = fixture()
        val template = room.tasks.first()
        val now = room.serverNow
        val late = template.copy(id = "task-limit", claimed = true, endsAt = now.plusSeconds(119))
        val afterMatch = template.copy(id = "match-limit", claimed = true, estimatedMinutes = 4)
        val taken = template.copy(id = "taken", teamTaken = true, claimed = true)
        val blocked = template.copy(id = "blocked", eligible = false, claimed = true)
        val hidden = template.copy(id = "hidden", published = false, claimed = true)
        val pending = template.copy(id = "3", claimed = true)
        val expired = template.copy(id = "expired", endsAt = now, claimed = true)
        val unknown = template.copy(id = "unknown", estimatedMinutes = null)
        val restricted = room.copy(deadline = now.plusSeconds(180),
            tasks = listOf(late, afterMatch, taken, blocked, hidden, pending, expired, unknown))
        assertEquals("unknown", restricted.recommendTask(emptyList(), now)?.task?.id)
        assertNull(restricted.recommendTask(emptyList(), now.plusSeconds(180)))
        assertNull(restricted.copy(phase = Phase.PAUSED).recommendTask(emptyList(), now))
        val exact = template.copy(endsAt = now.plusSeconds(120))
        assertEquals(exact.id, restricted.copy(tasks = listOf(exact)).recommendTask(emptyList(), now)?.task?.id)
    }

    @Test fun recommendationRanksWorkThenClaimEstimateDeadlineDurationAndID() {
        val room = fixture()
        val template = room.tasks.first().copy(claimed = true)
        val now = room.serverNow
        val soon = now.plusSeconds(300)
        val first = template.copy(id = "D", estimatedMinutes = 4, endsAt = soon)
        val later = template.copy(id = "E", estimatedMinutes = 1, endsAt = soon.plusSeconds(1))
        val quicker = first.copy(id = "C", estimatedMinutes = 3)
        val tie = quicker.copy(id = "B")
        val noEstimate = quicker.copy(id = "A", estimatedMinutes = null, endsAt = now.plusSeconds(30))
        val notClaimed = tie.copy(id = "Z", claimed = false, estimatedMinutes = 1, endsAt = now.plusSeconds(60))
        val options = room.copy(tasks = listOf(noEstimate, notClaimed, later, first, quicker, tie), reviews = emptyList())
        assertEquals(tie.id, options.recommendTask(emptyList(), now)?.task?.id)
        val rejected = room.reviews.first().copy(taskId = notClaimed.id)
        val candidate = options.copy(reviews = listOf(rejected)).recommendTask(emptyList(), now)
        assertEquals(notClaimed.id, candidate?.task?.id)
        assertTrue(candidate?.reason?.contains("退回") == true)
        val local = ReviewDraft("task:A", "task", noEstimate.title, null, noEstimate.id, null, null, "文案", false, false)
        assertEquals(noEstimate.id, options.recommendTask(listOf(local), now)?.task?.id)
        assertTrue(options.copy(reviews = listOf(rejected.copy(taskId = noEstimate.id, status = "approved")))
            .recommendTask(listOf(local), now)?.local == null)
    }

    @Test fun pendingTaskEditsKeepOriginalIDAndExpireAgainstTheMatchClock() {
        val room = fixture()
        val task = room.tasks[1]
        val pending = room.reviews.first().copy(status = "pending", answer = "原凭证")
        val latest = room.copy(reviews = listOf(pending))
        val editing = pending.editor().copy(answer = "修订凭证", dirty = true)
        assertTrue(editing.canSubmit(latest))
        assertFalse(pending.editor().canSubmit(latest))
        val post = editing.reviewBody("submit")
        assertEquals(pending.id, post.getString("id"))
        assertEquals(task.id, post.getString("taskId"))
        assertEquals("修订凭证", post.getString("answer"))
        assertFalse(editing.canSubmit(latest.copy(reviews = latest.reviews + pending.copy(id = "other"))))
        val cutoff = requireNotNull(task.endsAt)
        assertFalse(editing.canEdit(latest, cutoff))
        assertFalse(editing.canSubmit(latest, cutoff))
        val paused = latest.copy(phase = Phase.PAUSED, pausedAt = cutoff.minusSeconds(1), serverNow = cutoff.plusSeconds(300))
        assertTrue(editing.canEdit(paused))
        assertFalse(editing.canSubmit(paused))
    }

    @Test fun wavesAndStayRemainFrozenAndLocationSendsRequireActivePlay() {
        val json = liveFixtureJson().put("nextWave", JSONObject().put("minute", 0).put("count", 3).put("inSeconds", 100))
            .put("pausedAt", "2026-12-12T04:59:50Z").put("stayUntil", "2026-12-12T05:00:20Z")
        val room = json.toRoom()
        assertEquals(TaskWave(0, 3, 100), room.nextWave)
        assertEquals("开赛时发布 3 项任务", room.copy(phase = Phase.WAITING).nextWaveText(200))
        assertTrue(room.nextWaveText(20)?.contains("1 分 20 秒") == true)
        assertTrue(room.nextWaveText(100)?.contains("等待同步") == true)
        val paused = room.copy(phase = Phase.PAUSED)
        assertEquals(paused.nextWaveText(0), paused.nextWaveText(500))
        assertTrue(paused.nextWaveText(0)?.contains("1 分 40 秒") == true)
        assertEquals(30L, paused.staySecondsAt(paused.playingTime(60_000)))
        assertEquals(18L, paused.copy(stayRemainingSeconds = 18).staySecondsAt(paused.playingTime(60_000)))
        assertEquals(0L, room.staySecondsAt(room.playingTime(20_000)))
        assertFalse(paused.canSendLocations())
        assertFalse(paused.canSendMapLocations())
        assertTrue(room.canSendLocations())
    }

    @Test fun manualCardReviewKeepsCardAndRecordIDsAndNeverUploadsPhotos() {
        val room = fixture()
        val card = MarketCard("card", "入场券", "", 0, "blocked")
        val hint = card.copy(id = "hint", effect = "taskHint")
        val secondHint = hint.copy(id = "hint2")
        val live = room.copy(manualCardReview = true, cards = listOf(card, hint, secondHint),
            inventory = mapOf(card.id to 1, hint.id to 1, secondHint.id to 2))
        assertEquals(listOf(hint, secondHint), live.taskHintCards())
        assertEquals("卡片 · 入场券", live.taskReward(room.tasks.first().copy(rewardCardId = card.id)))
        assertFalse(live.copy(manualCardReview = false).canRequestCardUse(card.id))
        assertFalse(live.canRequestCardUse(hint.id))
        assertFalse(live.copy(inventory = emptyMap()).canRequestCardUse(card.id))
        assertFalse(live.copy(phase = Phase.WAITING).canRequestCardUse(card.id))
        val saved = ReviewEditorState("redeem", "入场券", "r", "draft", cardId = card.id)
        assertTrue(saved.canSubmit(live))
        assertTrue(saved.copy(answer = "𠮷".repeat(1_000)).canSubmit(live))
        assertFalse(saved.copy(answer = "𠮷".repeat(1_001)).canSubmit(live))
        assertTrue(saved.canEdit(live.copy(phase = Phase.PAUSED)))
        assertFalse(saved.canSubmit(live.copy(phase = Phase.PAUSED)))
        val rejected = saved.copy(status = "rejected", answer = "补充说明", dirty = true)
        assertTrue(rejected.canSubmit(live))
        val unrelatedPending = room.reviews.first().copy(id = "other", kind = "redeem", cardId = card.id, status = "pending")
        assertFalse(rejected.canSubmit(live.copy(reviews = listOf(unrelatedPending))))
        for (verb in listOf("draft", "submit", "delete")) {
            val body = saved.copy(photo = byteArrayOf(1), photoChanged = true).reviewBody(verb)
            assertEquals("redeem", body.getString("kind"))
            assertEquals(verb, body.getString("action"))
            assertEquals("r", body.getString("id"))
            assertEquals(card.id, body.getString("cardId"))
            assertFalse(body.has("photo"))
        }
        val store = ReviewDraftStore(ApplicationProvider.getApplicationContext())
        val session = Session("http://127.0.0.1:1", room.code, "test", live.viewer.id)
        store.save(session, rejected)
        val offline = requireNotNull(store.get(session, "redeem:${card.id}"))
        assertEquals(rejected.id, offline.id)
        assertEquals(card.id, offline.cardId)
        assertEquals(rejected.answer, offline.answer)
        assertFalse(offline.hasPhoto)
    }
}
