package com.ghosttag.client

import android.location.Location
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

internal fun liveFixtureJson() = JSONObject("""
    {"code":"BJA526","name":"位置测试","status":"active","revision":12,
     "serverNow":"2026-12-12T05:00:00Z","remainingSeconds":2100,"durationMinutes":45,
     "viewer":{"id":"p","nickname":"小路","role":"ghost","active":true},
     "players":[{"id":"q","nickname":"北海","role":"human","active":true}],
     "scores":{},"liveWindowId":"first","liveLocationJoined":true,
     "locationSharing":{"enabled":true,"publicActive":true,"liveTracking":true,
       "publicationMode":"timetable","scheduleMinutes":[10,20],"audienceRule":"reciprocal",
       "nextInSeconds":600,"retainLastPoint":true}}
""")

internal fun liveFixture() = liveFixtureJson().toRoom()

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class LiveLocationTest {
    @Test fun sampleAcknowledgementDistinguishesSkippedAndStoredPoints() {
        val reply = JSONObject().put("ok", true)
        assertTrue(reply.mutationAccepted())
        assertFalse(reply.put("accepted", false).mutationAccepted())
        assertTrue(reply.put("accepted", true).mutationAccepted())
        assertTrue(runCatching { reply.put("ok", false).mutationAccepted() }.isFailure)
    }

    @Test fun liveSamplesMatchTheProtocolAndWindowAtCollection() {
        val location = Location("test")
        val legacy = liveFixture()
        assertNull(legacy.canViewLive)
        assertFalse(location.sample("live", windowId = legacy.publicSampleWindowId()).has("windowId"))
        for (visible in listOf(false, true)) {
            val room = liveFixtureJson().put("canViewLive", visible).toRoom()
            assertEquals(LiveReportMode.PUBLIC, room.liveReportMode())
            val id = room.publicSampleWindowId()
            assertEquals("first", location.sample("live", windowId = id).getString("windowId"))
            assertFalse(location.sample("background", windowId = id).has("windowId"))
            assertFalse(location.sample("penalty", windowId = id).has("windowId"))
            assertNull(room.copy(liveWindowId = null, liveAutoConsent = true).liveReportMode())
        }
    }

    @Test fun timetableCountsDownButDoesNotOpenItself() {
        val live = liveFixture()
        val sharing = live.locationSharing
        assertEquals(PublicationMode.TIMETABLE, sharing.publicationMode)
        assertEquals(listOf(10, 20), sharing.scheduleMinutes)
        assertTrue(sharing.retainLastPoint)
        assertFalse(live.historyConsent)
        assertEquals("由主持人结束本轮", live.liveTiming(10))
        val waiting = live.copy(locationSharing = sharing.copy(publicActive = false))
        assertEquals("距下次共享 09:59", waiting.liveTiming(1_001))
        assertEquals("等待同步下一轮", waiting.liveTiming(600_000))
        assertFalse(waiting.liveRoundOpen(live.serverNow.plusSeconds(601)))
        val legacy = waiting.copy(locationSharing = sharing.copy(publicActive = false,
            nextInSeconds = null, startsAt = live.serverNow.plusSeconds(21)))
        assertEquals("距下次共享 00:20", legacy.liveTiming(1_000))
        val timed = live.copy(locationSharing = sharing.copy(endsAt = live.serverNow.plusSeconds(2)))
        assertEquals("本轮剩余 00:01", timed.liveTiming(1_999))
        assertFalse(timed.liveRoundOpen(live.serverNow.plusSeconds(2)))
    }

    @Test fun viewerProjectionHidesPrivateStaleAndDisconnectedMarkers() {
        val live = liveFixture()
        val now = live.serverNow
        val me = Position("p", "小路", 1.0, 2.0, 8.0, now)
        val room = live.copy(positions = listOf(me, me.copy(playerId = "q"), me.copy(playerId = "gm"),
            me.copy(playerId = "private", mode = "background"), me.copy(playerId = "expired", updatedAt = now.minusSeconds(20))))
        fun ids(r: Room, synced: Boolean = true) = r.liveMapPositions(now, synced, null, null).map { it.playerId }
        assertEquals(listOf("p"), ids(room))
        assertEquals(listOf("p"), ids(room.copy(canViewLive = false)))
        assertEquals(listOf("p", "gm", "q"), ids(room.copy(canViewLive = true)))
        val staleSelf = me.copy(mode = "live", updatedAt = now.minusSeconds(20))
        assertTrue(ids(room.copy(canViewLive = true, positions = listOf(staleSelf, me.copy(playerId = "q")))).isEmpty())
        val all = room.copy(locationSharing = live.locationSharing.copy(audienceRule = "all"), liveLocationJoined = false)
        assertEquals(listOf("gm", "q"), ids(all))
        assertTrue(ids(all.copy(canViewLive = false)).isEmpty())
        assertTrue(ids(all, synced = false).isEmpty())
        assertTrue(ids(all.copy(phase = Phase.PAUSED)).isEmpty())
        assertTrue(ids(all.copy(viewer = room.viewer.copy(active = false))).isEmpty())
        assertTrue(ids(all.copy(locationSharing = all.locationSharing.copy(sharingDisabled = true))).isEmpty())
    }

    @Test fun pauseAndExitDoNotGrantNewSharingModes() {
        val room = liveFixture().copy(liveAutoConsent = true, penaltyLocationConsent = true)
        val paused = room.copy(phase = Phase.PAUSED)
        assertNull(paused.liveReportMode())
        assertTrue(paused.waitForShareResume())
        assertTrue(paused.penaltyLocationConsent)
        assertFalse(paused.liveRoundOpen(paused.serverNow))
        assertNull(room.liveReportMode(windowExitPending = true))
        assertEquals(LiveReportMode.HOST_ONLY, room.copy(liveLocationJoined = false).liveReportMode())
        assertNull(room.copy(liveLocationJoined = false, liveAutoConsent = false).liveReportMode())
    }
}
