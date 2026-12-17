package com.ghosttag.client

import android.Manifest
import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.location.Location
import android.location.LocationManager
import android.os.CancellationSignal
import android.os.IBinder
import android.os.SystemClock
import java.time.Duration
import java.time.Instant
import java.util.UUID
import kotlin.coroutines.resume
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch
import kotlinx.coroutines.job
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject

internal fun Context.hasLocationPermission(precise: Boolean = false): Boolean =
    checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED ||
        (!precise && checkSelfPermission(Manifest.permission.ACCESS_COARSE_LOCATION) == PackageManager.PERMISSION_GRANTED)

@SuppressLint("MissingPermission")
internal suspend fun currentPlayerLocation(
    context: Context,
    precise: Boolean = false,
    lowPower: Boolean = false,
    maxAgeMillis: Long = 12_000L
): Location? {
    if (!context.hasLocationPermission(precise)) throw SecurityException("Location permission absent")
    val manager = context.getSystemService(LocationManager::class.java)
    if (!manager.isLocationEnabled) return null
    val fine = context.hasLocationPermission(precise = true)
    val candidates = if (precise) listOf(LocationManager.FUSED_PROVIDER, LocationManager.GPS_PROVIDER) else
        listOf(LocationManager.FUSED_PROVIDER, LocationManager.NETWORK_PROVIDER) + listOfNotNull(LocationManager.GPS_PROVIDER.takeIf { fine })
    val available = candidates.filter { it in manager.allProviders && manager.isProviderEnabled(it) }
    val providers = if (lowPower) available.take(1) else available
    fun Location.usable() = hasAccuracy() && accuracy in 0f..5000f && (!precise || accuracy <= 30f) &&
        (SystemClock.elapsedRealtimeNanos() - elapsedRealtimeNanos) in 0L..(maxAgeMillis * 1_000_000)
    return withTimeoutOrNull(9_000) {
        suspendCancellableCoroutine { continuation ->
            val signal = CancellationSignal()
            var remaining = providers.size
            if (remaining == 0) continuation.resume(null)
            continuation.invokeOnCancellation { signal.cancel() }
            providers.forEach { provider ->
                try {
                    manager.getCurrentLocation(provider, signal, context.mainExecutor) { location ->
                        remaining--
                        if (continuation.isActive && (location?.usable() == true || remaining == 0)) {
                            continuation.resume(location?.takeIf { it.usable() })
                            signal.cancel()
                        }
                    }
                } catch (_: Exception) {
                    remaining--
                    if (remaining == 0 && continuation.isActive) continuation.resume(null)
                }
            }
        }
    }
}

internal fun Location.sample(mode: String, includeTimestamp: Boolean = true, windowId: String? = null) = JSONObject()
    .put("mode", mode).put("latitude", latitude).put("longitude", longitude)
    .put("accuracy", accuracy.toDouble()).apply {
        if (includeTimestamp) put("sampledAt", Instant.ofEpochMilli(time).toString())
        if (mode == LiveReportMode.PUBLIC.wireValue && windowId != null) put("windowId", windowId)
    }

internal enum class LiveLocationConsent(val wireValue: String) {
    AUTO("liveAuto"), JOIN("liveJoin"), STOP("liveStop")
}

internal enum class LiveReportMode(val wireValue: String, val intervalMillis: Long) {
    PUBLIC("live", 5_000L), HOST_ONLY("background", 30_000L)
}

// Older servers reject extra request fields. A false projection still signals support.
internal fun Room.publicSampleWindowId() = liveWindowId.takeIf { canViewLive != null }

internal fun Room.liveReportMode(windowExitPending: Boolean = false): LiveReportMode? = when {
    skipShareActive || !locationSharing.liveTracking || !canSendMapLocations() -> null
    locationSharing.publicActive && liveLocationJoined && liveLocationEligible ->
        LiveReportMode.PUBLIC.takeUnless { windowExitPending || (canViewLive != null && liveWindowId == null) }
    liveAutoConsent -> LiveReportMode.HOST_ONLY
    else -> null
}

internal fun Room.waitForShareResume() =
    (skipShareActive || phase == Phase.PAUSED) && liveAutoConsent && canAuthorizeLiveAuto() && phase != Phase.WAITING

private data class LiveTrackingPolicy(
    val session: Session,
    val mode: LiveReportMode?,
    val windowId: String?,
    val sampleWindowId: String?,
    val waitingForRoundEnd: Boolean,
    val revision: Long,
    val serverNow: Instant,
    val refreshAt: Long
)

class LocationSharingService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val jobs = mutableMapOf<String, Job>()
    private val api = RoomApi()
    private val store by lazy { LocalStore(this) }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action ?: return START_NOT_STICKY
        if (action == STOP) {
            val modes = jobs.keys.toList()
            jobs.values.forEach(Job::cancel)
            jobs.clear()
            mutableModes.value = emptySet()
            if (modes.isEmpty()) stopSelf() else scope.launch {
                try {
                    val session = withContext(Dispatchers.IO) { store.readSession() } ?: return@launch
                    val scopes = modes.flatMap { mode ->
                        when (mode) {
                            PENALTY -> listOf(PENALTY)
                            LIVE_REPORTING -> listOf(LiveLocationConsent.STOP.wireValue)
                            else -> listOf("auto")
                        }
                    }
                    LocationReports.queueStop(this@LocationSharingService, session, scopes.toSet())
                    runCatching { LocationReports.sendStops(this@LocationSharingService, session, api) }
                } finally {
                    if (jobs.isEmpty()) stopSelf()
                }
            }
            return START_NOT_STICKY
        }
        val mode = intent.getStringExtra("mode") ?: return START_NOT_STICKY
        if (action == STOP_MODE) {
            jobs.remove(mode)?.cancel()
            updateService()
            return START_NOT_STICKY
        }
        if (action != START || jobs[mode]?.isActive == true) return START_NOT_STICKY
        if (!hasLocationPermission(mode == PENALTY)) {
            if (jobs.isEmpty()) stopSelf()
            return START_NOT_STICKY
        }
        try {
            startForeground(NOTIFICATION_ID, notification(mode), ServiceInfo.FOREGROUND_SERVICE_TYPE_LOCATION)
        } catch (_: SecurityException) {
            if (jobs.isEmpty()) stopSelf()
            return START_NOT_STICKY
        }
        jobs[mode] = scope.launch {
            try {
                val session = withContext(Dispatchers.IO) { store.readSession() } ?: return@launch
                if (mode == LIVE_REPORTING) reportLiveUntilOff(session) else shareUntilOff(session, mode)
            } finally {
                if (jobs[mode] === coroutineContext.job) {
                    jobs.remove(mode)
                    updateService()
                }
            }
        }
        updateService()
        return START_NOT_STICKY
    }

    private suspend fun shareUntilOff(session: Session, mode: String) {
        val penalty = mode == PENALTY
        var lastSent: Long? = null
        while (!LocationReports.isStopped(this, session, mode)) {
            try {
                if (!hasLocationPermission(penalty)) {
                    if (!penalty) LocationReports.issue(this, session, LocationIssue.PERMISSION)
                    break
                }
                val room = api.room(session)
                val allowed = if (penalty) room.phase == Phase.ACTIVE && room.penaltyLocationConsent &&
                    room.penalties.any { it.status == "active" }
                else room.phase == Phase.ACTIVE && !room.skipShareActive && !room.locationSharing.liveTracking && !room.locationSharing.sharingDisabled &&
                    room.locationSharing.enabled && room.locationConsent
                if (!room.canSendLocations() || !allowed) break
                val interval = if (penalty) 6_000L else room.locationSharing.intervalMinutes * 60_000L
                val currentTime = SystemClock.elapsedRealtime()
                if (lastSent?.let { currentTime - it >= interval } != false) {
                    val location = currentPlayerLocation(this, precise = penalty)
                    if (location != null) {
                        if (LocationReports.isStopped(this, session, mode)) break
                        api.mutate(session, LOCATION_ROUTE, location.sample(mode, includeTimestamp = penalty), UUID.randomUUID().toString())
                        lastSent = currentTime
                        LocationReports.success(this, session, mode, location)
                    } else if (!penalty) LocationReports.issue(this, session, LocationIssue.WAITING_FIX)
                }
                val wait = lastSent?.let { (interval - (SystemClock.elapsedRealtime() - it)).coerceIn(3_000, 15_000) } ?: 6_000L
                delay(wait)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: ApiError) {
                if (!penalty) LocationReports.issue(this, session, LocationIssue.NOT_ACCEPTED)
                if (error.status in setOf(401, 403, 404, 410)) break
                delay(6_000)
            } catch (_: Exception) {
                if (!penalty) LocationReports.issue(this, session, LocationIssue.NETWORK)
                delay(6_000)
            }
        }
    }

    private suspend fun livePolicy(session: Session, forceRefresh: Boolean = false): LiveTrackingPolicy? {
        liveTracking.value?.let {
            if (!forceRefresh && it.session == session && SystemClock.elapsedRealtime() < it.refreshAt) return it
        }
        updateLiveTracking(session, api.room(session))
        return liveTracking.value?.takeIf { it.session == session }
    }

    private suspend fun reportLiveUntilOff(session: Session) {
        var lastMode: LiveReportMode? = null
        var nextSampleAt = 0L
        var forceRefresh = false
        while (!LocationReports.isStopped(this, session, LIVE_REPORTING)) {
            try {
                if (!hasLocationPermission()) {
                    LocationReports.issue(this, session, LocationIssue.PERMISSION)
                    return
                }
                val policy = livePolicy(session, forceRefresh) ?: return
                forceRefresh = false
                if (policy.waitingForRoundEnd) {
                    // Keep an already authorized session alive without requesting a location fix.
                    lastMode = null
                    withTimeoutOrNull((policy.refreshAt - SystemClock.elapsedRealtime()).coerceAtLeast(100L)) {
                        liveTracking.first { it?.session != session || !it.waitingForRoundEnd }
                    }
                    continue
                }
                val mode = policy.mode ?: return
                val now = SystemClock.elapsedRealtime()
                if (mode != lastMode) nextSampleAt = now
                lastMode = mode
                if (now >= nextSampleAt) {
                    nextSampleAt = now + mode.intervalMillis
                    reportLivePosition(policy, mode)
                }
                val wakeAt = minOf(nextSampleAt, policy.refreshAt)
                withTimeoutOrNull((wakeAt - SystemClock.elapsedRealtime()).coerceAtLeast(100L)) {
                    liveTracking.first { updated -> updated?.session == session && (updated.mode != mode || updated.refreshAt < wakeAt) }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: ApiError) {
                LocationReports.issue(this, session, LocationIssue.NOT_ACCEPTED)
                if (error.status in setOf(401, 403, 404, 410)) return
                forceRefresh = error.status == 409
                delay(if (forceRefresh) 500L else 6_000L)
            } catch (_: Exception) {
                LocationReports.issue(this, session, LocationIssue.NETWORK)
                delay(6_000L)
            }
        }
    }

    private suspend fun reportLivePosition(policy: LiveTrackingPolicy, mode: LiveReportMode) = coroutineScope {
        val session = policy.session
        val public = mode == LiveReportMode.PUBLIC
        val sample = launch(start = CoroutineStart.LAZY) {
            val location = currentPlayerLocation(this@LocationSharingService, lowPower = !public,
                maxAgeMillis = if (public) 4_000L else 12_000L)
            if (location == null) {
                LocationReports.issue(this@LocationSharingService, session, LocationIssue.WAITING_FIX)
                return@launch
            }
            val latest = livePolicy(session)
            if (LocationReports.isStopped(this@LocationSharingService, session, LIVE_REPORTING) || latest?.mode != mode ||
                (public && latest.windowId != policy.windowId)) return@launch
            val body = location.sample(mode.wireValue, windowId = policy.sampleWindowId)
            // A rate-limited or stale sample is acknowledged but was not stored.
            if (!api.mutate(session, LOCATION_ROUTE, body, UUID.randomUUID().toString())) return@launch
            val current = liveTracking.value
            if (current?.session != session || current.mode != mode || (public &&
                    (current.windowId != policy.windowId || LocationReports.state.value.windowExitPending(policy.windowId)))) {
                return@launch
            }
            LocationReports.success(this@LocationSharingService, session, mode.wireValue, location)
        }
        val stopWatcher = if (public) launch(start = CoroutineStart.UNDISPATCHED) {
            LocationReports.state.first { it.playerId == session.playerId && it.windowExitPending(policy.windowId) }
            sample.cancel()
        } else null
        try {
            sample.join()
        } finally {
            stopWatcher?.cancel()
        }
    }

    private fun updateService() {
        mutableModes.value = jobs.keys.toSet()
        if (jobs.isEmpty()) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf()
        } else {
            val mode = when {
                LIVE_REPORTING in jobs -> LIVE_REPORTING
                PENALTY in jobs -> PENALTY
                else -> AUTO
            }
            getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification(mode))
        }
    }

    private fun notification(mode: String): Notification {
        val channel = "ghosttag-position"
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(channel, "位置共享", NotificationManager.IMPORTANCE_LOW)
        )
        val stop = PendingIntent.getService(this, 0, Intent(this, LocationSharingService::class.java).setAction(STOP),
            PendingIntent.FLAG_IMMUTABLE)
        val launch = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP).putExtra("destination", "LOCATION"), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, channel).setSmallIcon(R.drawable.ic_notification).setOngoing(true)
            .setContentTitle(when (mode) {
                LIVE_REPORTING -> "比赛位置服务已开启"
                PENALTY -> "正在进行区域校验"
                else -> "正在自动共享位置"
            })
            .setContentText("轻触查看位置共享设置")
            .setVisibility(Notification.VISIBILITY_PRIVATE).setContentIntent(launch)
            .addAction(Notification.Action.Builder(null, "停止定位", stop).build()).build()
    }

    override fun onDestroy() {
        scope.cancel()
        jobs.clear()
        mutableModes.value = emptySet()
        super.onDestroy()
    }

    companion object {
        private const val START = "com.ghosttag.client.location.START"
        private const val STOP = "com.ghosttag.client.location.STOP"
        private const val STOP_MODE = "com.ghosttag.client.location.STOP_MODE"
        private const val NOTIFICATION_ID = 115
        const val PENALTY = "penalty"
        const val AUTO = "auto"
        const val LIVE_REPORTING = "liveReporting"
        private val LOCATION_ROUTE = listOf("v2", "location")
        private val mutableModes = MutableStateFlow<Set<String>>(emptySet())
        private val liveTracking = MutableStateFlow<LiveTrackingPolicy?>(null)
        val modes = mutableModes.asStateFlow()

        internal fun updateLiveTracking(session: Session, room: Room) {
            val previous = liveTracking.value
            if (previous?.session == session && (previous.revision > room.revision ||
                    (previous.revision == room.revision && previous.serverNow.isAfter(room.serverNow)))) return
            val sharing = room.locationSharing
            val next = sharing.nextInSeconds?.let { room.serverNow.plusSeconds(it.toLong()) }
            val transition = listOfNotNull(sharing.startsAt, sharing.endsAt, next, room.deadline).filter { it.isAfter(room.serverNow) }.minOrNull()
            val refreshIn = transition?.let { Duration.between(room.serverNow, it).toMillis().coerceIn(0L, 30_000L) } ?: 30_000L
            liveTracking.value = LiveTrackingPolicy(session, room.liveReportMode(), room.liveWindowId, room.publicSampleWindowId(),
                room.waitForShareResume(), room.revision, room.serverNow, SystemClock.elapsedRealtime() + refreshIn)
        }

        fun allowMode(context: Context, penalty: Boolean) = allowMode(context, if (penalty) PENALTY else AUTO)

        fun allowMode(context: Context, mode: String) {
            if (mode in modes.value) return
            context.startForegroundService(Intent(context, LocationSharingService::class.java).setAction(START)
                .putExtra("mode", mode))
        }

        fun stopMode(context: Context, penalty: Boolean) = stopMode(context, if (penalty) PENALTY else AUTO)

        fun stopMode(context: Context, mode: String) {
            if (mode !in modes.value) return
            context.startService(Intent(context, LocationSharingService::class.java).setAction(STOP_MODE).putExtra("mode", mode))
        }

        fun stopAll(context: Context) {
            if (modes.value.isNotEmpty()) context.stopService(Intent(context, LocationSharingService::class.java))
        }
    }
}
