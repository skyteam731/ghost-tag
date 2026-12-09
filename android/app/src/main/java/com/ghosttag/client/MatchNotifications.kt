package com.ghosttag.client

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import java.time.Instant
import org.json.JSONArray
import org.json.JSONObject

internal data class MatchHistoryEntry(
    val id: String, val title: String, val body: String, val destination: String, val target: String?, val at: Instant
)

internal class MatchNotifications(private val context: Context) {
    private val manager = context.getSystemService(NotificationManager::class.java)
    private val preferences = context.getSharedPreferences("match_history", Context.MODE_PRIVATE)

    fun enabled() = manager.areNotificationsEnabled()

    fun history(session: Session): List<MatchHistoryEntry> = runCatching {
        val rows = JSONArray(preferences.getString(key(session), "[]"))
        List(rows.length()) { index ->
            rows.getJSONObject(index).run {
                MatchHistoryEntry(getString("id"), getString("title"), getString("body"), getString("destination"),
                    optString("target").takeIf(String::isNotEmpty), Instant.parse(getString("at")))
            }
        }
    }.getOrDefault(emptyList())

    fun clear(session: Session) {
        history(session).forEach { manager.cancel(notificationId(session, it.id)) }
        preferences.edit().remove(key(session)).apply()
    }

    fun compare(session: Session, previous: Room?, latest: Room): List<MatchHistoryEntry> {
        val recorded = history(session)
        if (previous != null && previous.revision >= latest.revision) return recorded
        val events = mutableListOf<MatchHistoryEntry>()
        fun add(key: String, title: String, body: String, destination: String, target: String? = null, at: Instant = latest.serverNow) {
            events += MatchHistoryEntry(key, title, body, destination, target, at)
        }
        if (previous != null && previous.phase != latest.phase) {
            val phaseKey = "phase:${latest.revision}:${latest.phase.name}"
            when (latest.phase) {
                Phase.ACTIVE -> add(phaseKey, if (previous.phase == Phase.PAUSED) "比赛已恢复" else "比赛开始了",
                    "打开赛况查看分队和剩余时间。", "GAME")
                Phase.PAUSED -> add(phaseKey, "主持人暂停了比赛", "打开赛况查看最新状态。", "GAME")
                Phase.ENDED -> add(phaseKey, "比赛已结束", "打开赛况查看最终计分和结果。", "GAME")
                Phase.SETTLING -> add(phaseKey, "比赛结算中", "主持人正在核对抓捕报告。", "GAME")
                else -> Unit
            }
        } else if (previous != null && latest.viewer.role != previous.viewer.role) {
            add("role:${latest.revision}", "你的阵营已更新", "打开房间查看身份和队友。", "PLAYERS")
        }
        latest.notices.filter { notice -> previous?.notices?.none { it.id == notice.id } != false }.forEach { notice ->
            add("notice:${notice.id}", "主持人公告", "打开原公告查看内容与附件。", "GAME", notice.id,
                notice.createdAt ?: latest.serverNow)
        }
        val oldReviews = previous?.reviews.orEmpty().associateBy(Review::id)
        latest.reviews.filter { review ->
            oldReviews[review.id]?.status != review.status && review.status in DECISIONS
        }.forEach { review ->
            val revisionKey = if (previous != null && oldReviews.containsKey(review.id)) latest.revision.toString() else ""
            val suffix = if (revisionKey.isEmpty()) "" else ":$revisionKey"
            val base = "review:${review.id}:${review.status}"
            if (previous != null || recorded.none { it.id == base || it.id.startsWith("$base:") }) {
                add(base + suffix, "${review.title} · ${review.status.reviewStatusLabel()}",
                    "打开审核查看处理结果。", "REVIEW", review.id)
            }
        }
        if (latest.phase == Phase.ACTIVE && previous?.phase == Phase.ACTIVE) {
            val open = previous.tasks.filter { it.published && it.eligible && !it.expired }.map(GameTask::id).toSet()
            val new = latest.tasks.filter { it.published && it.eligible && !it.expired && it.id !in open }
            new.forEach { task -> add("task:${task.id}", "新任务已发布", task.title, "TASKS", task.id) }
        }
        latest.penalties.filter { zone ->
            zone.status == "active" && previous?.penalties?.none { it.id == zone.id && it.status == "active" } != false
        }.forEach { zone ->
            add("penalty:${zone.id}", "有新的区域限制", "打开位置共享查看范围与剩余时间。", "LOCATION", zone.id)
        }
        val existing = recorded.map(MatchHistoryEntry::id).toSet()
        val added = events.filterNot { it.id in existing }
        if (added.isEmpty()) return recorded
        val combined = (added + recorded).sortedByDescending(MatchHistoryEntry::at).take(60)
        val json = JSONArray()
        combined.forEach { item ->
            json.put(JSONObject().put("id", item.id).put("title", item.title).put("body", item.body)
                .put("destination", item.destination).put("target", item.target).put("at", item.at.toString()))
        }
        preferences.edit().putString(key(session), json.toString()).apply()
        if (previous != null && enabled()) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL, "比赛通知", NotificationManager.IMPORTANCE_DEFAULT))
            val recent = added.sortedByDescending(MatchHistoryEntry::at)
            recent.take(4).forEach { notify(session, it) }
        }
        return combined
    }

    private fun notify(session: Session, entry: MatchHistoryEntry) {
        val id = notificationId(session, entry.id)
        val intent = Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
            .putExtra("destination", entry.destination).putExtra("target", entry.target).putExtra("roomCode", session.code)
        val click = PendingIntent.getActivity(context, id, intent, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val notification = Notification.Builder(context, CHANNEL)
            .setSmallIcon(R.drawable.ic_notification).setContentTitle(entry.title).setContentText(entry.body)
            .setStyle(Notification.BigTextStyle().bigText(entry.body)).setAutoCancel(true).setContentIntent(click)
            .setOnlyAlertOnce(true).setVisibility(Notification.VISIBILITY_PRIVATE).build()
        manager.notify(id, notification)
    }

    private fun key(session: Session) = secureHash(session.playerId)

    private fun notificationId(session: Session, event: String) = "${session.playerId}:$event".hashCode()

    private companion object {
        const val CHANNEL = "ghosttag-match"
        val DECISIONS = setOf("approved", "rejected", "confirmed", "closed")
    }
}

@Composable
internal fun MatchHistory(entries: List<MatchHistoryEntry>, onBack: () -> Unit, onOpen: (MatchHistoryEntry) -> Unit) {
    BackHandler(onBack = onBack)
    Column(Modifier.fillMaxSize()) {
        DetailHeader("本机消息记录", onBack)
        LazyColumn(Modifier.fillMaxSize(), contentPadding = ContentPadding, verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item { Text("应用同步到的比赛消息会保存在这里。", color = QuietInk, style = MaterialTheme.typography.bodyMedium) }
            if (entries.isEmpty()) item { EmptyText("暂无消息。") }
            items(entries, key = MatchHistoryEntry::id) { entry ->
                GameCard {
                    Text(MatchTime.format(entry.at), color = QuietInk, style = MaterialTheme.typography.labelMedium)
                    Text(entry.title, style = MaterialTheme.typography.titleMedium)
                    Text(entry.body)
                    SecondaryAction("打开详情", { onOpen(entry) }, Modifier.fillMaxWidth())
                }
            }
        }
    }
}
