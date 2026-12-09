package com.ghosttag.client

import android.content.Context
import android.location.Location
import java.time.Instant
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject

internal enum class LocationIssue(val label: String) {
    WAITING_FIX("等待可用定位，请检查系统定位信号。"),
    PERMISSION("没有系统定位权限。"),
    NETWORK("暂未收到服务器确认，请检查网络。"),
    NOT_ACCEPTED("房间暂未接受位置，请同步赛况。")
}

internal data class LocationDelivery(
    val playerId: String? = null,
    val lastSent: Instant? = null,
    val sentMode: String? = null,
    val issue: LocationIssue? = null,
    val pendingStop: Set<String> = emptySet(),
    val stopping: Boolean = false,
    val ownPublicPosition: Position? = null
)

internal object LocationReports {
    private val updates = MutableStateFlow(LocationDelivery())
    val state = updates.asStateFlow()
    val consentLock = Mutex()

    fun load(context: Context, session: Session) {
        val prefs = preferences(context)
        val key = secureHash(session.playerId)
        val timestamp = prefs.getLong("$key.time", 0L)
        updates.value = LocationDelivery(session.playerId,
            timestamp.takeIf { it > 0 }?.let(Instant::ofEpochMilli), prefs.getString("$key.mode", null),
            pendingStop = prefs.getStringSet("$key.pending", emptySet()).orEmpty().toSet())
    }

    fun success(context: Context, session: Session, mode: String, location: Location) {
        if (mode == LocationSharingService.PENALTY) return
        val current = forSession(context, session)
        if (current.pendingStop.isNotEmpty()) return
        val sentAt = Instant.now()
        val key = secureHash(session.playerId)
        preferences(context).edit().putLong("$key.time", sentAt.toEpochMilli()).putString("$key.mode", mode).apply()
        val own = if (mode == LiveReportMode.PUBLIC.wireValue) Position(session.playerId, "",
            location.latitude, location.longitude, location.accuracy.toDouble(), Instant.ofEpochMilli(location.time)) else null
        updates.value = current.copy(lastSent = sentAt, sentMode = mode, issue = null, ownPublicPosition = own)
    }

    fun issue(context: Context, session: Session, issue: LocationIssue) {
        val current = forSession(context, session)
        if (current.pendingStop.isEmpty()) updates.value = current.copy(issue = issue)
    }

    fun queueStop(context: Context, session: Session, scopes: Set<String>) {
        val current = forSession(context, session)
        val pending = current.pendingStop + scopes
        preferences(context).edit().putStringSet("${secureHash(session.playerId)}.pending", pending).apply()
        updates.value = current.copy(pendingStop = pending, ownPublicPosition = null, issue = null)
    }

    fun isStopped(context: Context, session: Session, serviceMode: String): Boolean {
        val pending = forSession(context, session).pendingStop
        return when (serviceMode) {
            LocationSharingService.LIVE_REPORTING -> LiveLocationConsent.STOP.wireValue in pending
            LocationSharingService.PENALTY -> LocationSharingService.PENALTY in pending
            else -> "auto" in pending || "public" in pending
        }
    }

    suspend fun sendStops(context: Context, session: Session, api: RoomApi) {
        val current = forSession(context, session)
        if (current.stopping || current.pendingStop.isEmpty()) return
        updates.value = current.copy(stopping = true)
        try {
            consentLock.withLock {
                for (scope in forSession(context, session).pendingStop) {
                    val body = JSONObject().put("enabled", false)
                    if (scope != "auto") body.put("scope", scope)
                    api.mutate(session, listOf("v2", "location", "consent"), body, UUID.randomUUID().toString())
                    val latest = forSession(context, session)
                    val remaining = latest.pendingStop - scope
                    preferences(context).edit().putStringSet("${secureHash(session.playerId)}.pending", remaining).apply()
                    updates.value = latest.copy(pendingStop = remaining)
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } finally {
            if (updates.value.playerId == session.playerId) updates.value = updates.value.copy(stopping = false)
        }
    }

    fun clear(context: Context, session: Session) {
        val key = secureHash(session.playerId)
        preferences(context).edit().remove("$key.time").remove("$key.mode").remove("$key.pending").apply()
        if (updates.value.playerId == session.playerId) updates.value = LocationDelivery()
    }

    fun roomEnded(context: Context, session: Session) {
        val status = forSession(context, session)
        preferences(context).edit().remove("${secureHash(session.playerId)}.pending").apply()
        updates.value = status.copy(pendingStop = emptySet(), stopping = false, ownPublicPosition = null, issue = null)
    }

    private fun forSession(context: Context, session: Session): LocationDelivery {
        if (updates.value.playerId != session.playerId) load(context, session)
        return updates.value
    }

    private fun preferences(context: Context) = context.getSharedPreferences("location_delivery", Context.MODE_PRIVATE)
}
