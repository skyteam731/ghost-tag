package com.ghosttag.client

import java.time.Instant
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class MatchPlanTest {
    @Test fun decodesPublicFieldsAndGroupsEventsSharingAMinute() {
        val room = liveFixtureJson().put("planEvents", JSONArray("""
            [
              {"kind":"notice","minute":12,"inSeconds":120,"title":"合影提醒","note":"到指定集合点"},
              {"kind":"tasks","minute":0,"inSeconds":0,"taskCount":2,"startsAt":"2026-12-12T05:10:00.100Z",
               "title":"第一批题目","details":[{"title":"观察站牌","category":"观察","prompt":"描述站牌排版",
                "points":5,"estimatedMinutes":4,"durationMinutes":8,"rewardCardTitle":"观察卡","teamOnce":true}]},
              {"kind":"location","minute":0,"inSeconds":0},
              {"kind":"future-type","minute":0,"inSeconds":0}
            ]
        """.trimIndent())).toRoom()

        assertEquals(listOf(0, 12), room.matchPlanGroups().keys.toList())
        val (tasks, location) = room.matchPlanGroups().getValue(0)
        assertEquals(PlanKind.LOCATION, location.kind)
        assertEquals(2, tasks.taskCount)
        assertEquals("第一批题目", tasks.title)
        assertEquals(Instant.parse("2026-12-12T05:10:00.100Z"), tasks.startsAt)
        assertEquals(PlannedTask("观察站牌", "观察", "描述站牌排版", 5, 4, 8, "观察卡", true), tasks.details.single())
        assertEquals("到指定集合点", room.matchPlanGroups().getValue(12).single().note)
    }

    @Test fun emptyPlanOverridesLegacyWaveAndOnlyOldSnapshotsUseIt() {
        val legacyJson = liveFixtureJson().put("nextWave", JSONObject("""{"minute":12,"count":4,"inSeconds":102}"""))
        val legacy = legacyJson.toRoom()
        assertNull(legacy.planEvents)
        assertFalse(legacy.canShowMatchPlan())
        assertTrue(legacy.nextWaveText(0)?.contains("下一批 4 项任务") == true)
        assertEquals(102_000L, legacy.nextPlanRefreshDelayMillis(0))

        val cleared = legacyJson.put("planEvents", JSONArray()).toRoom()
        assertEquals(emptyList<PlanEvent>(), cleared.planEvents)
        assertTrue(cleared.canShowMatchPlan())
        assertNull(cleared.nextWaveText(0))
        assertNull(cleared.nextPlanRefreshDelayMillis(0))
    }

    @Test fun scheduledTimesFreezeOutsideActivePlayAndDueEventsWaitForSnapshot() {
        val room = fixture()
        val event = PlanEvent(PlanKind.TASKS, 12, 61, room.serverNow.plusMillis(60_100))
        val active = room.copy(planEvents = listOf(event))
        assertEquals("还有 0 分 1 秒", active.planTimingText(event, 60_000))
        assertEquals(event.startsAt, active.estimatedPlanStart(event))
        assertEquals(100L, active.nextPlanRefreshDelayMillis(60_000))
        assertEquals("已到计划时间，等待同步", active.planTimingText(event, 60_100))
        assertEquals(5_000L, active.copy(serverNow = event.startsAt!!).nextPlanRefreshDelayMillis(0))

        val waiting = active.copy(phase = Phase.WAITING)
        assertEquals("开赛后 1 分 1 秒", waiting.planTimingText(event, 300_000))
        assertNull(waiting.estimatedPlanStart(event))
        assertNull(waiting.nextPlanRefreshDelayMillis(0))
        val paused = active.copy(phase = Phase.PAUSED)
        assertEquals("已暂停 · 恢复后还有 1 分 1 秒", paused.planTimingText(event, 300_000))
        assertNull(paused.estimatedPlanStart(event))
        assertNull(paused.nextPlanRefreshDelayMillis(0))
        val resumed = active.copy(serverNow = room.serverNow.plusSeconds(300))
        val moved = event.copy(startsAt = resumed.serverNow.plusSeconds(60))
        assertEquals("还有 1 分 0 秒", resumed.planTimingText(moved, 0))
        assertFalse(active.copy(phase = Phase.SETTLING).canShowMatchPlan())
        assertFalse(active.copy(phase = Phase.ENDED).canShowMatchPlan())
        assertFalse(active.copy(viewer = room.viewer.copy(active = false)).canShowMatchPlan())
    }
}
