package com.ghosttag.client

import android.app.Application
import android.os.SystemClock
import androidx.activity.ComponentActivity
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsSelected
import androidx.compose.ui.test.assertIsNotEnabled
import androidx.compose.ui.test.junit4.createAndroidComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performScrollTo
import androidx.test.core.app.ApplicationProvider
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "zh-rCN-w360dp-h760dp-mdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PlayerNavigationTest {
    @get:Rule val compose = createAndroidComposeRule<ComponentActivity>()

    private fun showRoom(editor: ReviewEditorState? = null, room: Room = fixture()) {
        val state = PlayerState(restoring = false, room = room,
            session = Session(DEFAULT_SERVER, room.code, "test", room.viewer.id),
            editor = editor, roomReceivedAt = SystemClock.elapsedRealtime())
        val model = PlayerModel(ApplicationProvider.getApplicationContext<Application>())
        compose.setContent {
            PlayerTheme { Box(Modifier.fillMaxSize()) { RoomScreen(state, model, null) {} } }
        }
        compose.waitForIdle()
    }

    @Test fun purchasingAnEffectCardDoesNotActivateIt() {
        val room = fixture()
        val card = MarketCard("c1", "原地滞留", "", 5, "available", "stay3")
        val teammate = room.viewer.copy(id = "t", nickname = "同队玩家")
        showRoom(room = room.copy(cards = listOf(card), inventory = mapOf("c1" to 1), players = room.players + teammate))
        compose.onNodeWithText("卡片").performClick()
        compose.onNodeWithText("购买卡片").performScrollTo().performClick()
        compose.onNodeWithText("确认购买").assertIsDisplayed()
        compose.onNodeWithText("选择目标玩家").assertDoesNotExist()
        compose.onNodeWithText("取消").performClick()
        compose.onNodeWithText("我的卡包").performClick()
        compose.onNodeWithText("使用卡片").performScrollTo().performClick()
        compose.onNodeWithText("同队玩家").assertDoesNotExist()
        compose.onNodeWithText("确认使用").assertIsNotEnabled()
        compose.onNodeWithText("北海").performClick()
        compose.onNodeWithText("确认使用").assertIsDisplayed()
    }

    @Test fun heldPlainCardsOfferManualUseInTheInventoryDuringPause() {
        val room = fixture()
        val card = MarketCard("c1", "城市观察券", "", 0, "blocked")
        showRoom(room = room.copy(phase = Phase.PAUSED, manualCardReview = true,
            cards = listOf(card), inventory = mapOf(card.id to 1)))
        compose.onNodeWithText("卡片").performClick()
        compose.onNodeWithText("申请使用").assertDoesNotExist()
        compose.onNodeWithText("我的卡包").performClick()
        compose.onNodeWithText("申请使用").performScrollTo().assertIsDisplayed()
    }

    @Test fun taskCardsShowCardRewardsAndLetPlayersChooseWhichHintCardToSpend() {
        val room = fixture()
        val reward = MarketCard("reward", "观察员纪念卡", "", 0, "blocked")
        val hintA = MarketCard("hint-a", "线索卡 A", "", 0, "available", "taskHint")
        val hintB = hintA.copy(id = "hint-b", title = "线索卡 B")
        val task = room.tasks.first().copy(claimed = true, rewardCardId = reward.id, hintAvailable = true)
        showRoom(room = room.copy(tasks = listOf(task), cards = listOf(reward, hintA, hintB),
            inventory = mapOf(hintA.id to 1, hintB.id to 1)))
        compose.onNodeWithText("任务").performClick()
        compose.onNodeWithText("卡片 · 观察员纪念卡").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("使用提示卡").performScrollTo().performClick()
        compose.onNodeWithText("选择提示卡").assertIsDisplayed()
        compose.onNodeWithText(hintA.title).assertIsDisplayed()
        compose.onNodeWithText(hintB.title).performClick()
        compose.onNodeWithText("消耗 1 张「${hintB.title}」", substring = true).assertIsDisplayed()
    }

    @Test fun expiredPendingTaskDisplaysTheSubmittedAnswerAsReadOnly() {
        val room = fixture()
        val task = room.tasks[1].copy(expired = true)
        val pending = room.reviews.first().copy(status = "pending", answer = "已送审的凭证")
        showRoom(editor = pending.editor().copy(answer = "尚未送审的改动", dirty = true),
            room = room.copy(tasks = listOf(task), reviews = listOf(pending)))
        compose.onNodeWithText("任务已截止。凭证已送审，等待主持人审核。").assertIsDisplayed()
        compose.onNodeWithText("已送审的凭证").performScrollTo().assertIsDisplayed()
        compose.onNodeWithText("尚未送审的改动").assertDoesNotExist()
        compose.onNodeWithText("保存修改并送审").assertDoesNotExist()
        compose.onNodeWithText("撤回审核并同步草稿").assertDoesNotExist()
    }

}
