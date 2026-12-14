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

}
