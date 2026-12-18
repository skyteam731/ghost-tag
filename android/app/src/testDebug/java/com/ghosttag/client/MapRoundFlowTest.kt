package com.ghosttag.client

import android.Manifest
import android.app.Application
import android.os.SystemClock
import androidx.activity.ComponentActivity
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.test.core.app.ApplicationProvider
import java.net.InetAddress
import java.net.ServerSocket
import java.net.SocketException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.concurrent.thread
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "zh-rCN-w360dp-h760dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class MapRoundFlowTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()
    private val app: Application get() = ApplicationProvider.getApplicationContext()

    private fun session(room: Room) = Session(DEFAULT_SERVER, room.code, "test", room.viewer.id)

    private fun showLocation(room: Room) = mutableStateOf(room).also { current ->
        val state = PlayerState(restoring = false, session = session(room),
            roomReceivedAt = SystemClock.elapsedRealtime())
        val model = PlayerModel(app)
        compose.setContent { PlayerTheme { RoomScreen(state.copy(room = current.value), model, null) {} } }
        compose.onNodeWithText("位置共享").performClick()
    }

    @Test fun backHidesMapAndLeavesExistingRoundJoined() {
        val room = liveFixture()
        showLocation(room)
        compose.onNodeWithText("进入实时地图").performScrollTo().performClick()
        compose.onNodeWithText("实时地图").assertIsDisplayed()
        compose.onNodeWithContentDescription("返回").performClick()
        compose.onNodeWithText("实时地图").assertDoesNotExist()
        compose.onNodeWithText("退出本轮共享").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("进入实时地图").performScrollTo().performClick()
        compose.onNodeWithText("实时地图").assertIsDisplayed()
        compose.runOnIdle { compose.activity.onBackPressedDispatcher.onBackPressed() }
        compose.onNodeWithText("实时地图").assertDoesNotExist()
        compose.onNodeWithText("退出本轮共享").performScrollTo().assertIsDisplayed()
        assertFalse(LocationReports.state.value.windowExitPending(room.liveWindowId))
        assertFalse(LocationReports.state.value.sharingStopPending)
    }

    @Test fun losingViewOnlyPermissionClosesMap() {
        val room = liveFixture().copy(liveLocationJoined = false, skipShareActive = true, canViewLive = true)
        val current = showLocation(room)
        compose.onNodeWithText("仅查看地图").performScrollTo().performClick()
        compose.onNodeWithText("实时地图").assertIsDisplayed()
        compose.runOnIdle { current.value = room.copy(skipShareActive = false, canViewLive = false) }
        compose.onNodeWithText("实时地图").assertDoesNotExist()
        compose.onNodeWithText("加入位置共享").performScrollTo().assertIsDisplayed()
    }

    @Test fun pendingRevocationClosesMapAndDoesNotOfferJoinedActions() {
        val room = liveFixture().copy(liveAutoConsent = true)
        val session = session(room)
        showLocation(room)
        try {
            compose.onNodeWithText("进入实时地图").performScrollTo().performClick()
            compose.onNodeWithText("实时地图").assertIsDisplayed()
            // Simulate a local withdrawal when the server still has an older joined snapshot.
            compose.runOnIdle {
                LocationReports.queueStop(app, session, setOf(LiveLocationConsent.STOP.wireValue))
            }
            compose.onNodeWithText("实时地图").assertDoesNotExist()
            compose.onNodeWithText("本机已停止，联网后自动撤回").assertIsDisplayed()
            compose.onNodeWithText("进入实时地图").assertDoesNotExist()
            compose.onNodeWithText("退出本轮共享").assertDoesNotExist()
            compose.onNodeWithText("恢复本机上报").assertDoesNotExist()
        } finally {
            compose.runOnIdle { LocationReports.clear(app, session) }
        }
    }

    @Test fun offlineWindowExitCannotBlockAutomaticJoiningInLaterRound() {
        val room = liveFixture().copy(liveAutoConsent = true, canViewLive = false)
        val session = session(room)
        try {
            LocationReports.queueStop(app, session, setOf(windowExitScope(room.liveWindowId)))
            assertTrue(LocationReports.state.value.windowExitPending("first"))
            assertNull(room.liveReportMode(LocationReports.state.value.windowExitPending("first")))

            val paused = room.copy(phase = Phase.PAUSED, liveLocationJoined = false, liveWindowId = null,
                locationSharing = room.locationSharing.copy(publicActive = false))
            LocationReports.reconcileStops(app, session, paused)
            assertFalse(LocationReports.state.value.windowExitPending("first"))
            assertNull(paused.liveReportMode())
            assertTrue(paused.waitForShareResume())

            val resumed = paused.copy(phase = Phase.ACTIVE)
            assertEquals(LiveReportMode.HOST_ONLY, resumed.liveReportMode())
            val nextRound = room.copy(liveWindowId = "second")
            LocationReports.reconcileStops(app, session, nextRound)
            assertFalse(LocationReports.state.value.windowExitPending("second"))
            assertEquals(LiveReportMode.PUBLIC, nextRound.liveReportMode())
            assertEquals("second", nextRound.publicSampleWindowId())
        } finally {
            LocationReports.clear(app, session)
        }
    }

    @Test fun acknowledgedRevocationRemainsBlockedUntilClosedRoomAndSurvivesReload() {
        shadowOf(app).grantPermissions(Manifest.permission.ACCESS_COARSE_LOCATION)
        val model = PlayerModel(app)
        val stopRequests = CopyOnWriteArrayList<Pair<String, JSONObject>>()
        val acceptStop = AtomicBoolean(false)
        val stopAccepted = AtomicBoolean(false)
        val closed = AtomicBoolean(false)
        val server = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val worker = thread(isDaemon = true) {
            while (!server.isClosed) {
                val client = try { server.accept() } catch (_: SocketException) { break }
                client.use {
                    it.soTimeout = 3_000
                    val input = it.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                    val path = input.readLine().split(" ")[1]
                    val headers = generateSequence { input.readLine() }.takeWhile(String::isNotEmpty).toList()
                    fun header(name: String) = headers.firstOrNull { line -> line.startsWith("$name:", true) }
                        ?.substringAfter(':')?.trim()
                    val size = header("Content-Length")?.toInt() ?: 0
                    val request = ByteArray(size) { input.read().toByte() }.decodeToString()
                    var status = "200 OK"
                    val reply = when {
                        path.endsWith("/join") -> JSONObject().put("token", "test").put("playerId", "p")
                        path.endsWith("/consent") -> {
                            stopRequests.add((header("Idempotency-Key") ?: "") to JSONObject(request))
                            if (acceptStop.get()) {
                                stopAccepted.set(true)
                                JSONObject().put("ok", true)
                            } else {
                                status = "503 Service Unavailable"
                                JSONObject().put("ok", false)
                            }
                        }
                        else -> liveFixtureJson().put("liveLocationJoined", !closed.get())
                            .put("liveAutoConsent", !closed.get())
                            .put("revision", if (closed.get()) 14 else if (stopAccepted.get()) 13 else 12)
                    }
                    val body = reply.toString().encodeToByteArray()
                    it.getOutputStream().apply {
                        write("HTTP/1.1 $status\r\nConnection: close\r\nContent-Length: ${body.size}\r\n\r\n".encodeToByteArray())
                        write(body)
                    }
                }
            }
        }
        val scope = LiveLocationConsent.STOP.wireValue
        try {
            compose.setContent {
                val state = model.state.collectAsState().value
                PlayerTheme { if (state.room != null) RoomScreen(state, model, null) {} }
            }
            compose.waitUntil(5_000) { compose.waitForIdle(); !model.state.value.restoring }
            compose.runOnIdle {
                model.setForeground(true)
                model.join("http://127.0.0.1:${server.localPort}", "BJA526", "小路")
            }
            compose.waitUntil(5_000) { compose.waitForIdle(); model.state.value.room?.liveLocationJoined == true }
            val joinedSession = requireNotNull(model.state.value.session)
            compose.onNodeWithText("位置共享").performClick()
            compose.onNodeWithText("进入实时地图").performScrollTo().performClick()
            compose.onNodeWithText("撤回全部共享").performClick()
            compose.waitUntil(5_000) { compose.waitForIdle(); stopRequests.isNotEmpty() && !LocationReports.state.value.stopping }
            assertTrue(LocationReports.state.value.sharingStopPending)
            assertFalse(scope in LocationReports.state.value.acceptedStops)
            compose.onNodeWithText("实时地图").assertDoesNotExist()

            acceptStop.set(true)
            compose.onNodeWithText("重试撤回").performClick()
            compose.waitUntil(5_000) { compose.waitForIdle(); scope in LocationReports.state.value.acceptedStops &&
                model.state.value.room?.revision == 13L }
            fun assertRevocationBlocked() {
                assertTrue(model.state.value.room?.liveLocationJoined == true)
                assertTrue(LocationReports.state.value.sharingStopPending)
                assertTrue(LocationReports.isStopped(app, joinedSession, LocationSharingService.LIVE_REPORTING))
                compose.onNodeWithText("实时地图").assertDoesNotExist()
                compose.onNodeWithText("进入实时地图").assertDoesNotExist()
                compose.onNodeWithText("恢复本机上报").assertDoesNotExist()
                compose.onNodeWithText("加入位置共享").assertDoesNotExist()
            }
            assertRevocationBlocked()

            // Reload the queue from preferences with no in-memory HTTP acknowledgement.
            val attemptsBeforeReload = stopRequests.size
            compose.runOnIdle {
                LocationReports.load(app, joinedSession)
                assertTrue(LocationReports.state.value.sharingStopPending)
                assertFalse(scope in LocationReports.state.value.acceptedStops)
                model.refresh()
            }
            compose.waitUntil(5_000) { compose.waitForIdle(); stopRequests.size > attemptsBeforeReload &&
                scope in LocationReports.state.value.acceptedStops }
            assertRevocationBlocked()
            assertTrue(stopRequests.first().first.isNotEmpty())
            assertTrue(stopRequests.all { it.first == stopRequests.first().first &&
                it.second.getString("scope") == scope && !it.second.getBoolean("enabled") })

            closed.set(true)
            compose.runOnIdle { model.refresh() }
            compose.waitUntil(5_000) { compose.waitForIdle(); model.state.value.room?.revision == 14L &&
                !LocationReports.state.value.sharingStopPending }
            assertFalse(LocationReports.isStopped(app, joinedSession, LocationSharingService.LIVE_REPORTING))
            compose.onNodeWithText("实时地图").assertDoesNotExist()
            compose.onNodeWithText("重试撤回").assertDoesNotExist()
            compose.onNodeWithText("加入位置共享").performScrollTo().assertIsDisplayed()
        } finally {
            compose.runOnIdle {
                model.setForeground(false)
                model.state.value.session?.let { LocationReports.clear(app, it) }
            }
            server.close()
            worker.join(3_000)
        }
    }
}
