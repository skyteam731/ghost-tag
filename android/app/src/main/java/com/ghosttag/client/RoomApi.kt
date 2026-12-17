package com.ghosttag.client

import java.io.IOException
import java.io.OutputStream
import java.time.Instant
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import org.json.JSONArray
import org.json.JSONException
import org.json.JSONObject

internal data class Session(val host: String, val code: String, val token: String, val playerId: String)

internal enum class Role(val label: String) {
    GM("主持人"), HUMAN("人"), GHOST("鬼"), UNASSIGNED("待分配");

    companion object {
        fun parse(value: String) = entries.firstOrNull { it.name.equals(value, ignoreCase = true) } ?: UNASSIGNED
    }
}

internal enum class Phase(val label: String) {
    WAITING("等待开局"), ACTIVE("进行中"), PAUSED("已暂停"), SETTLING("结算中"), ENDED("已结束");

    companion object {
        fun parse(value: String) = entries.firstOrNull { it.name.equals(value, ignoreCase = true) }
            ?: error("无法识别的游戏状态")
    }
}

internal data class Player(val id: String, val nickname: String, val role: Role, val active: Boolean, val score: Int)
internal data class GameTask(
    val id: String, val title: String, val category: String, val prompt: String, val points: Int,
    val published: Boolean, val claimed: Boolean, val tags: List<String>, val endsAt: Instant?,
    val rewardCardId: String?, val eligible: Boolean, val expired: Boolean,
    val estimatedMinutes: Int? = null, val hintAvailable: Boolean = false, val hint: String? = null,
    val teamOnce: Boolean = false, val teamTaken: Boolean = false
)
internal data class Notice(val id: String, val message: String, val createdAt: Instant?, val attachments: List<Attachment>, val packetClaimed: Boolean)
internal data class Attachment(val kind: String, val id: String?, val name: String?, val latitude: Double?, val longitude: Double?,
    val points: Int, val cardId: String?, val size: Long)
internal data class MarketCard(
    val id: String, val title: String, val description: String, val price: Int, val status: String, val effect: String? = null
) {
    val isTaskHint: Boolean get() = effect == "taskHint"
}
internal data class Review(val id: String, val kind: String, val status: String, val title: String, val note: String?, val taskId: String?,
    val targetId: String?, val cardId: String?, val answer: String?, val hasPhoto: Boolean, val delta: Int)
internal data class Todo(val id: String, val kind: String, val title: String, val detail: String, val targetId: String?, val priority: Int)
internal data class Position(val playerId: String, val nickname: String, val latitude: Double, val longitude: Double, val accuracy: Double, val updatedAt: Instant?, val mode: String? = null)
internal data class ZonePenalty(val id: String, val taskId: String, val status: String, val endsAt: Instant?, val latitude: Double,
    val longitude: Double, val radiusMeters: Int)
internal enum class PublicationMode {
    MANUAL, AUTOMATIC, ROUNDS, TIMETABLE;

    companion object {
        fun parse(value: String?) = entries.firstOrNull { it.name.equals(value, ignoreCase = true) }
    }
}
internal data class LocationSharing(
    val enabled: Boolean,
    val intervalMinutes: Int,
    val publicationMode: PublicationMode?,
    val publicActive: Boolean,
    val liveTracking: Boolean,
    val startsAt: Instant?,
    val endsAt: Instant?,
    val sharingDisabled: Boolean = false,
    val scheduleMinutes: List<Int> = emptyList(),
    val nextInSeconds: Int? = null,
    val audienceRule: String = "all",
    val retainLastPoint: Boolean = false
)
internal data class Submission(val id: String, val taskId: String, val playerId: String, val status: String, val answer: String?, val hasPhoto: Boolean, val note: String?)
internal data class Capture(val id: String, val ghostId: String, val targetId: String, val status: String, val note: String?)
internal data class GameResult(val reason: String, val winner: String, val captureId: String?)
internal data class TaskWave(val minute: Int, val count: Int, val inSeconds: Int)

internal enum class PlanKind(val wireValue: String, val label: String) {
    TASKS("tasks", "任务发布"), LOCATION("location", "位置共享"), NOTICE("notice", "公告");

    companion object {
        fun parse(value: String) = entries.firstOrNull { it.wireValue == value }
    }
}

internal data class PlannedTask(
    val title: String,
    val category: String,
    val prompt: String,
    val points: Int,
    val estimatedMinutes: Int?,
    val durationMinutes: Int?,
    val rewardCardTitle: String?,
    val teamOnce: Boolean
)

internal data class PlanEvent(
    val kind: PlanKind,
    val minute: Int,
    val inSeconds: Int,
    val startsAt: Instant? = null,
    val title: String? = null,
    val note: String? = null,
    val taskCount: Int? = null,
    val details: List<PlannedTask> = emptyList()
)

internal data class Room(
    val code: String,
    val name: String,
    val phase: Phase,
    val revision: Long,
    val serverNow: Instant,
    val deadline: Instant?,
    val remainingSeconds: Int,
    val durationMinutes: Int,
    val viewer: Player,
    val players: List<Player>,
    val humanScore: Int,
    val ghostScore: Int,
    val tasks: List<GameTask>,
    val notices: List<Notice>,
    val submissions: List<Submission>,
    val captures: List<Capture>,
    val result: GameResult?,
    val cards: List<MarketCard>,
    val inventory: Map<String, Int>,
    val reviews: List<Review>,
    val todos: List<Todo>,
    val positions: List<Position>,
    val penalties: List<ZonePenalty>,
    val locationSharing: LocationSharing,
    val locationConsent: Boolean,
    val publicLocationConsent: Boolean,
    val liveAutoConsent: Boolean,
    val liveLocationJoined: Boolean,
    val penaltyLocationConsent: Boolean,
    val liveLocationEligible: Boolean,
    val readyPlayerIds: Set<String>? = null,
    val liveWindowId: String? = null,
    val skipSharePending: Boolean = false,
    val skipShareActive: Boolean = false,
    val stayUntil: Instant? = null,
    val canViewLive: Boolean? = null,
    val historyConsent: Boolean = false,
    val nextWave: TaskWave? = null,
    val manualCardReview: Boolean = false,
    val stayRemainingSeconds: Int? = null,
    val pausedAt: Instant? = null,
    val planEvents: List<PlanEvent>? = null
)

internal class ApiError(val status: Int, val code: String, message: String) : IOException(message)

internal fun serverOrigin(input: String): String {
    val value = input.trim()
    val hasScheme = value.contains("://")
    val origin = (if (hasScheme) value else "https://$value").toHttpUrlOrNull()
        ?: throw IllegalArgumentException("请输入有效的服务器地址")
    val debugLocal = BuildConfig.DEBUG && origin.host in setOf("localhost", "127.0.0.1", "::1", "10.0.2.2")
    require(origin.isHttps || debugLocal) { "服务器地址需要使用 HTTPS" }
    require(origin.encodedPath == "/" && origin.query == null && origin.fragment == null &&
        origin.username.isEmpty() && origin.password.isEmpty()) { "请填写服务器域名，可附端口" }
    return origin.toString().removeSuffix("/")
}

internal sealed interface FeedEvent {
    data object Connected : FeedEvent
    data object Changed : FeedEvent
}

internal fun JSONObject.mutationAccepted(): Boolean {
    if (!getBoolean("ok")) throw JSONException("Expected mutation acknowledgement")
    return !has("accepted") || getBoolean("accepted")
}

internal class RoomApi {
    private val http = OkHttpClient.Builder()
        .callTimeout(18, TimeUnit.SECONDS)
        .connectTimeout(8, TimeUnit.SECONDS)
        .followRedirects(false)
        .followSslRedirects(false)
        .build()
    private val socketClient = http.newBuilder()
        .callTimeout(0, TimeUnit.SECONDS)
        .readTimeout(0, TimeUnit.SECONDS)
        .pingInterval(25, TimeUnit.SECONDS)
        .build()
    private val downloadClient = http.newBuilder().callTimeout(0, TimeUnit.SECONDS)
        .readTimeout(45, TimeUnit.SECONDS).build()

    suspend fun join(host: String, code: String, nickname: String, key: String): Session {
        val response = post(roomUrl(host, code, "join"), null, key, JSONObject().put("nickname", nickname))
        return Session(host, code, response.getString("token"), response.getString("playerId"))
    }

    suspend fun room(session: Session): Room =
        request(Request.Builder().url(roomUrl(session.host, session.code)).authorized(session).build()).toRoom()

    suspend fun mutate(session: Session, path: List<String>, body: JSONObject, key: String): Boolean =
        post(roomUrl(session.host, session.code, *path.toTypedArray()), session, key, body).mutationAccepted()

    suspend fun reviewPhoto(session: Session, id: String): ByteArray =
        fetchBinary(session, listOf("v2", "reviews", id, "photo")) { response ->
            val source = response.body?.source() ?: throw IOException("Empty photo response")
            if (source.request(MAX_PHOTO_BYTES.toLong() + 1)) throw IOException("Photo exceeds accepted size")
            source.readByteArray()
        }

    suspend fun downloadMedia(session: Session, id: String, open: () -> OutputStream) {
        fetchBinary(session, listOf("v2", "media", id)) { response ->
            val source = response.body?.byteStream() ?: throw IOException("Empty attachment response")
            open().use { source.copyTo(it) }
        }
    }

    private suspend fun <T> fetchBinary(session: Session, path: List<String>, read: (Response) -> T): T =
        suspendCancellableCoroutine { continuation ->
            val request = Request.Builder().url(roomUrl(session.host, session.code, *path.toTypedArray()))
                .authorized(session).build()
            val call = downloadClient.newCall(request)
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    if (continuation.isActive) continuation.resumeWithException(e)
                }

                override fun onResponse(call: Call, response: Response) {
                    val result = runCatching {
                        response.use {
                            if (!it.isSuccessful) throw ApiError(it.code, "", "")
                            read(it)
                        }
                    }
                    if (continuation.isActive) continuation.resumeWith(result)
                }
            })
        }

    fun events(session: Session) = callbackFlow {
        val request = Request.Builder().url(roomUrl(session.host, session.code, "events")).authorized(session).build()
        val socket = socketClient.newWebSocket(request, object : WebSocketListener() {
            override fun onOpen(webSocket: WebSocket, response: Response) {
                trySend(FeedEvent.Connected)
            }

            override fun onMessage(webSocket: WebSocket, text: String) {
                if (runCatching { JSONObject(text).getLong("revision") }.isSuccess) trySend(FeedEvent.Changed)
            }

            override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
                webSocket.close(1000, null)
                close()
            }

            override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
                close()
            }

            override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
                close(t)
            }
        })
        awaitClose {
            socket.cancel()
        }
    }

    private suspend fun post(url: HttpUrl, session: Session?, key: String, body: JSONObject): JSONObject {
        val request = Request.Builder()
            .url(url)
            .header("Idempotency-Key", key)
            .post(body.toString().toRequestBody(JSON))
        if (session != null) request.authorized(session)
        return request(request.build())
    }

    private suspend fun request(request: Request): JSONObject = suspendCancellableCoroutine { continuation ->
        val call = http.newCall(request)
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, e: IOException) {
                if (continuation.isActive) continuation.resumeWithException(e)
            }

            override fun onResponse(call: Call, response: Response) {
                val result = runCatching {
                    response.use {
                        val body = it.body?.string().orEmpty()
                        if (!it.isSuccessful) {
                            val error = runCatching { JSONObject(body).optJSONObject("error") }.getOrNull()
                            throw ApiError(it.code, error?.optString("code").orEmpty(), error?.optString("message").orEmpty())
                        }
                        JSONObject(body)
                    }
                }
                if (continuation.isActive) continuation.resumeWith(result)
            }
        })
    }

    private fun Request.Builder.authorized(session: Session) = header("Authorization", "Bearer ${session.token}")

    private fun roomUrl(host: String, code: String, vararg route: String): HttpUrl =
        host.toHttpUrl().newBuilder().addPathSegments("api/v1/rooms").addPathSegment(code).apply {
            route.forEach { addPathSegment(it) }
        }.build()

    private companion object {
        val JSON = "application/json; charset=utf-8".toMediaType()
    }
}

internal fun JSONObject.toRoom(): Room {
    val scores = getJSONObject("scores")
    val sharing = optJSONObject("locationSharing")
    val sharingDisabled = sharing?.optBoolean("sharingDisabled") == true
    return Room(
        code = getString("code"),
        name = getString("name"),
        phase = Phase.parse(getString("status")),
        revision = getLong("revision"),
        serverNow = Instant.parse(getString("serverNow")),
        deadline = nullableString("deadline")?.let(Instant::parse),
        remainingSeconds = getInt("remainingSeconds"),
        durationMinutes = getInt("durationMinutes"),
        viewer = getJSONObject("viewer").toPlayer(),
        players = optJSONArray("players").objects { it.toPlayer() },
        humanScore = scores.optInt("human"),
        ghostScore = scores.optInt("ghost"),
        tasks = optJSONArray("tasks").objects {
            GameTask(it.getString("id"), it.getString("title"), it.optString("category"), it.getString("prompt"),
                it.getInt("points"), it.optBoolean("published"), it.optBoolean("claimed"),
                it.optJSONArray("tags").strings(), it.instant("endsAt"), it.nullableString("rewardCardId"),
                it.optBoolean("eligible", true), it.optBoolean("expired"),
                it.optInt("estimatedMinutes").takeIf { minutes -> minutes > 0 }, it.optBoolean("hintAvailable"),
                it.nullableString("hint"), it.optBoolean("teamOnce"), it.optBoolean("teamTaken"))
        },
        notices = optJSONArray("announcements").objects {
            Notice(it.getString("id"), it.getString("message"), it.instant("createdAt"),
                it.optJSONArray("attachments").objects { a ->
                    Attachment(a.getString("kind"), a.nullableString("id"), a.nullableString("name"),
                        a.optionalDouble("latitude"), a.optionalDouble("longitude"), a.optInt("points"),
                        a.nullableString("cardId"), a.optLong("size"))
                }, it.optBoolean("packetClaimed"))
        },
        submissions = optJSONArray("submissions").objects {
            Submission(it.getString("id"), it.getString("taskId"), it.getString("playerId"), it.getString("status"),
                it.nullableString("answer"), it.optBoolean("hasPhoto"), it.nullableString("note"))
        },
        captures = optJSONArray("captures").objects {
            Capture(it.getString("id"), it.getString("ghostId"), it.getString("targetId"), it.getString("status"), it.nullableString("note"))
        },
        result = optJSONObject("result")?.let {
            GameResult(it.getString("reason"), it.getString("winner"), it.nullableString("captureId"))
        },
        cards = optJSONArray("cards").objects {
            MarketCard(it.getString("id"), it.getString("title"), it.optString("description"), it.optInt("price"),
                it.optString("status"), it.nullableString("effect"))
        },
        inventory = optJSONArray("inventory").objects { it.getString("cardId") to it.getInt("quantity") }.toMap(),
        reviews = optJSONArray("reviews").objects {
            Review(it.getString("id"), it.getString("kind"), it.getString("status"), it.getString("title"),
                it.nullableString("note"), it.nullableString("taskId"), it.nullableString("targetId"),
                it.nullableString("cardId"), it.nullableString("answer"), it.optBoolean("hasPhoto"), it.optInt("delta"))
        },
        todos = optJSONArray("todos").objects {
            Todo(it.getString("id"), it.getString("kind"), it.getString("title"), it.getString("detail"),
                it.nullableString("targetId"), it.getInt("priority"))
        },
        positions = if (sharingDisabled) emptyList() else optJSONArray("positions").objects {
            Position(it.getString("playerId"), it.getString("nickname"), it.getDouble("latitude"),
                it.getDouble("longitude"), it.getDouble("accuracy"), it.instant("updatedAt"), it.nullableString("mode"))
        },
        penalties = optJSONArray("penalties").objects {
            ZonePenalty(it.getString("id"), it.getString("taskId"), it.getString("status"), it.instant("endsAt"),
                it.getDouble("latitude"), it.getDouble("longitude"), it.getInt("radiusMeters"))
        },
        locationSharing = sharing.let {
            LocationSharing(
                enabled = it?.optBoolean("enabled") ?: false,
                intervalMinutes = it?.optInt("intervalMinutes", 1)?.coerceIn(1, 60) ?: 1,
                publicationMode = PublicationMode.parse(it?.nullableString("publicationMode")),
                publicActive = it?.optBoolean("publicActive") ?: false,
                liveTracking = it?.optBoolean("liveTracking") ?: false,
                startsAt = it?.instant("startsAt"),
                endsAt = it?.instant("endsAt"),
                sharingDisabled = sharingDisabled,
                scheduleMinutes = it?.optJSONArray("scheduleMinutes")?.let { times ->
                    List(times.length()) { index -> times.optInt(index, -1) }.filter { minute -> minute >= 0 }
                }.orEmpty(),
                nextInSeconds = it?.optInt("nextInSeconds", -1)?.takeIf { seconds -> seconds >= 0 },
                audienceRule = it?.nullableString("audienceRule") ?: "all",
                retainLastPoint = it?.optBoolean("retainLastPoint") == true
            )
        },
        locationConsent = optBoolean("locationConsent"),
        publicLocationConsent = optBoolean("publicLocationConsent"),
        liveAutoConsent = optBoolean("liveAutoConsent"),
        liveLocationJoined = optBoolean("liveLocationJoined"),
        penaltyLocationConsent = optBoolean("penaltyLocationConsent"),
        liveLocationEligible = optBoolean("liveLocationEligible", true),
        readyPlayerIds = optJSONArray("readyPlayerIds")?.strings()?.toSet(),
        liveWindowId = nullableString("liveWindowId"),
        skipSharePending = optBoolean("skipSharePending"),
        skipShareActive = optBoolean("skipShareActive"),
        stayUntil = instant("stayUntil"),
        canViewLive = if (isNull("canViewLive")) null else optBoolean("canViewLive"),
        historyConsent = optBoolean("historyConsent"),
        nextWave = optJSONObject("nextWave")?.let {
            val minute = it.optInt("minute", -1)
            val count = it.optInt("count", -1)
            val inSeconds = it.optInt("inSeconds", -1)
            if (minute >= 0 && count > 0 && inSeconds >= 0) TaskWave(minute, count, inSeconds) else null
        },
        manualCardReview = optBoolean("manualCardReview"),
        stayRemainingSeconds = optInt("stayRemainingSeconds", -1).takeIf { it >= 0 },
        pausedAt = instant("pausedAt"),
        planEvents = if (has("planEvents")) optJSONArray("planEvents").planObjects(JSONObject::toPlanEvent) else null
    )
}

private fun JSONObject.toPlanEvent(): PlanEvent? {
    val kind = PlanKind.parse(optString("kind")) ?: return null
    val minute = optInt("minute", -1)
    val inSeconds = optInt("inSeconds", -1)
    if (minute < 0 || inSeconds < 0) return null
    return PlanEvent(
        kind, minute, inSeconds, instant("startsAt"),
        nullableString("title"), nullableString("note"),
        optInt("taskCount", -1).takeIf { it >= 0 },
        if (kind == PlanKind.TASKS) optJSONArray("details").planObjects(JSONObject::toPlannedTask) else emptyList()
    )
}

private fun JSONObject.toPlannedTask(): PlannedTask? {
    val title = (opt("title") as? String)?.takeIf(String::isNotBlank) ?: return null
    val prompt = opt("prompt") as? String ?: return null
    val points = optInt("points", Int.MIN_VALUE).takeUnless { it == Int.MIN_VALUE } ?: return null
    return PlannedTask(
        title, optString("category"), prompt, points,
        optInt("estimatedMinutes").takeIf { it > 0 },
        optInt("durationMinutes").takeIf { it > 0 },
        nullableString("rewardCardTitle"), optBoolean("teamOnce")
    )
}

private fun JSONObject.toPlayer() = Player(getString("id"), getString("nickname"), Role.parse(getString("role")), getBoolean("active"), optInt("score"))

private fun JSONObject.nullableString(name: String): String? = if (isNull(name)) null else getString(name).takeIf(String::isNotEmpty)

private fun JSONObject.instant(name: String): Instant? = nullableString(name)?.let { runCatching { Instant.parse(it) }.getOrNull() }

private fun JSONObject.optionalDouble(name: String): Double? = optDouble(name).takeIf(Double::isFinite)

private fun JSONArray?.strings(): List<String> =
    if (this == null) emptyList() else List(length()) { getString(it) }

private fun <T> JSONArray?.objects(transform: (JSONObject) -> T): List<T> =
    if (this == null) emptyList() else List(length()) { transform(getJSONObject(it)) }

private fun <T : Any> JSONArray?.planObjects(transform: (JSONObject) -> T?): List<T> =
    if (this == null) emptyList() else (0 until length()).mapNotNull { optJSONObject(it)?.let(transform) }
