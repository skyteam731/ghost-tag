package com.ghosttag.client

import android.graphics.BitmapFactory
import android.content.ActivityNotFoundException
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.unit.dp
import java.time.Instant

private enum class TaskFilter(val label: String) { ACTIVE("可参加"), MINE("我的"), DUE("即将截止"), ALL("全部") }

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun TasksTab(modifier: Modifier, room: Room, state: PlayerState, model: PlayerModel, targetId: String?) {
    var filter by rememberSaveable(room.code) { mutableStateOf(TaskFilter.ACTIVE) }
    var search by rememberSaveable(room.code) { mutableStateOf("") }
    val recent = state.localDrafts.mapNotNull(ReviewDraft::taskId).toSet()
    val reviews = room.reviews.filter { it.kind == "task" }.groupBy(Review::taskId)
    val published = room.tasks.filter(GameTask::published)
    val cutoff = room.serverNow.plusSeconds(300)
    val tasks = published.filter { task ->
        val relevant = when (filter) {
            TaskFilter.ACTIVE -> task.eligible && !task.expired
            TaskFilter.MINE -> task.claimed || task.id in recent || reviews.containsKey(task.id)
            TaskFilter.DUE -> task.eligible && !task.expired &&
                task.endsAt?.let { it > room.serverNow && it <= cutoff } == true &&
                reviews[task.id].orEmpty().none { it.status in setOf("approved", "pending") }
            TaskFilter.ALL -> true
        }
        val query = search.trim()
        relevant && (query.isEmpty() || (listOf(task.title, task.category, task.prompt) + task.tags)
            .any { it.contains(query, ignoreCase = true) })
    }.sortedWith(compareBy<GameTask>({ it.expired }, { !it.eligible }, { it.endsAt ?: Instant.MAX }))
    val canPlay = room.viewerCanPlay() && !room.isStayRestricted() && state.syncProblem == null
    val hintCard = room.taskHintCards().firstOrNull()
    val listState = rememberLazyListState()
    LaunchedEffect(targetId) {
        if (targetId != null) {
            search = ""
            filter = TaskFilter.ALL
        }
    }
    LaunchedEffect(targetId, tasks.map(GameTask::id)) {
        val index = tasks.indexOfFirst { it.id == targetId }
        if (index >= 0) listState.scrollToItem(index + 2)
    }
    LazyColumn(modifier.fillMaxWidth(), state = listState, contentPadding = ContentPadding, verticalArrangement = Arrangement.spacedBy(13.dp)) {
        item {
            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                SectionTitle("任务")
                OutlinedTextField(search, { search = it }, Modifier.fillMaxWidth(), singleLine = true, shape = ButtonShape,
                    label = { Text("搜索标题、标签或说明") })
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TaskFilter.entries.forEach { item ->
                        FilterChip(selected = filter == item, onClick = { filter = item }, label = { Text(item.label) })
                    }
                }
            }
        }
        item {
            CommonFeedback(state)
            if (room.isStayRestricted()) Text("滞留期间可编辑草稿，结束后可领取和送审。")
        }
        if (tasks.isEmpty()) item {
            EmptyText(when {
                published.isEmpty() -> "主持人还没有发布任务。"
                search.isNotBlank() -> "没有匹配的任务。"
                filter == TaskFilter.DUE -> "未来 5 分钟内暂无待完成的任务截止。"
                filter == TaskFilter.MINE -> "还没有领取任务或保存草稿。"
                else -> "目前没有可参加的任务。"
            })
        }
        items(tasks, key = { it.id }) { task ->
            val review = reviews[task.id].orEmpty()
                .minByOrNull { listOf("approved", "pending", "draft", "rejected").indexOf(it.status).let { rank -> if (rank < 0) 9 else rank } }
            val due = task.endsAt?.let(MatchTime::format)
            val reward = task.rewardCardId?.let { id -> room.cards.firstOrNull { it.id == id }?.title ?: "卡片" }
            GameCard {
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.Top) {
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                        val classification = (listOf(task.category) + task.tags).filter(String::isNotBlank).joinToString(" · ")
                        if (classification.isNotBlank()) Text(classification, color = QuietInk, style = MaterialTheme.typography.labelMedium)
                        Text(task.title, style = MaterialTheme.typography.titleMedium)
                    }
                    Tag("${task.points} 分")
                }
                if (task.teamOnce) Text(if (task.teamTaken) "队友已送审或完成本题。" else "每队限一份通过的答案。", color = QuietInk)
                Text(task.prompt, style = MaterialTheme.typography.bodyLarge)
                task.estimatedMinutes?.let { Text("预计 $it 分钟", color = QuietInk, style = MaterialTheme.typography.bodyMedium) }
                if (due != null) Text(if (task.expired) "已于 $due 结束" else "$due 截止",
                    color = if (task.expired) QuietInk else Ink, style = MaterialTheme.typography.bodyMedium)
                if (reward != null) Text("卡片奖励 · $reward", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                if (task.hint != null) {
                    TaskHint(task.hint)
                } else if (room.canUnlockTaskHint(task)) {
                    if (hintCard == null) {
                        Text("可用提示卡解锁提示。请在「卡片」查看提示卡。", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    } else {
                        UnlockTaskHint(task, hintCard, canPlay && state.busy == null, model::unlockTaskHint)
                    }
                }
                review?.let { ReviewStatus(it.status) }
                if (task.id in recent) Tag("有本机草稿")
                when {
                    !task.claimed && task.eligible && !task.expired && canPlay ->
                        SecondaryAction("领取任务", { model.claim(task) }, Modifier.fillMaxWidth(), enabled = state.busy == null)
                    task.id in recent -> PrimaryAction("继续草稿", { model.editTask(task.id) },
                        Modifier.fillMaxWidth(), enabled = state.busy == null)
                    task.expired && due == null -> Tag("已截止", CanvasWhite, QuietInk)
                    task.expired && review == null -> Unit
                    !task.eligible -> Tag(if (task.teamTaken) "队友已提交" else "未分配给你", CanvasWhite, QuietInk)
                    review != null -> SecondaryAction("查看审核", { model.openReview(review) }, Modifier.fillMaxWidth(), enabled = state.busy == null)
                    task.claimed && room.phase in setOf(Phase.ACTIVE, Phase.PAUSED) ->
                        PrimaryAction("填写凭证", { model.editTask(task.id) }, Modifier.fillMaxWidth(), enabled = state.busy == null)
                    task.claimed -> Tag("已领取")
                }
            }
        }
    }
}

@Composable
private fun TaskHint(hint: String) {
    Column(verticalArrangement = Arrangement.spacedBy(3.dp)) {
        Text("任务提示", style = MaterialTheme.typography.labelLarge)
        Text(hint, style = MaterialTheme.typography.bodyLarge)
    }
}

@Composable
private fun UnlockTaskHint(task: GameTask, card: MarketCard, enabled: Boolean, unlock: (String, String) -> Unit) {
    var confirm by rememberSaveable(task.id, card.id) { mutableStateOf(false) }
    LaunchedEffect(enabled) {
        if (!enabled) confirm = false
    }
    SecondaryAction("使用提示卡", { confirm = true }, Modifier.fillMaxWidth(), enabled = enabled)
    if (confirm && enabled) {
        ConfirmDialog("解锁任务提示？", "消耗 1 张「${card.title}」，解锁「${task.title}」的提示。", "确认使用", { confirm = false }) {
            confirm = false
            unlock(task.id, card.id)
        }
    }
}

@Composable
internal fun ReviewCenter(modifier: Modifier, room: Room, state: PlayerState, model: PlayerModel, initialDrafts: Boolean = false) {
    var showDrafts by rememberSaveable(initialDrafts) { mutableStateOf(initialDrafts) }
    var deleteId by rememberSaveable { mutableStateOf<String?>(null) }
    val localIds = state.localDrafts.mapNotNull(ReviewDraft::id).toSet()
    val syncedDrafts = room.reviews.filter { it.status == "draft" && it.id !in localIds }
    val count = syncedDrafts.size + state.localDrafts.size
    val entries = (if (showDrafts) syncedDrafts else room.reviews.filter { it.status != "draft" })
        .sortedBy { when (it.status) { "rejected" -> 0; "pending" -> 1; else -> 2 } }
    LazyColumn(modifier.fillMaxWidth(), contentPadding = ContentPadding, verticalArrangement = Arrangement.spacedBy(12.dp)) {
        item {
            Column(verticalArrangement = Arrangement.spacedBy(7.dp)) {
                SectionTitle("审核")
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilterChip(selected = !showDrafts, onClick = { showDrafts = false }, label = { Text("审核记录") })
                    FilterChip(selected = showDrafts, onClick = { showDrafts = true }, label = { Text("草稿 ($count)") })
                }
            }
        }
        item { CommonFeedback(state) }
        if (showDrafts && state.localDrafts.isNotEmpty()) item { LocalDraftCards(state, model) }
        if (entries.isEmpty() && (!showDrafts || state.localDrafts.isEmpty())) {
            item { EmptyText(if (showDrafts) "暂无草稿。" else "任务、抓捕与购买申请的审核进度会显示在这里。") }
        }
        items(entries, key = Review::id) { review ->
            GameCard {
                Row(horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.Top, modifier = Modifier.fillMaxWidth()) {
                    Column(Modifier.weight(1f).padding(end = 10.dp), verticalArrangement = Arrangement.spacedBy(3.dp)) {
                        Text(review.title, style = MaterialTheme.typography.titleMedium)
                        Text(review.kind.reviewKindLabel(), color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    }
                    ReviewStatus(review.status)
                }
                review.targetId?.let { id -> room.players.firstOrNull { it.id == id }?.let { Text("报告对象 · ${it.nickname}") } }
                review.note?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
                if (review.delta != 0) Text("${if (review.delta > 0) "+" else ""}${review.delta} 分", style = MaterialTheme.typography.labelLarge)
                if (showDrafts) {
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
                        PrimaryAction("编辑草稿", { model.openReview(review) }, Modifier.weight(1f), enabled = state.busy == null)
                        SecondaryAction("删除", { deleteId = review.id }, enabled = state.busy == null &&
                            room.phase in setOf(Phase.WAITING, Phase.ACTIVE, Phase.PAUSED))
                    }
                } else {
                    SecondaryAction("查看详情", { model.openReview(review) }, Modifier.fillMaxWidth(), enabled = state.busy == null)
                }
            }
        }
    }
    room.reviews.firstOrNull { it.id == deleteId }?.let { review ->
        ConfirmDialog("删除这份草稿？", review.title, "删除", { deleteId = null }) {
            deleteId = null
            model.deleteDraft(review)
        }
    }
}

@Composable
internal fun LocalDraftCards(state: PlayerState, model: PlayerModel) {
    var deleting by rememberSaveable { mutableStateOf<String?>(null) }
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        state.localDrafts.forEach { draft ->
            GameCard {
                Text(draft.title, style = MaterialTheme.typography.titleMedium)
                Text(if (draft.hasPhoto) "本机草稿 · 附有照片" else "本机草稿", color = QuietInk)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    PrimaryAction("继续编辑", { model.openLocalDraft(draft) }, Modifier.weight(1f), enabled = state.busy == null)
                    SecondaryAction("删除", { deleting = draft.key }, enabled = state.busy == null)
                }
            }
        }
    }
    state.localDrafts.firstOrNull { it.key == deleting }?.let { draft ->
        ConfirmDialog("删除本机草稿？", draft.title, "删除", { deleting = null }) {
            deleting = null
            model.deleteLocalDraft(draft)
        }
    }
}

@Composable
internal fun ReviewEditor(room: Room?, state: PlayerState, editor: ReviewEditorState, model: PlayerModel) {
    val busy = state.busy != null
    val editable = (editor.status == null || editor.status in EDITABLE_REVIEW_STATUSES) &&
        editor.kind in setOf("task", "capture", "purchase") &&
        (room == null || room.phase in setOf(Phase.WAITING, Phase.ACTIVE, Phase.PAUSED))
    val photoPicker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri != null) model.setPhoto(uri)
    }
    var cameraFile by rememberSaveable { mutableStateOf<String?>(null) }
    val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { taken ->
        cameraFile?.let { model.finishCameraPhoto(it, taken) }
        cameraFile = null
    }
    val takePhoto = {
        model.prepareCameraPhoto()?.let { (name, uri) ->
            cameraFile = name
            try {
                camera.launch(uri)
            } catch (_: ActivityNotFoundException) {
                cameraFile = null
                model.finishCameraPhoto(name, false)
                model.locationError("没有可用的相机，请选择已有照片。")
            }
        }
        Unit
    }
    BackHandler { if (!busy) model.closeEditor() }
    Column(Modifier.fillMaxSize()) {
        DetailHeader(editor.kind.reviewKindLabel(), model::closeEditor, backEnabled = !busy)
        LocationQuickStatus(room, model)
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(ContentPadding),
            verticalArrangement = Arrangement.spacedBy(14.dp)) {
            GameCard {
                Text(editor.title, style = MaterialTheme.typography.headlineMedium)
                editor.status?.let { ReviewStatus(it) }
                room?.tasks?.firstOrNull { it.id == editor.taskId }?.let { task ->
                    Text(task.prompt)
                    task.hint?.let { TaskHint(it) }
                }
                editor.note?.let { Feedback("审核意见 · $it", error = editor.status == "rejected") }
                if (editor.kind == "score") {
                    room?.reviews?.firstOrNull { it.id == editor.id && it.delta != 0 }?.let { score ->
                        Text("${if (score.delta > 0) "+" else ""}${score.delta} 分", style = MaterialTheme.typography.titleMedium)
                    }
                }
                if (editor.kind == "purchase") {
                    room?.cards?.firstOrNull { it.id == editor.cardId }?.let {
                        Text(it.description)
                        Text("${it.price} 分 · ${it.status.cardStatusLabel()}", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    }
                }
            }
            CommonFeedback(state)
            if (editor.kind in setOf("task", "capture")) {
                GameCard {
                    if (editor.kind == "capture") {
                        val allEligible = room?.players.orEmpty().filter { it.active && it.role == Role.HUMAN }
                        val target = room?.players?.firstOrNull { it.id == editor.targetId }
                        if (editable) {
                            Text("被抓到的人队玩家", style = MaterialTheme.typography.titleMedium)
                            if (room != null) TargetMenu(target, allEligible, !busy, model::chooseCaptureTarget)
                            else Text("恢复连接后可核对抓捕对象。", color = QuietInk)
                        } else if (target != null) {
                            Text("报告对象 · ${target.nickname}", style = MaterialTheme.typography.titleMedium)
                        }
                    }
                    if (editable) {
                        OutlinedTextField(
                            value = editor.answer, onValueChange = model::setAnswer,
                            label = { Text(if (editor.kind == "capture") "补充说明（可选）" else "任务凭证") },
                            modifier = Modifier.fillMaxWidth(), minLines = 3, maxLines = 8, enabled = !busy,
                            shape = ButtonShape, supportingText = { Text("${editor.answer.unicodeLength()} / 1000") }
                        )
                    } else if (editor.answer.isNotBlank()) Text(editor.answer, style = MaterialTheme.typography.bodyLarge)
                    if (editable || editor.hasPhoto || editor.photoLoading) {
                        Text(if (editor.kind == "capture" && editable) "照片（提交必填）" else if (editable) "照片（可选）" else "凭证照片",
                            style = MaterialTheme.typography.titleMedium)
                    }
                    val photo = editor.photo
                    if (photo != null) {
                        val bitmap = remember(photo) { BitmapFactory.decodeByteArray(photo, 0, photo.size)?.asImageBitmap() }
                        if (bitmap != null) Image(bitmap, contentDescription = "审核凭证照片",
                            modifier = Modifier.fillMaxWidth().aspectRatio(1.6f).clip(ButtonShape), contentScale = ContentScale.Fit)
                    }
                    Feedback(editor.photoError, error = true)
                    if (editable) {
                        if (editor.hasPhoto) SecondaryAction("移除照片", model::removePhoto, Modifier.fillMaxWidth(), enabled = !busy)
                        SecondaryAction("拍摄凭证照片", takePhoto, Modifier.fillMaxWidth(), enabled = !busy && !editor.photoLoading)
                        SecondaryAction(
                            if (editor.photoLoading) "正在处理照片…" else "从相册选择",
                            { photoPicker.launch(PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly)) },
                            Modifier.fillMaxWidth(), enabled = !busy && !editor.photoLoading
                        )
                    }
                }
            }
            if (editable) {
                val online = room != null && state.syncProblem == null
                val canSubmit = room != null && editor.canSubmit(room)
                if (editor.dirty) {
                    Text("改动已保存到本机。", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                }
                if (!online) {
                    Feedback("恢复连接后，手动提交审核或同步草稿。", error = false)
                    SecondaryAction("重试连接", model::refresh, Modifier.fillMaxWidth(), enabled = !busy)
                }
                if (canSubmit || editor.status != "pending") {
                    PrimaryAction(
                        state.busy ?: "提交审核", { model.saveReview(submit = true) }, Modifier.fillMaxWidth(),
                        enabled = canSubmit && online && !editor.photoLoading, busy = busy
                    )
                    if (online && !canSubmit) {
                        val detail = when {
                            room?.phase != Phase.ACTIVE -> "比赛进行中可以提交。"
                            editor.kind == "capture" -> "提交前请选择仍在比赛的人队玩家，并保存凭证照片。"
                            editor.kind == "task" -> "提交前请领取可参加的任务，并保存文字凭证。"
                            else -> "请检查卡片状态和个人积分。"
                        }
                        Text(detail, color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    }
                }
                if (editor.dirty || editor.status in setOf("pending", "rejected")) {
                    val label = if (editor.status == "pending") "撤回审核并同步草稿" else "将草稿同步到房间"
                    SecondaryAction(label, { model.saveReview(submit = false) }, Modifier.fillMaxWidth(),
                        enabled = online && !busy && !editor.photoLoading)
                }
            }
        }
    }
}

@Composable
private fun TargetMenu(target: Player?, targets: List<Player>, enabled: Boolean, select: (String) -> Unit) {
    var expanded by remember { mutableStateOf(false) }
    androidx.compose.foundation.layout.Box {
        SecondaryAction(target?.nickname ?: "选择玩家", { expanded = true }, Modifier.fillMaxWidth(),
            enabled = enabled && targets.isNotEmpty())
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            targets.forEach { player ->
                DropdownMenuItem(text = { Text(player.nickname) }, onClick = {
                    expanded = false
                    select(player.id)
                })
            }
        }
    }
}

@Composable
internal fun DetailHeader(title: String, onBack: () -> Unit, backEnabled: Boolean = true) {
    Row(Modifier.fillMaxWidth().padding(start = 6.dp, end = 18.dp, top = 6.dp, bottom = 6.dp),
        verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = onBack, enabled = backEnabled) {
            Icon(Icons.AutoMirrored.Outlined.ArrowBack, contentDescription = "返回")
        }
        Text(title, style = MaterialTheme.typography.titleLarge)
    }
    HorizontalDivider(color = Line)
}

@Composable
internal fun EmptyText(text: String) {
    Text(text, color = QuietInk, style = MaterialTheme.typography.bodyLarge, modifier = Modifier.padding(vertical = 12.dp))
}

@Composable
internal fun ReviewStatus(status: String) {
    val color = when (status) {
        "rejected" -> ErrorPaper to ErrorInk
        "draft", "closed" -> CanvasWhite to QuietInk
        else -> LimePaper to Ink
    }
    Tag(status.reviewStatusLabel(), color.first, color.second)
}

internal fun String.reviewStatusLabel(): String = when (this) {
    "draft" -> "草稿"
    "pending" -> "待审核"
    "approved" -> "已通过"
    "confirmed" -> "已确认"
    "rejected" -> "已退回"
    "closed" -> "已关闭"
    else -> "状态未知"
}

private fun String.reviewKindLabel(): String = when (this) {
    "task" -> "任务凭证"
    "capture" -> "抓捕报告"
    "purchase" -> "购买申请"
    "score" -> "计分记录"
    else -> "审核详情"
}
