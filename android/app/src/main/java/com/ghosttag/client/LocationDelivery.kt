package com.ghosttag.client

import android.content.Context
import android.content.SharedPreferences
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

private const val WINDOW_EXIT_PREFIX = "liveJoin:"

internal fun windowExitScope(windowId: String?): String = WINDOW_EXIT_PREFIX + windowId.orEmpty()

private fun String.isWindowExit(): Boolean = startsWith(WINDOW_EXIT_PREFIX)

internal data class LocationDelivery(
    val playerId: String? = null,
    val lastSent: Instant? = null,
    val sentMode: String? = null,
    val issue: LocationIssue? = null,
    val pendingStop: Set<String> = emptySet(),
    val stopping: Boolean = false,
    val ownPublicPosition: Position? = null,
    val acceptedStops: Set<String> = emptySet()
) {
    val sharingStopPending: Boolean get() = pendingStop.any { it != LocationSharingService.PENALTY && !it.isWindowExit() }
    val retryableStopPending: Boolean get() = pendingStop.any { it != windowExitScope(null) }

    fun windowExitPending(windowId: String?): Boolean = windowExitScope(windowId) in pendingStop
}

internal object LocationReports {
    private val updates = MutableStateFlow(LocationDelivery())
    val state = updates.asStateFlow()
    val consentLock = Mutex()
    val penaltyConsentLock = Mutex()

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
        if (current.sharingStopPending) return
        val sentAt = Instant.now()
        val key = secureHash(session.playerId)
        preferences(context).edit().putLong("$key.time", sentAt.toEpochMilli()).putString("$key.mode", mode).apply()
        val own = if (mode == LiveReportMode.PUBLIC.wireValue) Position(session.playerId, "",
            location.latitude, location.longitude, location.accuracy.toDouble(), Instant.ofEpochMilli(location.time)) else null
        updates.value = current.copy(lastSent = sentAt, sentMode = mode, issue = null, ownPublicPosition = own)
    }

    fun issue(context: Context, session: Session, issue: LocationIssue) {
        val current = forSession(context, session)
        if (!current.sharingStopPending) updates.value = current.copy(issue = issue)
    }

    fun queueStop(context: Context, session: Session, scopes: Set<String>) {
        val current = forSession(context, session)
        val pending = current.pendingStop + scopes
        preferences(context).edit().putStringSet("${secureHash(session.playerId)}.pending", pending).apply()
        val stopsSharing = scopes.any { it != LocationSharingService.PENALTY }
        updates.value = current.copy(pendingStop = pending,
            ownPublicPosition = current.ownPublicPosition.takeUnless { stopsSharing }, issue = current.issue.takeUnless { stopsSharing })
    }

    fun isStopped(context: Context, session: Session, serviceMode: String): Boolean {
        val current = forSession(context, session)
        return if (serviceMode == LocationSharingService.PENALTY) serviceMode in current.pendingStop else current.sharingStopPending
    }

    suspend fun sendStops(context: Context, session: Session, api: RoomApi, tryLegacyExit: Boolean = false): Boolean {
        val current = forSession(context, session)
        val scopes = current.pendingStop.filter { it !in current.acceptedStops && (tryLegacyExit || it != windowExitScope(null)) }
        if (current.stopping || scopes.isEmpty()) return false
        updates.value = current.copy(stopping = true)
        val prefs = preferences(context)
        val key = secureHash(session.playerId)
        var delivered = false
        try {
            for (scope in scopes) {
                val lock = if (scope == LocationSharingService.PENALTY) penaltyConsentLock else consentLock
                lock.withLock {
                    if (updates.value.playerId != session.playerId || scope !in updates.value.pendingStop) return@withLock
                    val body = JSONObject().put("enabled", false)
                    if (scope.isWindowExit()) {
                        body.put("scope", LiveLocationConsent.JOIN.wireValue)
                        scope.removePrefix(WINDOW_EXIT_PREFIX).takeIf(String::isNotEmpty)?.let { body.put("windowId", it) }
                    } else if (scope != "auto") {
                        body.put("scope", scope)
                    }
                    val keyName = "$key.stop.$scope"
                    val requestKey = prefs.getString(keyName, null) ?: UUID.randomUUID().toString().also {
                        prefs.edit().putString(keyName, it).apply()
                    }
                    try {
                        api.mutate(session, listOf("v2", "location", "consent"), body, requestKey)
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (_: Exception) {
                        return@withLock
                    }
                    delivered = true
                    val latest = updates.value
                    if (latest.playerId != session.playerId || scope !in latest.pendingStop) return@withLock
                    // An HTTP acknowledgement can arrive before the room refresh.
                    if (scope.isWindowExit() || scope == LiveLocationConsent.STOP.wireValue) {
                        updates.value = latest.copy(acceptedStops = latest.acceptedStops + scope)
                        return@withLock
                    }
                    val remaining = latest.pendingStop - scope
                    prefs.edit().putStringSet("$key.pending", remaining).remove(keyName).apply()
                    updates.value = latest.copy(pendingStop = remaining)
                }
            }
        } finally {
            if (updates.value.playerId == session.playerId) updates.value = updates.value.copy(stopping = false)
        }
        return delivered
    }

    fun reconcileStops(context: Context, session: Session, room: Room) {
        val current = forSession(context, session)
        val activeScope = windowExitScope(room.liveWindowId).takeIf { room.locationSharing.publicActive }
        val expired = current.pendingStop.filter { scope ->
            when {
                scope.isWindowExit() -> scope != activeScope ||
                    (!room.liveLocationJoined && (room.liveLocationEligible || scope in current.acceptedStops))
                scope == LiveLocationConsent.STOP.wireValue -> scope in current.acceptedStops && !room.liveAutoConsent &&
                    !room.liveLocationJoined && !room.locationConsent && !room.publicLocationConsent &&
                    room.positions.none { it.playerId == session.playerId }
                else -> false
            }
        }.toSet()
        discardStops(context, session, expired)
    }

    fun discardStops(context: Context, session: Session, scopes: Set<String>) {
        val current = forSession(context, session)
        val removed = current.pendingStop.intersect(scopes)
        if (removed.isEmpty()) return
        val key = secureHash(session.playerId)
        val remaining = current.pendingStop - removed
        preferences(context).edit().putStringSet("$key.pending", remaining).clearStopKeys(key, removed).apply()
        updates.value = current.copy(pendingStop = remaining, acceptedStops = current.acceptedStops - removed)
    }

    fun clearPublicPosition(session: Session) {
        val current = updates.value
        if (current.playerId == session.playerId && current.ownPublicPosition != null) {
            updates.value = current.copy(ownPublicPosition = null)
        }
    }

    fun clear(context: Context, session: Session) {
        val key = secureHash(session.playerId)
        val scopes = forSession(context, session).pendingStop
        preferences(context).edit().remove("$key.time").remove("$key.mode").remove("$key.pending").clearStopKeys(key, scopes).apply()
        if (updates.value.playerId == session.playerId) updates.value = LocationDelivery()
    }

    fun roomEnded(context: Context, session: Session) {
        val status = forSession(context, session)
        val key = secureHash(session.playerId)
        preferences(context).edit().remove("$key.pending").clearStopKeys(key, status.pendingStop).apply()
        updates.value = status.copy(pendingStop = emptySet(), stopping = false, ownPublicPosition = null, issue = null,
            acceptedStops = emptySet())
    }

    private fun forSession(context: Context, session: Session): LocationDelivery {
        if (updates.value.playerId != session.playerId) load(context, session)
        return updates.value
    }

    private fun preferences(context: Context) = context.getSharedPreferences("location_delivery", Context.MODE_PRIVATE)

    private fun SharedPreferences.Editor.clearStopKeys(key: String, scopes: Set<String>) = apply {
        scopes.forEach { remove("$key.stop.$it") }
    }
}
