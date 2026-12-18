package com.ghosttag.client

import android.Manifest
import android.app.Application
import android.os.SystemClock
import androidx.activity.ComponentActivity
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsOff
import androidx.compose.ui.test.assertIsOn
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.test.core.app.ApplicationProvider
import java.net.ServerSocket
import java.net.InetAddress
import java.net.SocketException
import kotlin.concurrent.thread
import java.util.concurrent.CopyOnWriteArrayList
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
class LiveMapNavigationTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private fun showLocation(room: Room) = mutableStateOf(room).also { current ->
        val state = PlayerState(restoring = false, session = Session(DEFAULT_SERVER, room.code, "test", room.viewer.id),
            roomReceivedAt = SystemClock.elapsedRealtime())
        val model = PlayerModel(ApplicationProvider.getApplicationContext<Application>())
        compose.setContent { PlayerTheme { RoomScreen(state.copy(room = current.value), model, null) {} } }
        compose.onNodeWithText("位置共享").performClick()
    }

    @Test fun independentMapClosesOnBackExitPauseOrNewWindow() {
        val room = liveFixture()
        val current = showLocation(room)
        fun open() {
            compose.onNodeWithText("进入实时地图").performScrollTo().performClick()
            compose.onNodeWithText("实时地图").assertIsDisplayed()
            compose.onNodeWithText("赛况").assertDoesNotExist()
        }
        fun closed() {
            compose.onNodeWithText("实时地图").assertDoesNotExist()
            compose.onNodeWithText("赛况").assertIsDisplayed()
        }
        open()
        compose.onNodeWithContentDescription("返回").performClick()
        closed()
        open()
        compose.onNodeWithText("退出本轮共享").performClick()
        closed()
        open()
        compose.runOnIdle { current.value = room.copy(phase = Phase.PAUSED) }
        closed()
        compose.runOnIdle { current.value = room }
        open()
        compose.runOnIdle { current.value = room.copy(liveWindowId = "second") }
        closed()
        open()
        compose.runOnIdle { current.value = room.copy(locationSharing = room.locationSharing.copy(publicActive = false)) }
        closed()
    }

    @Test fun joinWaitsForRoomAndSendsOnlySelectedHistoryPreference() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        shadowOf(app).grantPermissions(Manifest.permission.ACCESS_COARSE_LOCATION)
        val model = PlayerModel(app)
        val requests = CopyOnWriteArrayList<JSONObject>()
        val server = ServerSocket(0, 8, InetAddress.getByName("127.0.0.1"))
        val worker = thread(isDaemon = true) {
            while (!server.isClosed) {
                val client = try { server.accept() } catch (_: SocketException) { break }
                client.use {
                    it.soTimeout = 3_000
                    val input = it.getInputStream().bufferedReader(Charsets.ISO_8859_1)
                    val path = input.readLine().split(" ")[1]
                    val headers = generateSequence { input.readLine() }.takeWhile(String::isNotEmpty).toList()
                    val size = headers.find { line -> line.startsWith("Content-Length:", true) }
                        ?.substringAfter(':')?.trim()?.toInt() ?: 0
                    val request = ByteArray(size) { input.read().toByte() }.decodeToString()
                    val body = when {
                        path.endsWith("/join") -> JSONObject().put("token", "test").put("playerId", "p")
                        path.endsWith("/consent") -> {
                            requests.add(JSONObject(request))
                            JSONObject().put("ok", true)
                        }
                        else -> liveFixtureJson().put("liveLocationJoined",
                            requests.lastOrNull { r -> r.optString("scope") == "liveJoin" }?.optBoolean("enabled") == true)
                            .put("historyConsent", requests.lastOrNull()?.let { r ->
                                if (r.optString("scope") == "liveHistory") r.getBoolean("enabled") else r.optBoolean("historyConsent")
                            } == true)
                            .put("revision", 12 + requests.size)
                    }.toString().encodeToByteArray()
                    it.getOutputStream().apply {
                        write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: ${body.size}\r\n\r\n".encodeToByteArray())
                        write(body)
                    }
                }
            }
        }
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
            compose.waitUntil(5_000) { compose.waitForIdle(); model.state.value.room != null }
            compose.onNodeWithText("位置共享").performClick()
            compose.onNodeWithText("加入位置共享").performScrollTo().performClick()
            compose.onNodeWithText("确认加入").performClick()
            compose.waitUntil(5_000) { compose.waitForIdle(); model.state.value.room?.liveLocationJoined == true }
            compose.onNodeWithText("实时地图").assertIsDisplayed()
            assertEquals("liveJoin", requests.single().getString("scope"))
            assertEquals("first", requests.single().getString("windowId"))
            assertFalse(requests.single().optBoolean("historyConsent"))
            compose.onNodeWithText("退出本轮共享").performClick()
            compose.onNodeWithText("实时地图").assertDoesNotExist()
            compose.waitUntil(5_000) { compose.waitForIdle(); model.state.value.room?.liveLocationJoined == false }
            assertFalse(requests.last().getBoolean("enabled"))
            assertEquals("first", requests.last().getString("windowId"))
            compose.onNodeWithText("加入位置共享").performScrollTo().performClick()
            compose.onNodeWithText("允许保留本轮", substring = true).performClick()
            compose.onNodeWithText("确认加入").performClick()
            compose.waitUntil(5_000) { compose.waitForIdle(); model.state.value.room?.historyConsent == true }
            assertTrue(requests.last().getBoolean("historyConsent"))
            compose.onNodeWithContentDescription("返回").performClick()
            compose.onNodeWithText("撤回回看授权").performScrollTo().performClick()
            compose.waitUntil(5_000) { compose.waitForIdle(); model.state.value.room?.historyConsent == false }
            assertEquals("liveHistory", requests.last().getString("scope"))
            assertEquals("first", requests.last().getString("windowId"))
            assertFalse(requests.last().getBoolean("enabled"))
            assertFalse(requests.last().has("historyConsent"))
            assertTrue(model.state.value.room?.liveLocationJoined == true)
        } finally {
            compose.runOnIdle { model.setForeground(false) }
            server.close()
            worker.join(3_000)
        }
    }

    @Test fun historyIsOptionalAndNotRememberedAfterCancel() {
        showLocation(liveFixture().copy(liveLocationJoined = false))
        compose.onNodeWithText("仅查看地图").assertDoesNotExist()
        compose.onNodeWithText("加入位置共享").performScrollTo().performClick()
        val checkbox = compose.onNodeWithText("允许保留本轮", substring = true)
        checkbox.assertIsOff().performClick().assertIsOn()
        compose.onNodeWithText("取消").performClick()
        compose.onNodeWithText("加入位置共享").performScrollTo().performClick()
        checkbox.assertIsOff()
        compose.onNodeWithText("确认加入").assertIsDisplayed()
    }

    @Test fun longScheduleDoesNotPushThePrimaryActionOffScreen() {
        val room = liveFixture()
        val minutes = (1..40).toList()
        showLocation(room.copy(liveLocationJoined = false,
            locationSharing = room.locationSharing.copy(scheduleMinutes = minutes)))
        compose.onNodeWithText("加入位置共享").assertIsDisplayed()
        val schedule = compose.onNodeWithText("比赛第 ${minutes.joinToString("、")} 分钟开启")
        schedule.assertDoesNotExist()
        compose.onNodeWithText("查看完整时刻表（40 个时刻）").performClick()
        schedule.assertIsDisplayed()
        compose.onNodeWithText("关闭").performClick()
        schedule.assertDoesNotExist()
    }

    @Test fun allowedExemptViewerCanOpenMapWithoutJoining() {
        showLocation(liveFixture().copy(liveLocationJoined = false, skipShareActive = true, canViewLive = true))
        compose.onNodeWithText("加入位置共享").assertDoesNotExist()
        compose.onNodeWithText("仅查看地图").performScrollTo().performClick()
        compose.onNodeWithText("实时地图").assertIsDisplayed()
        compose.onNodeWithText("退出本轮共享").assertDoesNotExist()
    }
}
