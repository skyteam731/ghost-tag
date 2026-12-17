package com.ghosttag.client

import android.app.Application
import android.os.SystemClock
import androidx.activity.ComponentActivity
import androidx.compose.runtime.mutableStateOf
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performScrollTo
import androidx.test.core.app.ApplicationProvider
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "zh-rCN-w320dp-h760dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class MatchPlanNavigationTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    @Test fun previewShowsTiedEventsAndFullPlanReflectsChanges() {
        val room = fixture()
        val task = PlannedTask("路标线索", "观察", "找出路标上重复出现的图形。", 5, 3, 5, null, true)
        val tasks = PlanEvent(PlanKind.TASKS, 12, 120, room.serverNow.plusSeconds(120),
            "第二批题目", "在主会场完成。", 1, listOf(task))
        val location = PlanEvent(PlanKind.LOCATION, 12, 120, tasks.startsAt, "组队位置共享")
        val notice = PlanEvent(PlanKind.NOTICE, 15, 300, room.serverNow.plusSeconds(300), "集合提醒")
        val active = room.copy(planEvents = listOf(tasks, location, notice), nextWave = TaskWave(12, 1, 120))
        val receivedAt = SystemClock.elapsedRealtime()
        val state = mutableStateOf(PlayerState(
            restoring = false, session = Session("https://example.invalid", room.code, "test", room.viewer.id),
            room = active.copy(phase = Phase.WAITING), roomReceivedAt = receivedAt
        ))
        val model = PlayerModel(ApplicationProvider.getApplicationContext<Application>())
        compose.setContent { PlayerTheme { RoomScreen(state.value, model, null) {} } }

        compose.onNodeWithText("近期计划").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("第二批题目").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("组队位置共享").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("开赛后 2 分 0 秒").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("当地时间", substring = true).assertDoesNotExist()
        compose.onNodeWithText("集合提醒").assertDoesNotExist()
        compose.onNodeWithText("下一批", substring = true).assertDoesNotExist()
        compose.runOnIdle {
            state.value = state.value.copy(room = active, roomReceivedAt = SystemClock.elapsedRealtime())
        }
        compose.onNodeWithText("当地时间", substring = true).performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("查看比赛计划").performScrollTo().performClick()
        compose.onNodeWithText("比赛计划").assertIsDisplayed()
        compose.onNodeWithText(task.prompt).assertDoesNotExist()
        compose.onNodeWithText("展开题目预告").performScrollTo().performClick()
        compose.onNodeWithText(task.prompt).performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("题目仅供预告，发布后才能领取。").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("领取并填写凭证").assertDoesNotExist()

        compose.runOnIdle {
            state.value = state.value.copy(room = active.copy(phase = Phase.PAUSED, planEvents = listOf(
                tasks.copy(title = "调整后的题目批次", note = null, details = emptyList()), notice
            )))
        }
        compose.onNodeWithText("第二批题目").assertDoesNotExist()
        compose.onNodeWithText("在主会场完成。").assertDoesNotExist()
        compose.onNodeWithText(task.prompt).assertDoesNotExist()
        compose.onNodeWithText("组队位置共享").assertDoesNotExist()
        compose.onNodeWithText("当地时间", substring = true).assertDoesNotExist()
        compose.onNodeWithText("已暂停 · 恢复后还有 2 分 0 秒").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("调整后的题目批次").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("集合提醒").performScrollTo().assertIsDisplayed()

        compose.runOnIdle {
            state.value = state.value.copy(room = active.copy(planEvents = listOf(tasks.copy(startsAt = room.serverNow))))
        }
        compose.onNodeWithText("已到计划时间，等待同步").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("展开题目预告").assertDoesNotExist()
        compose.runOnIdle { state.value = state.value.copy(room = active.copy(planEvents = emptyList())) }
        compose.onNodeWithText("暂无后续计划。").assertIsDisplayed()
        compose.onNodeWithContentDescription("返回").performClick()
        compose.onNodeWithText("近期计划").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("暂无后续计划。").performScrollTo().assertIsDisplayed()
    }
}
