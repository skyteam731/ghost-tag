package com.ghosttag.client

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import java.time.Duration
import java.time.Instant

internal fun Room.canShowMatchPlan() = viewer.active && planEvents != null &&
    (phase == Phase.WAITING || phase == Phase.ACTIVE || phase == Phase.PAUSED)

internal fun Room.matchPlanGroups() = planEvents.orEmpty().groupBy(PlanEvent::minute).toSortedMap()

internal fun Room.estimatedPlanStart(event: PlanEvent): Instant? =
    if (phase == Phase.ACTIVE) event.startsAt ?: serverNow.plusSeconds(event.inSeconds.toLong()) else null

private fun Room.planOffsetMillis(event: PlanEvent): Long =
    if (phase == Phase.ACTIVE && event.startsAt != null) {
        Duration.between(serverNow, event.startsAt).toMillis()
    } else event.inSeconds * 1_000L

internal fun Room.planRemainingMillis(event: PlanEvent, elapsedMillis: Long): Long {
    val elapsed = if (phase == Phase.ACTIVE) elapsedMillis else 0L
    return (planOffsetMillis(event) - elapsed).coerceAtLeast(0L)
}

internal fun Room.planTimingText(event: PlanEvent, elapsedMillis: Long): String? {
    val remaining = planRemainingMillis(event, elapsedMillis)
    val time = remainingTimeText((remaining + 999L) / 1_000L)
    return when (phase) {
        Phase.WAITING -> if (remaining == 0L) "等待开赛" else "开赛后 $time"
        Phase.ACTIVE -> if (remaining == 0L) "已到计划时间，等待同步" else "还有 $time"
        Phase.PAUSED -> if (remaining == 0L) "比赛已暂停，恢复后同步" else "已暂停 · 恢复后还有 $time"
        else -> null
    }
}

internal fun Room.nextPlanRefreshDelayMillis(elapsedMillis: Long): Long? {
    if (phase != Phase.ACTIVE || !viewer.active) return null
    val next = planEvents?.let { events -> events.minOfOrNull { planOffsetMillis(it) } }
        ?: nextWave?.inSeconds?.times(1_000L)?.takeIf { planEvents == null }
        ?: return null
    return if (next <= 0L) 5_000L else (next - elapsedMillis).coerceAtLeast(100L)
}

@Composable
internal fun MatchPlanPreview(room: Room, elapsedMillis: Long, onPlan: () -> Unit) {
    val upcoming = remember(room.planEvents) { room.matchPlanGroups().entries.firstOrNull() }
    GameCard {
        SectionTitle("近期计划")
        if (upcoming == null) {
            Text("暂无后续计划。", color = QuietInk)
        } else {
            PlanGroupContents(room, upcoming.value, elapsedMillis, preview = true)
            SecondaryAction("查看比赛计划", onPlan, Modifier.fillMaxWidth())
        }
    }
}

@Composable
internal fun MatchPlanScreen(room: Room, state: PlayerState, onBack: () -> Unit) {
    val elapsedMillis = roomElapsedMillis(room.phase, state.roomReceivedAt)
    val groups = remember(room.planEvents) { room.matchPlanGroups().entries.toList() }
    BackHandler(onBack = onBack)
    Column(Modifier.fillMaxSize()) {
        DetailHeader("比赛计划", onBack)
        LazyColumn(Modifier.fillMaxSize(), contentPadding = ContentPadding,
            verticalArrangement = Arrangement.spacedBy(14.dp)) {
            state.syncProblem?.let { problem -> item { Feedback(problem, error = true) } }
            if (groups.isEmpty()) item { EmptyText("暂无后续计划。") }
            items(groups, key = { it.key }) { group ->
                GameCard { PlanGroupContents(room, group.value, elapsedMillis, preview = false) }
            }
        }
    }
}

@Composable
private fun PlanGroupContents(room: Room, events: List<PlanEvent>, elapsedMillis: Long, preview: Boolean) {
    val next = events.minBy { room.planRemainingMillis(it, elapsedMillis) }
    val minute = next.minute
    Text(if (minute == 0) "开赛时" else "比赛第 $minute 分钟", style = MaterialTheme.typography.titleMedium)
    room.planTimingText(next, elapsedMillis)?.let { Text(it, style = MaterialTheme.typography.bodyMedium) }
    room.estimatedPlanStart(next)?.takeIf { room.planRemainingMillis(next, elapsedMillis) > 0L }?.let {
        Text("预计 ${MatchTime.format(it)}（当地时间）", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
    }
    if (room.phase == Phase.ACTIVE && room.planRemainingMillis(next, elapsedMillis) == 0L) return
    events.forEach { event ->
        HorizontalDivider(color = Line)
        PlanEventContents(event, preview)
    }
}

@Composable
private fun PlanEventContents(event: PlanEvent, preview: Boolean) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        val label = event.taskCount?.takeIf { event.kind == PlanKind.TASKS }?.let {
            "${event.kind.label} · $it 项"
        } ?: event.kind.label
        Text(label, style = MaterialTheme.typography.labelLarge)
        event.title?.let { Text(it, style = MaterialTheme.typography.titleMedium) }
        event.note?.let {
            Text(it, color = QuietInk, maxLines = if (preview) 3 else Int.MAX_VALUE, overflow = TextOverflow.Ellipsis)
        }
        if (!preview && event.details.isNotEmpty()) {
            var expanded by rememberSaveable(event.minute, event.kind) { mutableStateOf(false) }
            SecondaryAction(if (expanded) "收起题目预告" else "展开题目预告", { expanded = !expanded }, Modifier.fillMaxWidth())
            if (expanded) {
                Text("题目仅供预告，发布后才能领取。", color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                event.details.forEach { task ->
                    HorizontalDivider(color = Line)
                    Text(task.title, style = MaterialTheme.typography.titleMedium)
                    val metadata = listOfNotNull(
                        task.category.takeIf(String::isNotBlank),
                        task.rewardCardTitle?.let { "奖励卡片 $it" } ?: "奖励 ${task.points} 分",
                        task.estimatedMinutes?.let { "预计 $it 分钟" },
                        task.durationMinutes?.let { "发布后限时 $it 分钟" },
                        "每队限一份通过的答案".takeIf { task.teamOnce }
                    )
                    Text(metadata.joinToString(" · "), color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                    if (task.prompt.isNotBlank()) Text(task.prompt)
                }
            }
        }
    }
}
