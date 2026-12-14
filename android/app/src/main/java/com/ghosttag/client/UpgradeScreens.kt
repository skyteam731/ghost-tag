package com.ghosttag.client

import android.Manifest
import android.app.NotificationManager
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlinx.coroutines.delay

internal val MatchTime = DateTimeFormatter.ofPattern("M 月 d 日 HH:mm", Locale.SIMPLIFIED_CHINESE)
    .withZone(ZoneId.systemDefault())
private val LiveSampleTime = DateTimeFormatter.ofPattern("HH:mm:ss", Locale.SIMPLIFIED_CHINESE)
    .withZone(ZoneId.systemDefault())

@Composable
internal fun CardsTab(modifier: Modifier, room: Room, state: PlayerState, model: PlayerModel, targetId: String?) {
    var showInventory by rememberSaveable(room.code) { mutableStateOf(false) }
    var confirmId by rememberSaveable(room.code, showInventory) { mutableStateOf<String?>(null) }
    var targetPlayerId by rememberSaveable(room.code, confirmId) { mutableStateOf<String?>(null) }
    val canBuy = room.viewerCanPlay() && state.busy == null && state.syncProblem == null
    val entries = room.cards.filter { !showInventory || (room.inventory[it.id] ?: 0) > 0 }
        .sortedByDescending { it.id == targetId }
    LazyColumn(modifier.fillMaxWidth(), contentPadding = ContentPadding, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                SectionTitle("卡片")
                Text("个人积分 · ${room.viewer.score} 分", style = MaterialTheme.typography.bodyLarge)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilterChip(selected = !showInventory, onClick = { showInventory = false }, label = { Text("商店") })
                    FilterChip(selected = showInventory, onClick = { showInventory = true }, label = { Text("我的卡包") })
                }
            }
        }
        item { CommonFeedback(state) }
        if (room.skipSharePending || room.skipShareActive) item {
            GameCard {
                SectionTitle("公开共享状态")
                Text(if (room.skipShareActive) "跳过共享卡正在生效：本轮公开位置共享已暂停，后台位置上报也已暂停。独立区域授权不受影响。"
                    else "跳过共享卡已排队，将跳过下一轮入选的整轮公开共享。")
            }
        }
        room.stayUntil?.takeIf { it.isAfter(room.serverNow) }?.let { until -> item {
            GameCard {
                SectionTitle("停留限制")
                Text("你暂时不能领取或送审任务，限制至 ${MatchTime.format(until)}。仍可移动，也可继续保存草稿。")
            }
        } }
        if (entries.isEmpty()) item { EmptyText(if (showInventory) "卡包里暂时没有卡片。" else "主持人还没有上架卡片。") }
        items(entries, key = MarketCard::id) { card ->
            val quantity = room.inventory[card.id] ?: 0
            val applications = room.reviews.filter { it.kind == "purchase" && it.cardId == card.id && it.status != "draft" }
            val pending = applications.firstOrNull { it.status == "pending" }
            val affordable = room.viewer.score >= card.price
            GameCard {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.Top, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Text(card.title, modifier = Modifier.weight(1f), style = MaterialTheme.typography.titleMedium)
                    if (showInventory) Tag("持有 $quantity 张") else Tag(
                        card.status.cardStatusLabel(),
                        if (card.status == "blocked") CanvasWhite else if (card.status == "waitlist") GhostPaper else LimePaper,
                        if (card.status == "waitlist") GhostInk else QuietInk
                    )
                }
                if (card.description.isNotBlank()) Text(card.description, style = MaterialTheme.typography.bodyLarge)
                if (card.isTaskHint) Text("比赛进行中，可在已领取且带提示的任务中消耗 1 张，解锁该任务提示。",
                    color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                if (showInventory && quantity > 0 && card.effect in setOf("skipShare", "bonus3", "stay3")) {
                    val effectText = when (card.effect) {
                        "skipShare" -> "使用后跳过下一轮入选的整轮公开共享。"
                        "bonus3" -> "仅作奖励发放，使用后个人与本队各增加 3 分。"
                        else -> "选择一名对手；对方 3 分钟内不能领取或送审任务，但仍可移动和保存草稿。"
                    }
                    Text(effectText, color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    val queued = card.effect == "skipShare" && (room.skipSharePending || room.skipShareActive)
                    val noTarget = card.effect == "stay3" && room.players.none { it.isOpponentOf(room.viewer) }
                    PrimaryAction(if (queued) "免共享已生效" else if (noTarget) "暂无在场对手" else "使用卡片",
                        { confirmId = card.id }, Modifier.fillMaxWidth(), enabled = canBuy && !queued && !noTarget)
                }
                if (!showInventory) {
                    Text("${card.price} 分" + if (quantity > 0) " · 已持有 $quantity 张" else "",
                        color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    if (card.status in setOf("available", "waitlist") && pending == null) {
                        val label = when {
                            room.phase != Phase.ACTIVE -> "比赛进行中开放购买"
                            !affordable -> "积分不足"
                            card.status == "waitlist" -> "申请购买"
                            else -> "购买卡片"
                        }
                        PrimaryAction(label, { confirmId = card.id }, Modifier.fillMaxWidth(), enabled = canBuy && affordable)
                    }
                    if (pending != null) {
                        Text("已申请，等待主持人审核。通过时按当时的卡价扣分。", style = MaterialTheme.typography.bodyMedium)
                    }
                    applications.sortedByDescending { it.status == "pending" }.forEach { application ->
                        TextButton(onClick = { model.openReview(application) }) {
                            Text("购买记录 · ${application.status.reviewStatusLabel()}")
                        }
                    }
                }
            }
        }
    }
    room.cards.firstOrNull { showInventory && it.id == confirmId && it.effect in setOf("skipShare", "bonus3", "stay3") }?.let { card ->
        val target = room.players.firstOrNull { it.id == targetPlayerId && it.isOpponentOf(room.viewer) }
        val body = when (card.effect) {
            "skipShare" -> "确认消耗 1 张卡，将跳过下一轮入选的整轮公开共享。"
            "bonus3" -> "确认消耗 1 张卡并获得 3 分。"
            else -> if (target == null) "确认消耗 1 张卡。请选择一名在场对手；对方 3 分钟内不能领取或送审任务，但仍可移动和保存草稿。" else
                "确认对 ${target.nickname} 使用停留卡？对方 3 分钟内不能领取或送审任务，但仍可移动和保存草稿。"
        }
        if (card.effect != "stay3") {
            ConfirmDialog("使用「${card.title}」？", body, "确认使用", { confirmId = null }) {
                confirmId = null
                model.activateCard(card)
            }
        } else {
            androidx.compose.material3.AlertDialog(
                onDismissRequest = { confirmId = null; targetPlayerId = null },
                title = { Text("选择目标玩家") },
                text = { Column(Modifier.verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Text("对方 3 分钟内不能领取或送审任务，可移动并保存草稿。")
                    room.players.filter { it.isOpponentOf(room.viewer) }.forEach { player ->
                        FilterChip(selected = targetPlayerId == player.id, onClick = { targetPlayerId = player.id },
                            label = { Text(player.nickname) })
                    }
                } },
                confirmButton = { androidx.compose.material3.TextButton(onClick = {
                    val selected = room.players.firstOrNull { it.id == targetPlayerId && it.isOpponentOf(room.viewer) }
                    if (selected != null) { confirmId = null; targetPlayerId = null; model.activateCard(card, selected.id) }
                }, enabled = target != null) { Text("确认使用") } },
                dismissButton = { androidx.compose.material3.TextButton(onClick = { confirmId = null; targetPlayerId = null }) { Text("取消") } }
            )
        }
    }
    room.cards.firstOrNull { !showInventory && it.id == confirmId }?.let { card ->
        val waitlist = card.status == "waitlist"
        val details = when {
            waitlist -> "当前价格 ${card.price} 分。主持人通过时按当时的卡价扣除个人积分，本队总分随实际扣分调整。"
            card.price == 0 -> "这张卡免费，确认后将加入卡包。"
            else -> "购买将扣除 ${card.price} 点个人积分，本队总分也会相应减少。"
        }
        ConfirmDialog(if (waitlist) "申请购买？" else "购买这张卡片？", details,
            if (waitlist) "提交申请" else "确认购买", { confirmId = null }) {
            confirmId = null
            model.buyCard(card)
        }
    }
}

internal fun Player.isOpponentOf(owner: Player) = active && id != owner.id &&
    ((role == Role.HUMAN && owner.role == Role.GHOST) || (role == Role.GHOST && owner.role == Role.HUMAN))

internal fun String.cardStatusLabel(): String = when (this) {
    "available" -> "直接购买"
    "waitlist" -> "需主持人审核"
    "blocked" -> "暂停购买"
    else -> "状态未知"
}

@Composable
internal fun AnnouncementDetail(room: Room, notice: Notice, state: PlayerState, model: PlayerModel, onBack: () -> Unit) {
    BackHandler(onBack = onBack)
    Column(Modifier.fillMaxSize()) {
        DetailHeader("主持人公告", onBack)
        LocationQuickStatus(room, model)
        LazyColumn(Modifier.weight(1f).fillMaxWidth(), contentPadding = ContentPadding, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item { NoticeCard(room, notice, state, model) }
            item { CommonFeedback(state) }
        }
    }
}

@Composable
internal fun NoticeCard(room: Room, notice: Notice, state: PlayerState, model: PlayerModel) {
    val context = LocalContext.current
    var attachmentId by rememberSaveable(notice.id) { mutableStateOf<String?>(null) }
    val download = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/octet-stream")) { destination ->
        if (destination != null) notice.attachments.firstOrNull { it.id == attachmentId }?.let { model.downloadAttachment(it, destination) }
        attachmentId = null
    }
    GameCard {
        notice.createdAt?.let { Text(MatchTime.format(it), color = QuietInk, style = MaterialTheme.typography.bodyMedium) }
        Text(notice.message, style = MaterialTheme.typography.bodyLarge)
        notice.attachments.forEach { attachment ->
            when (attachment.kind) {
                "location" -> {
                    val lat = attachment.latitude
                    val lon = attachment.longitude
                    if (lat != null && lon != null) {
                        attachment.name?.let { Text(it, style = MaterialTheme.typography.titleMedium) }
                        SecondaryAction("去高德地图导航", {
                            if (!openAmap(context, lat, lon, attachment.name ?: "公告地点", route = true)) {
                                model.locationError("无法打开高德地图，请安装高德地图或浏览器。")
                            }
                        }, Modifier.fillMaxWidth())
                    }
                }
                "photo", "video", "file" -> {
                    val kind = when (attachment.kind) { "photo" -> "照片"; "video" -> "视频"; else -> "文件" }
                    val filename = attachment.name ?: "公告附件"
                    Text("$kind · $filename" + if (attachment.size > 0) " · ${attachment.size.fileSizeLabel()}" else "",
                        color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    SecondaryAction("下载$kind", {
                        attachmentId = attachment.id
                        download.launch(filename)
                    }, Modifier.fillMaxWidth(), enabled = attachment.id != null && state.busy == null)
                }
                "redPacket" -> {
                    val card = room.cards.firstOrNull { it.id == attachment.cardId }
                    val rewards = listOfNotNull(attachment.points.takeIf { it > 0 }?.let { "$it 分" }, card?.title)
                    val claimed = notice.packetClaimed || notice.id in state.claimedNotices
                    if (rewards.isNotEmpty()) Text("游戏红包 · ${rewards.joinToString(" + ")}", style = MaterialTheme.typography.titleMedium)
                    PrimaryAction(if (claimed) "已领取" else "领取游戏红包", { model.claimPacket(notice) }, Modifier.fillMaxWidth(),
                        enabled = !claimed && room.viewerCanPlay() && state.busy == null)
                }
            }
        }
    }
}

private fun Long.fileSizeLabel() = when {
    this >= 1_048_576 -> String.format(Locale.ROOT, "%.1f MB", this / 1_048_576.0)
    this >= 1024 -> "${this / 1024} KB"
    else -> "$this B"
}

private enum class LocationPermissionAction { ONCE, AUTO, PENALTY, LIVE_AUTO, LIVE_JOIN, LIVE_RESUME, MAP_ONLY }

@Composable
internal fun LocationQuickStatus(room: Room?, model: PlayerModel) {
    val delivery by model.locationDelivery.collectAsStateWithLifecycle()
    val modes by LocationSharingService.modes.collectAsStateWithLifecycle()
    val pending = delivery.sharingStopPending
    val windowExitPending = room?.locationSharing?.publicActive == true && delivery.windowExitPending(room.liveWindowId)
    val public = !pending && room?.liveReportMode(windowExitPending) == LiveReportMode.PUBLIC
    val legacyOwn = room?.let { !it.locationSharing.liveTracking && it.positions.any { pos -> pos.playerId == it.viewer.id } } == true
    val reporting = LocationSharingService.LIVE_REPORTING in modes || LocationSharingService.AUTO in modes
    val preauthorized = room?.canAuthorizeLiveAuto() == true && room.phase == Phase.WAITING && room.liveAutoConsent
    val showsShare = room?.locationSharing?.sharingDisabled != true && (reporting || preauthorized ||
        (room?.canSendMapLocations() == true && (legacyOwn || room.locationConsent ||
            room.publicLocationConsent || room.liveAutoConsent || room.liveLocationJoined)))
    if (!pending && !showsShare) return
    val label = when {
        pending -> "本机已停止，联网后自动撤回"
        windowExitPending -> "本机已停止公开上报"
        preauthorized -> "已授权自动定位 · 开赛后开始上报"
        room?.skipShareActive == true -> "本轮免共享 · 公开和后台上报已暂停"
        public && LocationSharingService.LIVE_REPORTING in modes -> "上报给本房间的所有玩家"
        public -> "已授权全场共享 · 本机暂停发送"
        reporting && room == null -> "位置服务正在运行 · 等待同步受众"
        room?.locationSharing?.publicationMode == null && (legacyOwn || LocationSharingService.AUTO in modes) -> "位置可见 · 主持人和队友"
        !pending && room?.publicLocationConsent == true && room.locationSharing.publicActive -> "位置可见 · 本房间的所有玩家"
        reporting -> "正在向主持人上报位置"
        else -> "本机暂停发送 · 已授权或上报的位置仍可能可见"
    }
    Surface(color = if (pending) ErrorPaper else LimePaper, contentColor = if (pending) ErrorInk else Ink,
        modifier = Modifier.fillMaxWidth()) {
        Row(Modifier.padding(start = 20.dp, end = 8.dp), verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(label, Modifier.weight(1f), style = MaterialTheme.typography.labelMedium)
            TextButton(onClick = model::stopLocationSharing, enabled = !delivery.stopping) {
                Text(if (pending) "重试撤回" else "停止共享")
            }
        }
    }
}

@Composable
internal fun LocationTab(modifier: Modifier, room: Room, state: PlayerState, model: PlayerModel) {
    val context = LocalContext.current
    val modes by LocationSharingService.modes.collectAsStateWithLifecycle()
    val delivery by model.locationDelivery.collectAsStateWithLifecycle()
    val isSharing = LocationSharingService.AUTO in modes
    val isChecking = LocationSharingService.PENALTY in modes
    val sharing = room.locationSharing
    val canShare = sharing.enabled && room.canSendMapLocations()
    val publicationMode = sharing.publicationMode
    val hasOwnPosition = room.positions.any { it.playerId == room.viewer.id }
    val activePenalty = room.penalties.any { it.status == "active" }
    val showLivePositions = !sharing.sharingDisabled && sharing.liveTracking && sharing.publicActive && state.syncProblem == null
    val showMap = showLivePositions || (sharing.sharingDisabled && room.canUseLocalMap())
    var elapsedSinceSnapshot by remember(state.roomReceivedAt) { mutableLongStateOf(0L) }
    LaunchedEffect(state.roomReceivedAt) {
        while (true) {
            elapsedSinceSnapshot = (SystemClock.elapsedRealtime() - state.roomReceivedAt).coerceAtLeast(0L)
            delay(1_000L)
        }
    }
    val roomTime = room.serverNow.plusMillis(elapsedSinceSnapshot)
    val liveCutoff = roomTime.minusSeconds(20L)
    val ownCutoff = roomTime.minusSeconds(90L)
    val windowExitPending = sharing.publicActive && delivery.windowExitPending(room.liveWindowId)
    val ownLive = room.liveReportMode(windowExitPending) == LiveReportMode.PUBLIC && !delivery.sharingStopPending
    val visibleLivePositions = room.positions.filter {
        when {
            it.playerId == room.viewer.id -> !delivery.sharingStopPending && !windowExitPending &&
                it.updatedAt?.isAfter(if (ownLive) liveCutoff else ownCutoff) == true
            else -> showLivePositions && it.updatedAt?.isAfter(liveCutoff) == true
        }
    }
    val ownMarker = delivery.ownPublicPosition?.takeIf {
        showLivePositions && ownLive && it.updatedAt?.isAfter(liveCutoff) == true
    }?.copy(nickname = room.viewer.nickname)
    val localMapMarker = state.mapSelf?.takeIf {
        it.playerId == room.viewer.id && showMap && it.updatedAt?.isAfter(Instant.now().minusSeconds(60)) == true
    }
    val mapPositions = visibleLivePositions.filterNot { it.playerId == room.viewer.id } +
        listOfNotNull(listOfNotNull(localMapMarker, ownMarker,
            visibleLivePositions.firstOrNull { ownLive && it.playerId == room.viewer.id })
            .maxByOrNull { it.updatedAt ?: Instant.MIN })
    var confirmPublication by rememberSaveable(room.code, canShare, publicationMode) { mutableStateOf(false) }
    var liveConfirmation by rememberSaveable(room.code, sharing.publicActive, sharing.sharingDisabled, room.liveWindowId) {
        mutableStateOf<LiveLocationConsent?>(null)
    }
    var permissionAction by rememberSaveable(room.code) { mutableStateOf<LocationPermissionAction?>(null) }
    var permissionWindowId by rememberSaveable(room.code) { mutableStateOf<String?>(null) }
    val canChangeSharing = state.busy == null && permissionAction == null && !delivery.sharingStopPending
    fun start(action: LocationPermissionAction, windowId: String?) {
        when (action) {
            LocationPermissionAction.AUTO -> model.setLocationConsent(true)
            LocationPermissionAction.PENALTY -> model.setLocationConsent(true, penalty = true)
            LocationPermissionAction.ONCE -> model.shareLocationOnce()
            LocationPermissionAction.LIVE_AUTO -> model.setLiveLocationConsent(LiveLocationConsent.AUTO, true)
            LocationPermissionAction.LIVE_JOIN -> model.setLiveLocationConsent(LiveLocationConsent.JOIN, true, windowId)
            LocationPermissionAction.LIVE_RESUME -> model.resumeLiveLocation()
            LocationPermissionAction.MAP_ONLY -> model.locateOnMapOnly()
        }
    }
    val requestPermission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val pending = permissionAction ?: return@rememberLauncherForActivityResult
        val windowId = permissionWindowId
        permissionAction = null
        permissionWindowId = null
        if (context.hasLocationPermission(precise = pending == LocationPermissionAction.PENALTY)) {
            start(pending, windowId)
        } else {
            model.locationError(when (pending) {
                LocationPermissionAction.PENALTY -> "区域校验需要精确定位权限，可在系统设置中开启。"
                LocationPermissionAction.MAP_ONLY -> "允许定位后可在地图显示本机位置。"
                else -> "允许定位后才能发送位置，可在系统设置中开启。"
            })
        }
    }
    fun request(action: LocationPermissionAction, windowId: String? = null) {
        if (context.hasLocationPermission(precise = action == LocationPermissionAction.PENALTY)) {
            start(action, windowId)
        } else {
            permissionAction = action
            permissionWindowId = windowId
            requestPermission.launch(arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION))
        }
    }
    LazyColumn(modifier.fillMaxWidth(), contentPadding = ContentPadding, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item { SectionTitle("位置共享") }
        item { CommonFeedback(state) }
        item { DeliveryStatus(room, state, delivery, elapsedSinceSnapshot) }
        if (sharing.sharingDisabled) {
            item { EmptyText("主持人已关闭位置共享。") }
        } else if (sharing.liveTracking) {
            item {
                LiveLocationControls(room, LocationSharingService.LIVE_REPORTING in modes, canChangeSharing, windowExitPending,
                    { liveConfirmation = it }, { model.setLiveLocationConsent(it, false, room.liveWindowId) },
                    { request(LocationPermissionAction.LIVE_RESUME) })
            }
        } else {
            item {
                GameCard {
                    Text("上报我的位置", style = MaterialTheme.typography.titleMedium)
                    if (!sharing.enabled) {
                        Text("主持人当前未请求位置上报。", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    } else if (!canShare) {
                        Text("比赛开始后可上报位置。", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    } else {
                        Text(when {
                            publicationMode == null -> "主持人和同队玩家可以查看你的上报位置。"
                            room.publicLocationConsent && sharing.publicActive -> "主持人和房间内所有玩家可以查看你的上报位置。"
                            else -> "当前仅主持人可以查看你的上报位置。"
                        }, style = MaterialTheme.typography.bodyLarge)
                        Text(if (isSharing) "正在每 ${sharing.intervalMinutes} 分钟自动上报。"
                            else "开启后，每 ${sharing.intervalMinutes} 分钟自动上报一次。",
                            color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                        PrimaryAction("上报一次", { request(LocationPermissionAction.ONCE) }, Modifier.fillMaxWidth(), enabled = canChangeSharing)
                        SecondaryAction(
                            when {
                                isSharing -> "停止自动上报并撤回位置"
                                room.locationConsent -> "在此设备继续自动上报"
                                else -> "开启自动上报"
                            },
                            { if (isSharing) model.setLocationConsent(false) else request(LocationPermissionAction.AUTO) },
                            Modifier.fillMaxWidth(), enabled = canChangeSharing
                        )
                        if (!isSharing && (room.locationConsent || hasOwnPosition)) {
                            SecondaryAction("撤回已上报位置", { model.setLocationConsent(false) }, Modifier.fillMaxWidth(), enabled = canChangeSharing)
                        }
                    }
                }
            }
        }
        if (showMap) {
            item { LivePositionsMap(room, mapPositions) }
            item {
                GameCard {
                    Text("这项定位只在本机地图显示。", style = MaterialTheme.typography.bodyMedium)
                    SecondaryAction(if (state.mapLocating) "正在定位…" else if (localMapMarker == null) "显示我的位置" else "刷新我的位置",
                        { request(LocationPermissionAction.MAP_ONLY) }, Modifier.fillMaxWidth(),
                        enabled = !state.mapLocating && room.viewer.active && permissionAction == null)
                }
            }
        }
        if (!sharing.liveTracking && canShare && publicationMode != null) {
            item {
                GameCard {
                    Text("向房间公开我的位置", style = MaterialTheme.typography.titleMedium)
                    Text(when (publicationMode) {
                        PublicationMode.MANUAL -> if (sharing.publicActive) "主持人已公开实时位置。" else "主持人尚未公开实时位置。"
                        PublicationMode.ROUNDS -> "每 ${sharing.intervalMinutes} 分钟公开 1 分钟。"
                        PublicationMode.AUTOMATIC -> if (sharing.publicActive) "当前正在自动公开实时位置。" else "主持人已设置自动公开。"
                    }, style = MaterialTheme.typography.bodyMedium)
                    if (room.publicLocationConsent) {
                        Text("你已允许公开。取消授权后，你上报的位置仍可由主持人查看。",
                            color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                        SecondaryAction("取消公开授权", { model.setPublicLocationConsent(false) },
                            Modifier.fillMaxWidth(), enabled = canChangeSharing)
                    } else {
                        Text("公开期间，房间内所有玩家可以查看已授权公开的玩家位置。",
                            color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                        SecondaryAction("允许公开我的位置", { confirmPublication = true },
                            Modifier.fillMaxWidth(), enabled = canChangeSharing)
                    }
                }
            }
        }
        if (room.penalties.isNotEmpty()) {
            item { SectionTitle("区域限制") }
            items(room.penalties, key = ZonePenalty::id) { zone ->
                GameCard {
                    val task = room.tasks.firstOrNull { it.id == zone.taskId }?.title ?: "任务区域"
                    Text(task, style = MaterialTheme.typography.titleMedium)
                    Tag(when (zone.status) {
                        "active" -> "进行中"
                        "violated" -> "已判定越界"
                        else -> "已结束"
                    })
                    Text("范围 · 中心点周围 ${zone.radiusMeters} 米", style = MaterialTheme.typography.bodyLarge)
                    zone.endsAt?.let { Text("${MatchTime.format(it)} 结束", color = QuietInk, style = MaterialTheme.typography.bodyMedium) }
                    SecondaryAction("在高德地图查看区域中心", {
                        if (!openAmap(context, zone.latitude, zone.longitude, task)) model.locationError("无法打开高德地图，请安装高德地图或浏览器。")
                    }, Modifier.fillMaxWidth())
                }
            }
        }
        if (activePenalty && room.phase == Phase.ACTIVE) {
            item {
                GameCard {
                    Text("区域校验", style = MaterialTheme.typography.titleMedium)
                    Text("单独授权精确定位用于本局区域判定。校验位置不会显示在共享列表。", style = MaterialTheme.typography.bodyLarge)
                    if (isChecking) {
                        SecondaryAction("停止区域校验", { model.setLocationConsent(false, penalty = true) }, Modifier.fillMaxWidth(), enabled = state.busy == null)
                    } else {
                        PrimaryAction("授权并开始区域校验", { request(LocationPermissionAction.PENALTY) }, Modifier.fillMaxWidth(),
                            enabled = state.busy == null && permissionAction == null && LocationSharingService.PENALTY !in delivery.pendingStop)
                        if (room.penaltyLocationConsent) SecondaryAction("撤回区域校验授权",
                            { model.setLocationConsent(false, penalty = true) }, Modifier.fillMaxWidth(), enabled = state.busy == null)
                    }
                }
            }
        }
        if (canShare || (sharing.liveTracking && room.canSendMapLocations())) {
            val showPublic = if (sharing.liveTracking) showLivePositions else sharing.publicActive
            val ownOnly = (sharing.liveTracking || publicationMode != null) && !showPublic
            val positions = when {
                sharing.liveTracking -> visibleLivePositions
                ownOnly -> room.positions.filter { it.playerId == room.viewer.id }
                else -> room.positions
            }.filterNot { delivery.sharingStopPending && it.playerId == room.viewer.id }
                .sortedWith(compareBy<Position> { it.playerId != room.viewer.id }.thenBy { it.nickname }.thenBy { it.playerId })
            item { SectionTitle(if (ownOnly) "我的上报位置" else "可查看的位置") }
            if (positions.isEmpty()) item { EmptyText("目前没有可查看的位置。") }
            items(positions, key = Position::playerId) { position ->
                GameCard {
                    val name = if (position.playerId == room.viewer.id) "${position.nickname}（我）" else position.nickname
                    Text(name, style = MaterialTheme.typography.titleMedium)
                    if (sharing.liveTracking) Tag(room.roleAt(position).label)
                    position.updatedAt?.let {
                        val time = if (sharing.liveTracking) LiveSampleTime.format(it) else MatchTime.format(it)
                        Text("更新于 $time · 约 ${position.accuracy.toInt()} 米精度", color = QuietInk)
                    }
                    SecondaryAction("在高德地图查看", {
                        if (!openAmap(context, position.latitude, position.longitude, name)) model.locationError("无法打开高德地图，请安装高德地图或浏览器。")
                    }, Modifier.fillMaxWidth())
                }
            }
        }
    }
    if (!sharing.liveTracking && confirmPublication && canShare && publicationMode != null && !room.publicLocationConsent) {
        ConfirmDialog("允许公开你的位置？",
            "房间公开实时位置时，所有玩家都能查看你最近上报的位置。你可以随时取消授权。",
            "允许公开", { confirmPublication = false }) {
            confirmPublication = false
            model.setPublicLocationConsent(true)
        }
    }
    val consent = liveConfirmation
    if (consent != null && sharing.liveTracking &&
        (if (consent == LiveLocationConsent.AUTO) room.canAuthorizeLiveAuto()
            else room.canSendMapLocations() && sharing.publicActive && room.liveLocationEligible)) {
        val automatic = consent == LiveLocationConsent.AUTO
        ConfirmDialog(if (automatic) "开启自动定位？" else "加入本次实时共享？",
            if (automatic) "开赛后才会定位。公开时段外，约每 30 秒仅向主持人发送位置。进入开放给你的公开时段后，约每 5 秒向房间内所有玩家共享。开始上报后可在锁屏时继续，你可以随时停止。"
            else "本次公开期间，约每 5 秒向房间内所有玩家共享位置。锁屏后仍可上报，你可以随时退出。",
            if (automatic) "开启自动定位" else "加入实时共享", { liveConfirmation = null }) {
            liveConfirmation = null
            request(if (automatic) LocationPermissionAction.LIVE_AUTO else LocationPermissionAction.LIVE_JOIN, room.liveWindowId)
        }
    }
}

@Composable
private fun DeliveryStatus(room: Room, state: PlayerState, delivery: LocationDelivery, elapsed: Long) {
    val sentAt = delivery.lastSent
    // Advance with the same monotonic tick used to age position markers.
    val deviceTime = remember(state.roomReceivedAt) { Instant.now() }.plusMillis(elapsed)
    val freshness = when (delivery.sentMode) {
        "live" -> 20L
        "background" -> 90L
        else -> (room.locationSharing.intervalMinutes + 2) * 60L
    }
    val expired = sentAt?.isBefore(deviceTime.minusSeconds(freshness)) == true
    GameCard {
        Text("上报状态", style = MaterialTheme.typography.titleMedium)
        Text(if (sentAt == null) "本机还没有成功发送位置。"
            else "最近发送成功 · ${LiveSampleTime.format(sentAt)}" + if (expired) " · 已过期" else "",
            color = QuietInk, style = MaterialTheme.typography.bodyMedium)
        val issue = when {
            delivery.sharingStopPending -> "本机已停止发送。网络恢复后会自动撤回。"
            state.syncProblem != null -> "当前房间同步中断，无法确认服务器收到的新位置。"
            else -> delivery.issue?.label
        }
        if (issue != null) Text(issue, color = ErrorInk, style = MaterialTheme.typography.bodyMedium)
    }
}

@Composable
private fun LiveLocationControls(
    room: Room,
    reporting: Boolean,
    canChange: Boolean,
    windowExitPending: Boolean,
    onEnable: (LiveLocationConsent) -> Unit,
    onDisable: (LiveLocationConsent) -> Unit,
    onResume: () -> Unit
) {
    val sharing = room.locationSharing
    val mode = room.liveReportMode(windowExitPending)
    val start = sharing.startsAt
    val end = sharing.endsAt
    GameCard {
        Text("本场实时共享", style = MaterialTheme.typography.titleMedium)
        val windowStatus = when {
            sharing.publicActive && end != null -> "公开进行中，${MatchTime.format(end)} 结束。"
            sharing.publicActive -> "公开进行中。"
            sharing.enabled && start != null && start.isAfter(room.serverNow) -> "预计 ${MatchTime.format(start)} 开始公开。"
            else -> "当前无公开共享。"
        }
        Text(windowStatus, style = MaterialTheme.typography.bodyLarge)
        if (sharing.enabled && sharing.publicationMode == PublicationMode.ROUNDS) Text("每 ${sharing.intervalMinutes} 分钟公开 1 分钟")
        if (room.skipSharePending) Text("下一轮入选时免共享。")
        Text(when {
            room.phase == Phase.WAITING -> "比赛开始前，本机不会定位或发送位置。"
            windowExitPending && room.liveWindowId != null -> "本机已停止公开上报。联网后会撤回这次公开。"
            windowExitPending -> "本机已停止公开上报。旧版房间无法在断线后确认这次公开。"
            room.skipShareActive -> "本轮免共享，已暂停公开和后台上报。"
            mode != null && !reporting -> "本机已暂停上报。"
            mode == LiveReportMode.PUBLIC -> "约每 5 秒向房间内所有玩家共享你的位置。"
            mode == LiveReportMode.HOST_ONLY -> "约每 30 秒向主持人发送你的位置。"
            sharing.publicActive && !room.liveLocationEligible -> "你可以查看公开的位置。本次共享名单暂未包含你。"
            sharing.publicActive -> "你可以查看参与者的位置，加入后才会共享你的位置。"
            else -> "本机当前未上报位置。"
        }, color = QuietInk, style = MaterialTheme.typography.bodyMedium)
        if (room.canSendMapLocations()) {
            if (mode != null && !reporting) {
                PrimaryAction("恢复本机上报", onResume, Modifier.fillMaxWidth(), enabled = canChange)
            }
            if (sharing.publicActive && !room.skipShareActive) {
                if (windowExitPending && room.liveWindowId == null) {
                    SecondaryAction("重新加入本次公开", { onEnable(LiveLocationConsent.JOIN) },
                        Modifier.fillMaxWidth(), enabled = canChange && room.liveLocationEligible)
                } else if (room.liveLocationJoined && !windowExitPending) {
                    SecondaryAction("退出本次公开", { onDisable(LiveLocationConsent.JOIN) }, Modifier.fillMaxWidth(), enabled = canChange)
                } else if (!windowExitPending) {
                    PrimaryAction(if (room.liveLocationEligible) "加入本次公开" else "本次暂不可加入",
                        { onEnable(LiveLocationConsent.JOIN) }, Modifier.fillMaxWidth(), enabled = canChange && room.liveLocationEligible)
                }
            }
        }
        if (room.canAuthorizeLiveAuto()) {
            if (room.liveAutoConsent) {
                if (room.phase != Phase.WAITING) Text("自动定位已开启。进入开放给你的公开时段后会自动加入。",
                    color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                SecondaryAction(if (room.phase == Phase.WAITING) "取消自动定位授权" else "关闭自动定位",
                    { onDisable(LiveLocationConsent.AUTO) }, Modifier.fillMaxWidth(), enabled = canChange)
                if (room.liveLocationJoined) {
                    SecondaryAction("停止全部位置上报", { onDisable(LiveLocationConsent.STOP) }, Modifier.fillMaxWidth(), enabled = canChange)
                }
            } else {
                SecondaryAction(if (room.phase == Phase.WAITING) "授权开赛后自动定位" else "开启自动定位",
                    { onEnable(LiveLocationConsent.AUTO) }, Modifier.fillMaxWidth(), enabled = canChange)
            }
        }
    }
}

private fun openAmap(context: Context, latitude: Double, longitude: Double, name: String, route: Boolean = false): Boolean {
    val app = Uri.Builder().apply {
        if (route) {
            scheme("amapuri").authority("route").path("/plan/")
                .appendQueryParameter("dname", name).appendQueryParameter("dlat", latitude.toString())
                .appendQueryParameter("dlon", longitude.toString()).appendQueryParameter("t", "2")
        } else {
            scheme("androidamap").authority("viewMap").appendQueryParameter("poiname", name)
                .appendQueryParameter("lat", latitude.toString()).appendQueryParameter("lon", longitude.toString())
        }
    }.appendQueryParameter("sourceApplication", "GhostTag")
        .appendQueryParameter("dev", "1").build()
    try {
        context.startActivity(Intent(Intent.ACTION_VIEW, app).setPackage("com.autonavi.minimap"))
        return true
    } catch (_: ActivityNotFoundException) { }
    val web = Uri.Builder().scheme("https").authority("uri.amap.com").path("marker")
        .appendQueryParameter("position", "$longitude,$latitude").appendQueryParameter("name", name)
        .appendQueryParameter("coordinate", "wgs84").appendQueryParameter("src", "GhostTag").build()
    return try {
        context.startActivity(Intent(Intent.ACTION_VIEW, web))
        true
    } catch (_: ActivityNotFoundException) {
        false
    }
}

@Composable
internal fun NotificationSettings(model: PlayerModel) {
    val context = LocalContext.current
    val manager = context.getSystemService(NotificationManager::class.java)
    var enabled by rememberSaveable { mutableStateOf(manager.areNotificationsEnabled()) }
    var requested by rememberSaveable { mutableStateOf(false) }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) {
        enabled = manager.areNotificationsEnabled()
        model.notificationPermissionChanged()
    }
    LifecycleResumeEffect(Unit) {
        enabled = manager.areNotificationsEnabled()
        onPauseOrDispose { }
    }
    GameCard {
        Text("比赛通知", style = MaterialTheme.typography.titleMedium)
        Text("应用运行并同步房间时，可提示开赛、公告和审核结果。同步到的消息也会保存在本机。", style = MaterialTheme.typography.bodyMedium)
        SecondaryAction(if (enabled) "管理系统通知" else "开启比赛通知", {
            if (Build.VERSION.SDK_INT >= 33 && !enabled && !requested) {
                requested = true
                permission.launch(Manifest.permission.POST_NOTIFICATIONS)
            } else {
                context.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                    .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName))
            }
        }, Modifier.fillMaxWidth())
    }
}
