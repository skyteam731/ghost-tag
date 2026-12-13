package com.ghosttag.client

import android.graphics.Color as AndroidColor
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.SystemBarStyle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.TextButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.util.Locale

class MainActivity : ComponentActivity() {
    private val model by viewModels<PlayerModel>()
    private var destination by mutableStateOf<RoomDestination?>(null)
    private var inviteCode by mutableStateOf<String?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) readDestination(intent)
        else inviteCode = savedInstanceState.getString("invite_code")
        enableEdgeToEdge(
            statusBarStyle = SystemBarStyle.light(AndroidColor.TRANSPARENT, AndroidColor.TRANSPARENT),
            navigationBarStyle = SystemBarStyle.light(AndroidColor.TRANSPARENT, AndroidColor.TRANSPARENT)
        )
        setContent {
            val state by model.state.collectAsStateWithLifecycle()
            PlayerTheme {
                Box(
                    Modifier.fillMaxSize().background(CanvasWhite).safeDrawingPadding().imePadding(),
                    contentAlignment = Alignment.TopCenter
                ) {
                    Box(Modifier.widthIn(max = 620.dp).fillMaxSize()) {
                        when {
                            state.restoring -> CenteredProgress("正在恢复房间…")
                            state.session != null -> RoomScreen(state, model, destination) { destination = null }
                            state.sessionUnavailable -> StorageRecovery(state, model)
                            else -> JoinScreen(state, model, inviteCode) { inviteCode = null }
                        }
                    }
                }
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        readDestination(intent)
    }

    private fun readDestination(intent: Intent) {
        if (intent.action == Intent.ACTION_VIEW) {
            val uri = intent.data ?: return
            inviteCode = invitationRoom(uri.toString())
            return
        }
        val screen = intent.getStringExtra("destination") ?: return
        destination = RoomDestination(screen, intent.getStringExtra("target"), intent.getStringExtra("roomCode"))
    }

    override fun onSaveInstanceState(outState: Bundle) {
        outState.putString("invite_code", inviteCode)
        super.onSaveInstanceState(outState)
    }

    override fun onStart() {
        super.onStart()
        model.setForeground(true)
    }

    override fun onStop() {
        model.setForeground(false)
        super.onStop()
    }
}

@Composable
private fun JoinScreen(state: PlayerState, model: PlayerModel, inviteCode: String?, onInviteRead: () -> Unit) {
    var host by rememberSaveable { mutableStateOf(state.lastHost.ifBlank { DEFAULT_SERVER }) }
    var showServer by rememberSaveable { mutableStateOf(false) }
    var nickname by rememberSaveable { mutableStateOf("") }
    var code by rememberSaveable { mutableStateOf("") }
    var checked by rememberSaveable { mutableStateOf(false) }
    val focus = LocalFocusManager.current
    val hostValid = runCatching { serverOrigin(host) }.isSuccess
    val codeValid = code.length == 6
    val nicknameValid = nickname.trim().unicodeLength() in 1..24
    val isBusy = state.busy != null
    val join = {
        checked = true
        if (hostValid && codeValid && nicknameValid) {
            focus.clearFocus()
            model.join(host, code, nickname)
        }
    }
    LaunchedEffect(inviteCode) {
        if (inviteCode != null) {
            code = inviteCode
            host = DEFAULT_SERVER
            showServer = false
            onInviteRead()
        }
    }
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 16.dp),
        verticalArrangement = Arrangement.spacedBy(20.dp)
    ) {
        Surface(color = Ink, contentColor = Paper, shape = CardShape, modifier = Modifier.fillMaxWidth()) {
            Row(Modifier.padding(start = 22.dp, end = 10.dp, top = 24.dp, bottom = 24.dp),
                horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("鬼抓人", style = MaterialTheme.typography.headlineLarge)
                    Text("输入主持人给你的房间码", color = BoardMuted, style = MaterialTheme.typography.bodyMedium)
                }
                ChaseMark(Modifier.size(92.dp))
            }
        }
        GameCard {
            Text("加入房间", style = MaterialTheme.typography.titleLarge)
            OutlinedTextField(
                value = code, onValueChange = {
                    val invited = invitationRoom(it)
                    if (invited != null) {
                        host = DEFAULT_SERVER
                        showServer = false
                        code = invited
                    } else if (it.contains("://")) {
                        code = ""
                        checked = true
                    } else {
                        code = it.uppercase(Locale.ROOT).filter { symbol -> symbol in "ABCDEFGHJKLMNPQRSTUVWXYZ23456789" }.take(6)
                    }
                    model.clearFeedback()
                },
                modifier = Modifier.fillMaxWidth(), enabled = !isBusy, singleLine = true,
                label = { Text("房间码或邀请链接") }, placeholder = { Text("输入 6 位房间码，或粘贴链接") }, shape = ButtonShape,
                isError = checked && !codeValid,
                supportingText = if (checked && !codeValid) ({ Text("请输入完整房间码") }) else null,
                textStyle = MaterialTheme.typography.bodyLarge.copy(fontFamily = FontFamily.Monospace,
                    fontWeight = FontWeight.SemiBold, letterSpacing = 2.sp),
                keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Characters, imeAction = ImeAction.Next)
            )
            OutlinedTextField(
                value = nickname, onValueChange = {
                    if (it.unicodeLength() <= 24) nickname = it
                    model.clearFeedback()
                },
                modifier = Modifier.fillMaxWidth(), enabled = !isBusy, singleLine = true,
                label = { Text("昵称") }, shape = ButtonShape,
                isError = checked && !nicknameValid,
                supportingText = if (checked && !nicknameValid) ({ Text("昵称需要 1 至 24 个字符") }) else null,
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Go),
                keyboardActions = KeyboardActions(onGo = { join() })
            )
            Feedback(state.actionError, error = true)
            Spacer(Modifier.height(4.dp))
            PrimaryAction(state.busy ?: "加入房间", join, Modifier.fillMaxWidth(), busy = isBusy)
            if (!BuildConfig.DEBUG && !showServer && host != DEFAULT_SERVER) {
                Text("自定义服务器 · $host", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
            }
            if (BuildConfig.DEBUG || showServer) {
                OutlinedTextField(
                    value = host, onValueChange = { host = it; model.clearFeedback() },
                    modifier = Modifier.fillMaxWidth(), enabled = !isBusy, singleLine = true,
                    label = { Text("服务器地址") }, shape = ButtonShape, isError = checked && !hostValid,
                    supportingText = if (checked && !hostValid) ({ Text("请输入有效的 HTTPS 服务器地址") }) else null,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, imeAction = ImeAction.Done)
                )
                if (host != DEFAULT_SERVER) TextButton(onClick = { host = DEFAULT_SERVER }) { Text("恢复官方服务器") }
            }
            if (!BuildConfig.DEBUG) TextButton(onClick = { showServer = !showServer }, enabled = !isBusy) {
                Text(if (showServer) "收起服务器设置" else "服务器设置")
            }
        }
    }
}

internal const val DEFAULT_SERVER = "https://ghost.insetext.com"
internal val ROOM_CODE = Regex("[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{6}")
private val roomInvitation = Regex(
    """(?:ghosttag://join/?\?room=|https://ghost\.insetext\.com/join\?room=|https://insetext\.com/ghost/?(?:#join=|\?room=))([a-zA-Z2-9]{6})"""
)
internal fun invitationRoom(value: String): String? =
    roomInvitation.matchEntire(value.trim())?.groupValues?.get(1)?.uppercase(Locale.ROOT)?.takeIf(ROOM_CODE::matches)

@Composable
private fun StorageRecovery(state: PlayerState, model: PlayerModel) {
    var discard by rememberSaveable { mutableStateOf(false) }
    Column(Modifier.fillMaxWidth().padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
        Text("恢复房间", style = MaterialTheme.typography.headlineMedium)
        Feedback(state.actionError ?: state.syncProblem, error = true)
        PrimaryAction("重试", model::restoreSession, Modifier.fillMaxWidth(), enabled = state.busy == null)
        SecondaryAction("清除本机身份", { discard = true }, Modifier.fillMaxWidth(), enabled = state.busy == null)
    }
    if (discard) {
        ConfirmDialog("清除本机身份？", "清除后需要重新输入房间码加入。", "清除本机身份", { discard = false }) {
            discard = false
            model.discardSession()
        }
    }
}

@Composable
internal fun ConfirmDialog(title: String, body: String, confirmLabel: String, onDismiss: () -> Unit, onConfirm: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = { Text(body, style = MaterialTheme.typography.bodyLarge) },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
        confirmButton = { TextButton(onClick = onConfirm) { Text(confirmLabel, fontWeight = FontWeight.Bold) } }
    )
}
