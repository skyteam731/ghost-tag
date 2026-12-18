package com.ghosttag.client

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role as SemanticsRole
import androidx.compose.ui.unit.dp
import java.time.Duration
import java.time.Instant
import java.util.Locale

internal enum class LiveMapRoute { JOINED, VIEW_ONLY }

internal val LocationSharing.audienceLabel: String
    get() = if (audienceRule == "reciprocal") "参与者互见" else "全场可看"

internal val LocationSharing.recipients: String
    get() = if (audienceRule == "reciprocal") "主持人和有查看权限的参与者" else "主持人和全场玩家"

internal val Room.mayViewLive: Boolean
    get() = canViewLive ?: (locationSharing.audienceRule == "all")

internal fun Room.liveRoundOpen(now: Instant): Boolean =
    phase == Phase.ACTIVE && viewer.active && locationSharing.liveTracking && !locationSharing.sharingDisabled &&
        locationSharing.publicActive && locationSharing.endsAt?.isAfter(now) != false && deadline?.isAfter(now) != false

private fun countdown(milliseconds: Long): String {
    val seconds = (milliseconds.coerceAtLeast(0) + 999L) / 1_000L
    return String.format(Locale.ROOT, "%02d:%02d", seconds / 60, seconds % 60)
}

internal fun Room.liveTiming(elapsed: Long): String {
    val sharing = locationSharing
    if (phase == Phase.SETTLING || phase == Phase.ENDED) return "比赛已结束"
    if (phase == Phase.WAITING) return "等待开赛"
    if (phase == Phase.PAUSED) return "比赛已暂停"
    if (sharing.publicActive) {
        val end = sharing.endsAt ?: if (sharing.publicationMode == PublicationMode.AUTOMATIC) {
            deadline ?: return "共享至比赛结束"
        } else return "由主持人结束本轮"
        val left = Duration.between(serverNow, end).toMillis() - elapsed
        return if (left > 0) "本轮剩余 ${countdown(left)}" else "本轮已结束"
    }
    val next = sharing.nextInSeconds?.times(1_000L)
        ?: sharing.startsAt?.takeIf { it.isAfter(serverNow) }?.let { Duration.between(serverNow, it).toMillis() }
    return when {
        next != null && next > elapsed -> "距下次共享 ${countdown(next - elapsed)}"
        next != null -> "等待同步下一轮"
        sharing.publicationMode == PublicationMode.TIMETABLE -> "暂无下一轮安排"
        else -> "等待主持人开启"
    }
}

@Composable
private fun ScheduleMinutes(minutes: List<Int>) {
    if (minutes.size <= 10) {
        Text("比赛第 ${minutes.joinToString("、")} 分钟开启", style = MaterialTheme.typography.bodyMedium)
        return
    }
    var showAll by rememberSaveable(minutes) { mutableStateOf(false) }
    TextButton(onClick = { showAll = true }) { Text("查看完整时刻表（${minutes.size} 个时刻）") }
    if (showAll) AlertDialog(
        onDismissRequest = { showAll = false },
        title = { Text("位置共享时刻表") },
        text = {
            Text("比赛第 ${minutes.joinToString("、")} 分钟开启", Modifier.verticalScroll(rememberScrollState()),
                style = MaterialTheme.typography.bodyLarge)
        },
        confirmButton = { TextButton(onClick = { showAll = false }) { Text("关闭") } }
    )
}

@Composable
internal fun LiveLocationControls(
    room: Room, elapsed: Long, reporting: Boolean, canChange: Boolean, online: Boolean,
    windowExitPending: Boolean, stopPending: Boolean, onEnable: (LiveLocationConsent) -> Unit, onDisable: (LiveLocationConsent) -> Unit,
    onResume: () -> Unit, onMap: (LiveMapRoute) -> Unit, onHistory: (Boolean) -> Unit
) {
    val sharing = room.locationSharing
    val open = room.liveRoundOpen(room.serverNow.plusMillis(elapsed))
    val mode = room.liveReportMode(windowExitPending).takeUnless { stopPending }
    val joined = open && mode == LiveReportMode.PUBLIC
    GameCard {
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
            Tag(when {
                !online -> "同步中断"
                room.phase == Phase.PAUSED -> "已暂停"
                open -> "共享进行中"
                else -> "尚未开启"
            }, if (open && online) Lime else CanvasWhite)
            Text(sharing.audienceLabel, color = QuietInk, style = MaterialTheme.typography.labelMedium)
        }
        Text(room.liveTiming(elapsed), style = MaterialTheme.typography.headlineMedium)
        if (room.phase in setOf(Phase.PAUSED, Phase.WAITING) && sharing.nextInSeconds != null) {
            val label = if (room.phase == Phase.PAUSED) "恢复后距下次共享" else "开赛后距首次共享"
            Text("$label ${countdown(sharing.nextInSeconds * 1_000L)}", style = MaterialTheme.typography.bodyLarge)
        }
        if (sharing.enabled && sharing.publicationMode == PublicationMode.ROUNDS) {
            Text("每 ${sharing.intervalMinutes} 分钟共享 1 分钟", style = MaterialTheme.typography.bodyMedium)
        } else if (sharing.publicationMode == PublicationMode.TIMETABLE && sharing.scheduleMinutes.isNotEmpty()) {
            ScheduleMinutes(sharing.scheduleMinutes)
        }
        if (room.skipSharePending) Text("下一轮入选时免共享。")
        Text(when {
            stopPending -> "本机已停止发送，等待服务器确认撤回。"
            room.phase == Phase.WAITING -> "比赛开始前，本机不会定位或发送位置。"
            windowExitPending && room.liveWindowId != null -> "本机已停止公开上报，联网后会撤回本轮共享。"
            windowExitPending -> "本机已停止公开上报，旧版房间无法在断线后确认退出。"
            room.skipShareActive -> "本轮免共享，已暂停公开和后台上报。"
            room.phase == Phase.PAUSED -> "暂停期间不发送共享位置。"
            !online -> "等待同步，暂不显示其他玩家位置。"
            mode != null && !reporting -> "本机已暂停上报。"
            joined -> "已加入本轮，约每 5 秒向${sharing.recipients}共享位置。"
            open && !room.liveLocationEligible -> "你未列入本轮共享名单。"
            mode == LiveReportMode.HOST_ONLY -> "约每 30 秒仅向主持人发送位置。"
            open && room.mayViewLive -> "可只查看地图，加入后才会公开你的位置。"
            open -> "加入并成功发送位置后，按本轮规则查看地图。"
            else -> "本机当前未上报位置。"
        }, color = QuietInk, style = MaterialTheme.typography.bodyMedium)
        if (mode != null && !reporting && (joined || mode == LiveReportMode.HOST_ONLY)) {
            SecondaryAction("恢复本机上报", onResume, Modifier.fillMaxWidth(), enabled = canChange && online)
        }
        if (open && joined) {
            PrimaryAction("进入实时地图", { onMap(LiveMapRoute.JOINED) }, Modifier.fillMaxWidth())
            SecondaryAction("退出本轮共享", { onDisable(LiveLocationConsent.JOIN) }, Modifier.fillMaxWidth())
        } else if (open && !stopPending) {
            if (room.liveLocationEligible && !room.skipShareActive && (!windowExitPending || room.liveWindowId == null)) {
                PrimaryAction("加入位置共享", { onEnable(LiveLocationConsent.JOIN) }, Modifier.fillMaxWidth(),
                    enabled = canChange && online)
            }
            if (room.mayViewLive && !windowExitPending) {
                SecondaryAction("仅查看地图", { onMap(LiveMapRoute.VIEW_ONLY) }, Modifier.fillMaxWidth(), enabled = online && canChange)
            }
        }
    }
    if (joined && sharing.retainLastPoint && room.liveWindowId != null) {
        var confirmHistory by rememberSaveable(room.liveWindowId) { mutableStateOf(false) }
        GameCard {
            Text("本轮回看", style = MaterialTheme.typography.titleMedium)
            Text(if (room.historyConsent) "已允许主持人回看本轮最后一个公开点，赛后 24 小时删除。退出本轮会移除该点。"
                else "尚未授权。允许后仅主持人可回看本轮最后一个公开点，赛后 24 小时删除。",
                color = QuietInk, style = MaterialTheme.typography.bodyMedium)
            SecondaryAction(if (room.historyConsent) "撤回回看授权" else "允许本轮回看",
                { if (room.historyConsent) onHistory(false) else confirmHistory = true },
                Modifier.fillMaxWidth(), enabled = canChange && online)
        }
        if (confirmHistory && !room.historyConsent && online) {
            ConfirmDialog("允许本轮回看？", "仅为主持人保留本轮最后一个公开点，赛后 24 小时删除。退出本轮会移除该点。",
                "允许回看", { confirmHistory = false }) {
                confirmHistory = false
                onHistory(true)
            }
        }
    }
    if (room.canAuthorizeLiveAuto() && !stopPending) GameCard {
        Text("自动定位", style = MaterialTheme.typography.titleMedium)
        Text(if (room.liveAutoConsent) "已开启。符合条件时自动加入，退出本轮会保留此设置。"
            else "开启后自动加入符合条件的轮次，其他比赛时间仅向主持人上报。",
            style = MaterialTheme.typography.bodyMedium, color = QuietInk)
        if (room.liveAutoConsent) {
            SecondaryAction(if (room.phase == Phase.WAITING) "取消自动定位授权" else "关闭自动定位",
                { onDisable(LiveLocationConsent.AUTO) }, Modifier.fillMaxWidth(), enabled = canChange)
        } else {
            SecondaryAction(if (room.phase == Phase.WAITING) "授权开赛后自动定位" else "开启自动定位",
                { onEnable(LiveLocationConsent.AUTO) }, Modifier.fillMaxWidth(), enabled = canChange && online)
        }
    }
}

@Composable
internal fun LiveConsentDialog(room: Room, automatic: Boolean, onDismiss: () -> Unit, onConfirm: (Boolean) -> Unit) {
    val sharing = room.locationSharing
    val offerHistory = !automatic && sharing.retainLastPoint && room.liveWindowId != null
    var keepPoint by rememberSaveable(room.liveWindowId, offerHistory) { mutableStateOf(false) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (automatic) "开启自动定位？" else "加入位置共享？") },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                if (automatic) Text("开赛后自动加入符合条件的轮次，其他比赛时间约每 30 秒仅向主持人发送位置。")
                Text("共享期间约每 5 秒向${sharing.recipients}发送位置。锁屏后仍可继续，随时可停止。")
                if (offerHistory) {
                    Row(Modifier.fillMaxWidth().toggleable(keepPoint, role = SemanticsRole.Checkbox,
                        onValueChange = { keepPoint = it }).padding(vertical = 8.dp), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        Checkbox(checked = keepPoint, onCheckedChange = null)
                        Text("允许保留本轮最后一个公开点，仅供主持人回看，赛后 24 小时删除（可选）")
                    }
                } else if (automatic && sharing.retainLastPoint) Text("自动加入不会授权保留历史位置。")
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
        confirmButton = { TextButton(onClick = { onConfirm(offerHistory && keepPoint) }) {
            Text(if (automatic) "开启自动定位" else "确认加入")
        } }
    )
}

internal fun Room.liveMapPositions(now: Instant, synced: Boolean, own: Position?, local: Position?): List<Position> {
    if (!liveRoundOpen(now)) return emptyList()
    val cutoff = now.minusSeconds(20)
    val joined = liveReportMode() == LiveReportMode.PUBLIC
    // Never extend reciprocal access with a local fix or a pending upload.
    val ownExpired = locationSharing.audienceRule == "reciprocal" && !skipShareActive &&
        positions.any { it.playerId == viewer.id && it.mode == "live" && it.updatedAt?.isAfter(cutoff) != true }
    val live = positions.filter {
        synced && it.mode != "background" && it.updatedAt?.isAfter(cutoff) == true &&
            (if (it.playerId == viewer.id) joined else mayViewLive && !ownExpired)
    }
    val self = listOfNotNull(
        local?.takeIf { it.playerId == viewer.id },
        own?.takeIf { joined && it.playerId == viewer.id && it.updatedAt?.isAfter(cutoff) == true },
        live.firstOrNull { it.playerId == viewer.id }
    ).maxByOrNull { it.updatedAt ?: Instant.MIN }?.copy(nickname = viewer.nickname)
    return listOfNotNull(self) + live.filterNot { it.playerId == viewer.id }
        .distinctBy { it.playerId }.sortedWith(compareBy<Position> { roleAt(it) != Role.GM }.thenBy { it.nickname })
}

@Composable
internal fun LiveMapScreen(
    room: Room, state: PlayerState, model: PlayerModel, delivery: LocationDelivery, elapsed: Long,
    positions: List<Position>, onBack: () -> Unit, onExit: () -> Unit, onLocate: () -> Unit, onResume: (() -> Unit)?,
    onOpenMap: (Position, String) -> Unit
) {
    BackHandler(onBack = onBack)
    val joined = room.liveReportMode() == LiveReportMode.PUBLIC
    Column {
        DetailHeader("实时地图", onBack)
        LocationQuickStatus(room, model)
        LazyColumn(Modifier.weight(1f).fillMaxWidth(), contentPadding = ContentPadding, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item {
                Text("${room.liveTiming(elapsed)} · ${if (joined) "已加入" else "仅查看"}", style = MaterialTheme.typography.titleMedium)
                if (state.syncProblem != null) {
                    Feedback("同步中断，已隐藏其他人的位置。", error = true)
                    SecondaryAction("重新同步", model::refresh, Modifier.fillMaxWidth())
                } else if (!room.mayViewLive) {
                    Text("正在等待查看权限，暂不显示其他人的位置。", color = QuietInk)
                }
                Feedback(state.actionError, error = true)
                if (joined) Feedback(delivery.issue?.label, error = true)
            }
            if (positions.isEmpty()) item { EmptyText("正在等待本轮有效位置…") }
            else item { LivePositionsMap(room, positions) }
            if (onResume != null) item { PrimaryAction("恢复本机上报", onResume, Modifier.fillMaxWidth()) }
            item {
                SecondaryAction(if (state.mapLocating) "正在定位…" else "仅在本机定位我",
                    onLocate, Modifier.fillMaxWidth(), enabled = !state.mapLocating)
            }
            items(positions, key = Position::playerId) { position ->
                val name = if (position.playerId == room.viewer.id) "${position.nickname}（我）" else position.nickname
                GameCard {
                    Text("$name · ${room.roleAt(position).label}", style = MaterialTheme.typography.titleMedium)
                    position.updatedAt?.let {
                        Text("更新于 ${LiveSampleTime.format(it)} · 约 ${position.accuracy.toInt()} 米精度", color = QuietInk)
                    }
                    SecondaryAction("在高德地图查看", { onOpenMap(position, name) }, Modifier.fillMaxWidth())
                }
            }
        }
        if (joined) Column(Modifier.padding(horizontal = 16.dp, vertical = 8.dp)) {
            if (room.liveAutoConsent) Text("退出后保留自动定位，仅向主持人上报。", color = QuietInk,
                style = MaterialTheme.typography.bodyMedium)
            SecondaryAction("退出本轮共享", onExit, Modifier.fillMaxWidth())
        }
    }
}
