package com.ghosttag.client

import android.os.SystemClock
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.List
import androidx.compose.material.icons.outlined.Home
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.Place
import androidx.compose.material.icons.outlined.ShoppingCart
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material.icons.outlined.Refresh
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import java.time.Instant
import java.util.Locale
import kotlinx.coroutines.delay

private enum class RoomTab(val label: String, val icon: ImageVector) {
    GAME("赛况", Icons.Outlined.Home),
    TASKS("任务", Icons.AutoMirrored.Outlined.List),
    CARDS("卡片", Icons.Outlined.ShoppingCart),
    REVIEW("审核", Icons.Outlined.CheckCircle),
    LOCATION("位置共享", Icons.Outlined.Place)
}

internal data class RoomDestination(val screen: String, val target: String?, val roomCode: String?)

internal data class TaskRecommendation(val task: GameTask, val local: ReviewDraft?, val review: Review?) {
    val reason: String get() = when {
        local != null -> "本机有草稿，可接着填写。"
        review?.status == "rejected" -> "凭证已退回，可按审核意见修改。"
        review?.status == "draft" -> "已有草稿，可接着填写。"
        task.claimed -> "已领取，完成后可提交凭证。"
        task.estimatedMinutes != null -> "按预计耗时，可以在截止前完成。"
        else -> "暂无预计用时，请按剩余时间安排。"
    }
}

internal fun Room.recommendTask(localDrafts: List<ReviewDraft>, now: Instant): TaskRecommendation? {
    if (!viewerCanPlay()) return null
    val matchEnd = matchDeadline()
    val localByTask = localDrafts.filter { it.kind == "task" }.associateBy(ReviewDraft::taskId)
    val reviewsByTask = reviews.filter { it.kind == "task" }.groupBy(Review::taskId)
    return tasks.asSequence().filter { task ->
        val end = minOf(task.endsAt ?: matchEnd, matchEnd)
        task.published && task.eligible && !task.teamTaken && !task.expired && end > now &&
            task.estimatedMinutes?.takeIf { it > 0 }?.let { now.plusSeconds(it * 60L) <= end } != false &&
            reviewsByTask[task.id].orEmpty().none { it.status == "approved" || it.status == "pending" }
    }.map { task ->
        TaskRecommendation(task, localByTask[task.id], reviewsByTask[task.id].orEmpty().preferredTaskReview())
    }.minWithOrNull(compareBy({ it.local == null && it.review?.status !in setOf("draft", "rejected") },
        { !it.task.claimed }, { (it.task.estimatedMinutes ?: 0) <= 0 }, { it.task.endsAt ?: Instant.MAX },
        { it.task.estimatedMinutes?.takeIf { minutes -> minutes > 0 } ?: Int.MAX_VALUE }, { it.task.id }))
}

internal fun Room.nextWaveText(elapsedSeconds: Long): String? {
    if (planEvents != null) return null
    val wave = nextWave ?: return null
    val schedule = if (wave.minute == 0) "开赛时发布 ${wave.count} 项任务" else "第 ${wave.minute} 分钟发布 ${wave.count} 项任务"
    return when (phase) {
        Phase.WAITING -> schedule
        Phase.PAUSED -> "下一批 ${wave.count} 项任务 · 暂停中，剩余 ${remainingTimeText(wave.inSeconds.toLong())}"
        Phase.ACTIVE -> {
            val left = (wave.inSeconds - elapsedSeconds).coerceAtLeast(0)
            if (left == 0L) "下一批 ${wave.count} 项任务 · 等待同步发布状态" else
                "下一批 ${wave.count} 项任务 · ${remainingTimeText(left)}后发布"
        }
        else -> null
    }
}

internal fun remainingTimeText(seconds: Long) = "${seconds / 60} 分 ${seconds % 60} 秒"

@Composable
internal fun roomElapsedMillis(phase: Phase?, receivedAt: Long): Long {
    fun elapsed() = (SystemClock.elapsedRealtime() - receivedAt).coerceAtLeast(0L)
    var millis by remember(phase, receivedAt) { mutableStateOf(if (phase == Phase.ACTIVE) elapsed() else 0L) }
    LaunchedEffect(phase, receivedAt) {
        while (phase == Phase.ACTIVE) {
            delay(1000)
            millis = elapsed()
        }
    }
    return millis
}

@Composable
internal fun RoomScreen(state: PlayerState, model: PlayerModel, destination: RoomDestination?, clearDestination: () -> Unit) {
    val session = state.session ?: return
    var tab by rememberSaveable(session.playerId) { mutableStateOf(RoomTab.GAME) }
    var leave by rememberSaveable(session.playerId) { mutableStateOf(false) }
    var showPlayers by rememberSaveable(session.playerId) { mutableStateOf(false) }
    var showHistory by rememberSaveable(session.playerId) { mutableStateOf(false) }
    var showPlan by rememberSaveable(session.playerId) { mutableStateOf(false) }
    val gameListState = rememberLazyListState()
    var noticeId by rememberSaveable(session.playerId) { mutableStateOf<String?>(null) }
    var targetId by rememberSaveable(session.playerId) { mutableStateOf<String?>(null) }
    var initialDrafts by rememberSaveable(session.playerId) { mutableStateOf(false) }
    val room = state.room

    var liveMap by rememberSaveable(session.playerId, room?.phase, room?.liveWindowId, room?.locationSharing?.publicActive) {
        mutableStateOf<LiveMapRoute?>(null)
    }

    fun navigate(screen: String, target: String? = null) {
        liveMap = null
        targetId = target
        showHistory = false
        showPlan = false
        if (screen == "PLAYERS") {
            showPlayers = true
            return
        }
        noticeId = null
        showPlayers = false
        tab = RoomTab.entries.firstOrNull { it.name == screen } ?: RoomTab.GAME
        if (tab == RoomTab.GAME && target != null && room?.notices?.any { it.id == target } == true) noticeId = target
        if (tab == RoomTab.REVIEW) {
            val review = room?.reviews?.firstOrNull { it.id == target }
            initialDrafts = review?.status == "draft"
            if (review != null) model.openReview(review)
        }
    }

    LaunchedEffect(room?.phase) {
        if (room?.phase == Phase.ENDED) tab = RoomTab.GAME
    }
    LaunchedEffect(room?.canShowMatchPlan()) {
        if (room?.canShowMatchPlan() == false) showPlan = false
    }
    LaunchedEffect(destination, room?.revision) {
        if (destination != null && room != null) {
            if (destination.roomCode == null || destination.roomCode == room.code) navigate(destination.screen, destination.target)
            clearDestination()
        }
    }
    val editor = state.editor
    if (editor != null) {
        ReviewEditor(room, state, editor, model)
        return
    }
    if (showPlan && room?.canShowMatchPlan() == true) {
        MatchPlanScreen(room, state, { showPlan = false })
        return
    }
    if (showHistory) {
        MatchHistory(state.history, { showHistory = false }) { entry -> navigate(entry.destination, entry.target) }
        return
    }
    val notice = room?.notices?.firstOrNull { it.id == noticeId }
    if (room != null && notice != null) {
        AnnouncementDetail(room, notice, state, model) { noticeId = null }
        return
    }
    if (room != null && tab == RoomTab.LOCATION && liveMap != null) {
        LocationTab(Modifier.fillMaxSize(), room, state, model, liveMap) { liveMap = it }
        return
    }
    BackHandler(enabled = showPlayers || tab != RoomTab.GAME) {
        if (showPlayers) showPlayers = false else navigate("GAME")
    }
    val localExit = state.sessionUnavailable || room?.viewer?.active == false
    Column(Modifier.fillMaxSize()) {
        if (showPlayers && room != null) {
            DetailHeader("房间成员", { showPlayers = false })
        } else {
            Row(
                Modifier.fillMaxWidth().padding(start = 20.dp, end = 8.dp, top = 7.dp, bottom = 7.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp), verticalAlignment = Alignment.CenterVertically
            ) {
                Column(Modifier.weight(1f)) {
                    Text(room?.name ?: "鬼抓人", maxLines = 2, overflow = TextOverflow.Ellipsis, style = MaterialTheme.typography.titleLarge)
                    Text("房间码  ${session.code}", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                }
                IconButton(onClick = model::refresh) {
                    Icon(Icons.Outlined.Refresh, contentDescription = "同步房间")
                }
                if (room != null) {
                    IconButton(onClick = { showPlayers = true }) {
                        Icon(Icons.Outlined.Person, contentDescription = "房间成员与通知设置")
                    }
                }
            }
            HorizontalDivider(color = Line)
        }
        LocationQuickStatus(room, model)
        if (room == null) {
            LazyColumn(Modifier.weight(1f).fillMaxWidth(), contentPadding = ContentPadding,
                verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (state.syncProblem == null) {
                    item { CenteredProgress("正在同步房间…") }
                } else {
                    item { Feedback(state.syncProblem, error = true) }
                    item { PrimaryAction("重新同步", model::refresh, Modifier.fillMaxWidth()) }
                    if (localExit) item { SecondaryAction("退出本机房间", { leave = true }, Modifier.fillMaxWidth()) }
                }
                if (state.localDrafts.isNotEmpty()) item { LocalDraftCards(state, model) }
                if (state.history.isNotEmpty()) item {
                    SecondaryAction("消息记录", { showHistory = true }, Modifier.fillMaxWidth())
                }
            }
        } else if (showPlayers) {
            PlayersTab(Modifier.weight(1f), room, state, model) { leave = true }
        } else {
            val tabModifier = Modifier.weight(1f)
            when (tab) {
                RoomTab.GAME -> GameTab(tabModifier, gameListState, room, state, model, ::navigate,
                    onPlan = { showPlan = true }, onHistory = { showHistory = true })
                RoomTab.TASKS -> TasksTab(tabModifier, room, state, model, targetId)
                RoomTab.CARDS -> CardsTab(tabModifier, room, state, model, targetId)
                RoomTab.REVIEW -> ReviewCenter(tabModifier, room, state, model, initialDrafts)
                RoomTab.LOCATION -> LocationTab(tabModifier, room, state, model, null) { liveMap = it }
            }
            HorizontalDivider(color = Line)
            NavigationBar(containerColor = Paper, contentColor = Ink, windowInsets = WindowInsets(0, 0, 0, 0)) {
                RoomTab.entries.forEach { entry ->
                    NavigationBarItem(
                        selected = tab == entry,
                        onClick = { navigate(entry.name) },
                        icon = { Icon(entry.icon, contentDescription = null) },
                        label = { Text(entry.label, style = MaterialTheme.typography.labelMedium, maxLines = 1, softWrap = false) },
                        colors = NavigationBarItemDefaults.colors(selectedIconColor = Ink, selectedTextColor = Ink,
                            indicatorColor = Lime, unselectedIconColor = QuietInk, unselectedTextColor = QuietInk)
                    )
                }
            }
        }
    }
    if (leave) {
        val detail = when {
            state.sessionUnavailable -> "只清除此设备上的身份。"
            room?.viewer?.active == false -> "此设备将返回加入房间页面。"
            else -> "退出后将离开本局。当前身份和本机任务草稿将被清除。"
        }
        ConfirmDialog("退出房间？", detail, "退出房间", { leave = false }) {
            leave = false
            if (localExit) model.discardSession() else model.leaveRoom()
        }
    }
}

@Composable
private fun GameTab(
    modifier: Modifier, listState: LazyListState, room: Room, state: PlayerState, model: PlayerModel,
    navigate: (String, String?) -> Unit, onPlan: () -> Unit, onHistory: () -> Unit
) {
    var allTodos by rememberSaveable { mutableStateOf(false) }
    val tasks = room.tasks.associateBy(GameTask::id)
    val reviews = room.reviews.associateBy(Review::id)
    val taskReviewEntries = room.reviews.filter { it.kind == "task" }
    val taskReviews = taskReviewEntries.groupBy(Review::taskId)
    val pending = taskReviewEntries.filter { it.status == "pending" }
    val elapsedMillis = roomElapsedMillis(room.phase, state.roomReceivedAt)
    val now = room.playingTime(elapsedMillis)
    val recommendation = room.recommendTask(state.localDrafts, now)
    val recommendedTask = recommendation?.task
    val localTaskIds = state.localDrafts.mapNotNull(ReviewDraft::taskId).toSet()
    val actionable = room.todos.filter { todo ->
        when (todo.kind) {
            "task" -> tasks[todo.targetId]?.let { it != recommendedTask && it.eligible && !it.expired && it.id !in localTaskIds } == true &&
                room.viewerCanPlay() && taskReviews[todo.targetId].orEmpty().none { it.status in setOf("approved", "pending", "draft", "rejected") }
            "review" -> reviews[todo.targetId]?.let { review ->
                val task = tasks[review.taskId]
                review.status in setOf("draft", "rejected") && review.taskId !in localTaskIds &&
                    (recommendedTask == null || review.taskId != recommendedTask.id) &&
                    (task == null || (task.eligible && !task.expired)) && room.viewerCanPlay()
            } == true
            "location" -> room.canSendLocations() && if (todo.targetId == "sharing") {
                !room.skipShareActive && !room.locationSharing.sharingDisabled && room.locationSharing.enabled &&
                    !room.liveLocationJoined && !room.liveAutoConsent && !room.locationConsent &&
                    (!room.locationSharing.publicActive || room.liveLocationEligible)
            } else room.penalties.any { it.id == todo.targetId && it.status == "active" }
            else -> false
        }
    }
    val localTodos = state.localDrafts.filter { draft ->
        room.phase in setOf(Phase.ACTIVE, Phase.PAUSED) &&
            (draft.taskId == null || tasks[draft.taskId]?.let { it.eligible && !it.expired } == true) &&
            draft.key != recommendation?.local?.key
    }.associateBy { "local-${it.key}" }
    val sortedTodos = (actionable + localTodos.map { (id, draft) ->
        Todo(id, "local", draft.title, "继续编辑本机草稿", null, 96)
    }).sortedByDescending(Todo::priority)
    val todos = if (allTodos) sortedTodos else sortedTodos.take(5)
    val canCapture = room.viewer.role == Role.GHOST && room.viewerCanPlay() && state.syncProblem == null &&
        room.players.any { candidate ->
            candidate.active && candidate.role == Role.HUMAN &&
                room.captures.none { it.ghostId == room.viewer.id && it.targetId == candidate.id && it.status == "pending" }
        }
    LazyColumn(modifier.fillMaxWidth(), state = listState, contentPadding = ContentPadding,
        verticalArrangement = Arrangement.spacedBy(14.dp)) {
        item { GameBoard(room, state) }
        if (state.syncProblem != null || state.actionError != null || state.success != null) item { CommonFeedback(state) }
        if (room.canShowMatchPlan()) {
            item(key = "match-plan") { MatchPlanPreview(room, elapsedMillis, onPlan) }
        }
        if (room.viewer.active && room.phase != Phase.ENDED) {
            item {
                NextStep(room, recommendation, pending, state, model, now, elapsedMillis / 1000, navigate)
            }
        }
        item { SecondaryAction("消息记录", onHistory, Modifier.fillMaxWidth()) }
        room.result?.let { result -> item { ResultCard(room, result) } }
        item {
            GameCard {
                SectionTitle("待办")
                if (todos.isEmpty() && !canCapture) EmptyText("目前没有待办。")
                if (canCapture) {
                    PrimaryAction("报告抓捕", model::startCapture, Modifier.fillMaxWidth(), enabled = state.busy == null)
                }
                todos.forEach { todo ->
                    if (todo.kind != "result" || room.result == null) {
                        HorizontalDivider(color = Line)
                        TodoRow(todo) {
                            val draft = localTodos[todo.id]
                            if (draft != null) {
                                model.openLocalDraft(draft)
                                return@TodoRow
                            }
                            val screen = when (todo.kind) {
                                "task" -> "TASKS"
                                "review" -> "REVIEW"
                                "location" -> "LOCATION"
                                "card" -> "CARDS"
                                else -> "GAME"
                            }
                            navigate(screen, todo.targetId)
                        }
                    }
                }
                if (sortedTodos.size > 5) {
                    TextButton(onClick = { allTodos = !allTodos }, modifier = Modifier.fillMaxWidth()) {
                        Text(if (allTodos) "收起待办" else "查看全部 ${sortedTodos.size} 项")
                    }
                }
            }
        }
        if (room.viewer.role in setOf(Role.HUMAN, Role.GHOST)) {
            val teammates = room.players.filter { it.active && it.role == room.viewer.role && it.id != room.viewer.id }
            item {
                GameCard {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween) {
                        SectionTitle("队友")
                        RoleTag(room.viewer.role, room.viewer.active)
                    }
                    Text(if (teammates.isEmpty()) "本队暂时没有其他玩家。" else teammates.joinToString("、") { it.nickname },
                        color = QuietInk, style = MaterialTheme.typography.bodyLarge)
                    SecondaryAction("查看房间成员", { navigate("PLAYERS", null) }, Modifier.fillMaxWidth())
                }
            }
        }
        item { SectionTitle("主持人公告") }
        if (room.notices.isEmpty()) item { EmptyText("暂时没有公告。") }
        items(room.notices.asReversed(), key = { it.id }) { notice ->
            NoticeCard(room, notice, state, model)
        }
    }
}

@Composable
private fun NextStep(
    room: Room, recommendation: TaskRecommendation?, pending: List<Review>, state: PlayerState, model: PlayerModel,
    now: Instant, elapsedSeconds: Long,
    navigate: (String, String?) -> Unit
) {
    GameCard {
        val readyPlayerIds = room.readyPlayerIds
        SectionTitle(if (room.phase == Phase.WAITING && readyPlayerIds != null) "赛前准备" else "接下来")
        room.nextWaveText(elapsedSeconds)?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
        when (room.phase) {
            Phase.WAITING -> {
                if (readyPlayerIds == null) {
                    Text("主持人开局后会分配阵营。现在可以确认自己的昵称，并留意下方公告。")
                } else {
                    val activePlayers = room.players.filter { it.active && it.role != Role.GM }
                    val readyCount = activePlayers.count { it.id in readyPlayerIds }
                    Text("已准备 $readyCount 人 · 在房 ${activePlayers.size} 人", style = MaterialTheme.typography.titleMedium)
                    if (room.viewer.role != Role.GM) {
                        val isReady = room.viewer.id in readyPlayerIds
                        val updating = state.busy == UPDATING_READY
                        PrimaryAction(
                            if (updating) UPDATING_READY else if (isReady) "取消准备" else "我准备好了",
                            { model.setReady(!isReady) },
                            Modifier.fillMaxWidth(), enabled = state.busy == null && !state.sessionUnavailable, busy = updating
                        )
                    }
                }
                SecondaryAction("查看房间成员", { navigate("PLAYERS", null) }, Modifier.fillMaxWidth())
            }
            Phase.PAUSED -> {
                room.staySecondsAt(now).takeIf { it > 0 }?.let {
                    Text("滞留已暂停 · 剩余 ${remainingTimeText(it)}")
                }
                Text("可以先读任务说明、准备凭证。主持人恢复比赛后，可领取任务并提交审核。")
                SecondaryAction("查看任务", { navigate("TASKS", null) }, Modifier.fillMaxWidth())
            }
            Phase.SETTLING -> Text("主持人正在核查抓捕报告。赛果公布后会显示在这里。")
            Phase.ACTIVE -> {
                if (pending.isNotEmpty()) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        Tag("已送审")
                        Text("${pending.size} 项任务等待主持人审核", modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.bodyMedium)
                    }
                }
                val isHeld = room.isStayRestricted(now)
                if (isHeld) Text("滞留剩余 ${remainingTimeText(room.staySecondsAt(now))}，可继续写草稿。")
                if (recommendation != null) {
                    val (task, local, review) = recommendation
                    Text(task.title, style = MaterialTheme.typography.titleMedium)
                    val metadata = listOfNotNull("奖励 ${room.taskReward(task)}", task.estimatedMinutes?.let { "预计 $it 分钟" })
                    Text(metadata.joinToString(" · "), color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    Text(recommendation.reason)
                    val openTask = { navigate("TASKS", task.id) }
                    val enabled = state.busy == null
                    when {
                        local != null -> PrimaryAction("继续草稿", { model.openLocalDraft(local) }, Modifier.fillMaxWidth(), enabled = enabled)
                        review?.status == "draft" -> PrimaryAction("继续草稿", { model.openReview(review) }, Modifier.fillMaxWidth(), enabled = enabled)
                        review?.status == "rejected" -> PrimaryAction("修改退回凭证", { model.openReview(review) }, Modifier.fillMaxWidth(), enabled = enabled)
                        !task.claimed -> PrimaryAction("领取并填写凭证", { model.claim(task, openEditor = true) }, Modifier.fillMaxWidth(),
                            enabled = enabled && !isHeld && state.syncProblem == null)
                        else -> PrimaryAction("填写凭证", { model.editTask(task.id) }, Modifier.fillMaxWidth(), enabled = enabled)
                    }
                    SecondaryAction("查看任务说明", openTask, Modifier.fillMaxWidth())
                } else {
                    Text(if (pending.isEmpty()) "目前暂无合适的推荐。可打开任务列表查看。" else "你可以先查看审核进度，或留意新的任务。")
                    if (pending.isEmpty()) SecondaryAction("查看任务", { navigate("TASKS", null) }, Modifier.fillMaxWidth())
                }
                if (pending.isNotEmpty()) {
                    SecondaryAction("查看审核", { navigate("REVIEW", pending.singleOrNull()?.id) }, Modifier.fillMaxWidth())
                }
            }
            Phase.ENDED -> Unit
        }
    }
}

@Composable
private fun TodoRow(todo: Todo, open: () -> Unit) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(3.dp)) {
        Text(todo.title, style = MaterialTheme.typography.titleMedium)
        if (todo.detail.isNotBlank()) Text(todo.detail, color = QuietInk, style = MaterialTheme.typography.bodyMedium,
            maxLines = 2, overflow = TextOverflow.Ellipsis)
        TextButton(onClick = open, modifier = Modifier.align(Alignment.End)) {
            Text(when (todo.kind) {
                "review" -> "处理审核"
                "task" -> "查看任务"
                "location" -> "查看位置共享"
                "card" -> "查看卡片"
                "announcement" -> "阅读公告"
                else -> "查看赛况"
            }, style = MaterialTheme.typography.labelLarge)
        }
    }
}

@Composable
private fun GameBoard(room: Room, state: PlayerState) {
    Surface(shape = CardShape, color = Ink, contentColor = Paper, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.fillMaxWidth().padding(19.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.Top) {
                Tag(room.phase.label, Lime, Ink)
                Text(
                    when {
                        state.syncProblem != null -> "同步中断"
                        state.socketConnected -> "实时连接"
                        else -> "定时同步"
                    },
                    style = MaterialTheme.typography.labelMedium,
                    color = BoardMuted,
                    modifier = Modifier.padding(start = 6.dp, top = 3.dp)
                )
            }
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(if (room.phase == Phase.WAITING) "本局时长" else "剩余时间",
                        color = BoardMuted, style = MaterialTheme.typography.labelMedium)
                    Countdown(room, state.roomReceivedAt)
                }
                ChaseMark(Modifier.size(60.dp))
            }
            HorizontalDivider(color = DarkLine)
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                Score("人队", room.humanScore, Modifier.weight(1f), Lime)
                Score("鬼队", room.ghostScore, Modifier.weight(1f), GhostPaper)
            }
        }
    }
}

@Composable
private fun Countdown(room: Room, receivedAt: Long) {
    var seconds by remember(room.revision, receivedAt) {
        mutableIntStateOf(room.secondsAt(receivedAt, SystemClock.elapsedRealtime()))
    }
    LaunchedEffect(room.revision, receivedAt) {
        while (true) {
            seconds = room.secondsAt(receivedAt, SystemClock.elapsedRealtime())
            if (room.phase != Phase.ACTIVE || seconds == 0) break
            delay(200)
        }
    }
    Text(String.format(Locale.ROOT, "%02d:%02d", seconds / 60, seconds % 60),
        style = MaterialTheme.typography.headlineLarge.copy(fontFamily = FontFamily.Monospace,
            fontWeight = FontWeight.Bold, fontSize = 43.sp, lineHeight = 52.sp))
}

@Composable
private fun Score(label: String, value: Int, modifier: Modifier, color: Color) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(label, style = MaterialTheme.typography.labelMedium, color = color)
        Text("$value 分", style = MaterialTheme.typography.titleLarge)
    }
}

@Composable
private fun ResultCard(room: Room, result: GameResult) {
    val winner = when (result.winner) {
        "ghost" -> "鬼队获胜"
        "human" -> "人队获胜"
        "tie" -> "两队平局"
        else -> "本局已结束"
    }
    GameCard {
        Tag("比赛结果")
        Text(winner, style = MaterialTheme.typography.headlineMedium)
        Text(if (result.reason == "capture") "主持人已确认抓捕。" else "按双方最终积分结算。",
            style = MaterialTheme.typography.bodyLarge)
        Text("人队 ${room.humanScore} 分 · 鬼队 ${room.ghostScore} 分", color = QuietInk,
            style = MaterialTheme.typography.bodyMedium)
    }
}

@Composable
private fun PlayersTab(modifier: Modifier, room: Room, state: PlayerState, model: PlayerModel, onLeave: () -> Unit) {
    val readyPlayerIds = room.readyPlayerIds.takeIf { room.phase == Phase.WAITING }
    LazyColumn(modifier.fillMaxWidth(), contentPadding = ContentPadding, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (state.syncProblem != null || state.actionError != null || state.success != null) item { CommonFeedback(state) }
        item { NotificationSettings(model) }
        items(room.players, key = { it.id }) { player ->
            GameCard {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(9.dp)) {
                    Column(Modifier.weight(1f)) {
                        Text(if (player.id == room.viewer.id) "${player.nickname}（我）" else player.nickname, style = MaterialTheme.typography.titleMedium)
                        if (player.role in setOf(Role.HUMAN, Role.GHOST)) {
                            Text("${player.score} 分", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                        }
                    }
                    if (readyPlayerIds != null && player.active && player.role != Role.GM) {
                        if (player.id in readyPlayerIds) Tag("已准备") else Tag("未准备", CanvasWhite, QuietInk)
                    } else {
                        RoleTag(player.role, player.active)
                    }
                }
            }
        }
        item {
            SecondaryAction(if (state.sessionUnavailable) "退出本机房间" else state.busy?.takeIf { it == "正在退出…" } ?: "退出房间",
                onLeave, Modifier.fillMaxWidth(), enabled = state.busy == null)
        }
    }
}

@Composable
internal fun CommonFeedback(state: PlayerState) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Feedback(state.syncProblem, error = true)
        Feedback(state.actionError, error = true)
        Feedback(state.success, error = false)
    }
}

@Composable
internal fun SectionTitle(title: String) {
    Text(title, style = MaterialTheme.typography.titleLarge, modifier = Modifier.semantics { heading() })
}

@Composable
private fun RoleTag(role: Role, isActive: Boolean) {
    when {
        !isActive -> Tag("${role.label} · 已退出", CanvasWhite, QuietInk)
        role == Role.GHOST -> Tag("鬼队", GhostPaper, GhostInk)
        role == Role.HUMAN -> Tag("人队")
        else -> Tag(role.label, CanvasWhite, Ink)
    }
}

internal val ContentPadding = PaddingValues(horizontal = 20.dp, vertical = 15.dp)
