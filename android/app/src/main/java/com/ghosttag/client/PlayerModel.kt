package com.ghosttag.client

import android.app.Application
import android.net.Uri
import android.os.SystemClock
import android.util.Base64
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import androidx.core.content.FileProvider
import java.io.IOException
import java.time.Duration
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONException
import org.json.JSONObject

internal data class ReviewEditorState(
    val kind: String,
    val title: String,
    val id: String? = null,
    val status: String? = null,
    val taskId: String? = null,
    val targetId: String? = null,
    val cardId: String? = null,
    val note: String? = null,
    val answer: String = "",
    val hasSavedPhoto: Boolean = false,
    val photoChanged: Boolean = false,
    val photo: ByteArray? = null,
    val photoLoading: Boolean = false,
    val photoError: String? = null,
    val dirty: Boolean = false,
    val localKey: String? = null
) {
    val hasPhoto: Boolean get() = photo?.isNotEmpty() == true || (hasSavedPhoto && !photoChanged)
}

internal data class PlayerState(
    val restoring: Boolean = true,
    val lastHost: String = "",
    val session: Session? = null,
    val room: Room? = null,
    val roomReceivedAt: Long = 0L,
    val socketConnected: Boolean = false,
    val syncProblem: String? = null,
    val sessionUnavailable: Boolean = false,
    val busy: String? = null,
    val actionError: String? = null,
    val success: String? = null,
    val editor: ReviewEditorState? = null,
    val claimedNotices: Set<String> = emptySet(),
    val localDrafts: List<ReviewDraft> = emptyList(),
    val history: List<MatchHistoryEntry> = emptyList(),
    val mapSelf: Position? = null,
    val mapLocating: Boolean = false
)

internal class PlayerModel(application: Application) : AndroidViewModel(application) {
    private val store = LocalStore(application)
    private val drafts = ReviewDraftStore(application)
    private val api = RoomApi()
    private val mutableState = MutableStateFlow(PlayerState())
    val state = mutableState.asStateFlow()
    val locationDelivery = LocationReports.state
    private var foreground = false
    private var feed: Job? = null
    private var changes: Channel<Unit>? = null
    private var photoJob: Job? = null
    private val notifications = MatchNotifications(application)

    init {
        restoreSession()
        viewModelScope.launch {
            LocationSharingService.modes.collect { reconcileFeed() }
        }
    }

    fun restoreSession() {
        viewModelScope.launch {
            mutableState.update { it.copy(restoring = true, syncProblem = null) }
            try {
                val (session, host) = withContext(Dispatchers.IO) { store.readSession() to store.lastHost() }
                if (session != null) LocationReports.load(getApplication(), session)
                mutableState.update { it.copy(restoring = false, session = session, lastHost = host, sessionUnavailable = false,
                    localDrafts = session?.let(drafts::list).orEmpty(), history = session?.let(notifications::history).orEmpty()) }
                reconcileFeed()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                mutableState.update {
                    it.copy(restoring = false, syncProblem = "暂时无法读取本机保存的房间，请重试", sessionUnavailable = true)
                }
            }
        }
    }

    fun setForeground(value: Boolean) {
        foreground = value
        reconcileFeed()
    }

    fun notificationPermissionChanged() = reconcileFeed()

    fun refresh() {
        changes?.trySend(Unit)
    }

    fun clearFeedback() {
        mutableState.update { it.copy(actionError = null, success = null) }
    }

    fun join(rawHost: String, rawCode: String, rawNickname: String) {
        if (state.value.session != null || state.value.sessionUnavailable) return
        val code = rawCode.trim().uppercase(Locale.ROOT)
        val nickname = rawNickname.trim()
        val host = try {
            serverOrigin(rawHost)
        } catch (error: IllegalArgumentException) {
            showError(error.message ?: "请输入有效的服务器地址")
            return
        }
        if (!ROOM_CODE.matches(code)) {
            showError("请输入 6 位房间码")
            return
        }
        if (nickname.unicodeLength() !in 1..24) {
            showError("昵称需要 1 至 24 个字符")
            return
        }
        action("正在加入…") {
            val fingerprint = JSONObject().put("host", host).put("code", code).put("nickname", nickname).toString()
            val key = withContext(Dispatchers.IO) { store.operationKey("join", fingerprint) }
            val session = api.join(host, code, nickname, key)
            LocationReports.load(getApplication(), session)
            val saved = withContext(Dispatchers.IO) {
                runCatching { store.saveSession(session, fingerprint) }.isSuccess
            }
            mutableState.update {
                it.copy(session = session, lastHost = host, sessionUnavailable = false,
                    actionError = if (saved) null else "已加入房间。本机暂时无法保存身份，关闭应用后可能需要重新加入。")
            }
            reconcileFeed()
        }
    }

    fun claim(task: GameTask) {
        val session = state.value.session ?: return
        action("正在领取…") {
            mutate(session, listOf("tasks", task.id, "claim"), JSONObject())
            mutableState.update { it.copy(success = "已领取任务") }
        }
    }

    fun editTask(taskId: String) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room ?: return
        val task = room.tasks.firstOrNull { it.id == taskId } ?: return
        if (room.phase == Phase.ENDED) return
        val prior = room.reviews.firstOrNull {
            it.kind == "task" && it.taskId == task.id && it.status in EDITABLE_REVIEW_STATUSES
        }
        val saved = drafts.get(session, "task:$taskId")
        if (saved != null) {
            openLocalDraft(saved)
        } else if (prior != null) {
            openReview(prior)
        } else {
            val legacyText = store.draft(session, taskId)
            val editor = ReviewEditorState("task", task.title, taskId = task.id, answer = legacyText, dirty = legacyText.isNotEmpty())
            showEditor(editor)
            if (legacyText.isNotEmpty()) {
                persistEditor(editor)
                store.writeDraft(session, taskId, "")
            }
        }
    }

    fun openReview(review: Review) {
        val session = state.value.session ?: return
        val editor = ReviewEditorState(
            kind = review.kind, title = review.title, id = review.id, status = review.status,
            taskId = review.taskId, targetId = review.targetId, cardId = review.cardId, note = review.note,
            answer = review.answer.orEmpty(), hasSavedPhoto = review.hasPhoto, photoLoading = review.hasPhoto
        )
        val local = editor.draftKey?.let { drafts.get(session, it) }
        if (local != null && review.status in EDITABLE_REVIEW_STATUSES) {
            openLocalDraft(local)
            return
        }
        showEditor(editor)
        if (review.hasPhoto) loadPreview(review.id)
    }

    fun startCapture() {
        val session = state.value.session ?: return
        val current = drafts.get(session, "capture:new")
        if (current == null) showEditor(ReviewEditorState("capture", "抓捕报告")) else openLocalDraft(current)
    }

    fun openLocalDraft(draft: ReviewDraft) {
        val session = state.value.session ?: return
        val room = state.value.room
        if (room?.phase == Phase.ENDED) return
        val review = room?.reviews?.firstOrNull { it.id == draft.id } ?: room?.reviews?.firstOrNull {
            draft.id == null && it.hasSameSubject(draft.kind, draft.taskId, draft.targetId) &&
                it.status == "draft" && it.answer.orEmpty() == draft.answer.trim()
        }
        val serverPhoto = review?.hasPhoto ?: (!draft.photoChanged && draft.hasPhoto)
        val editor = ReviewEditorState(
            kind = draft.kind, title = draft.title, id = review?.id ?: draft.id, status = review?.status ?: draft.status,
            taskId = draft.taskId, targetId = draft.targetId, note = review?.note,
            answer = draft.answer, hasSavedPhoto = serverPhoto, photoChanged = draft.photoChanged,
            photoLoading = draft.hasPhoto, dirty = true, localKey = draft.key
        )
        showEditor(editor)
        if (draft.photoChanged && draft.hasPhoto) {
            photoJob = viewModelScope.launch {
                val photo = withContext(Dispatchers.IO) { drafts.readPhoto(session, draft.key) }
                updateEditor {
                    it.copy(photo = photo, photoLoading = false,
                        photoError = if (photo == null) "本机草稿照片不可读，请重新选择。" else null)
                }
            }
        } else if (serverPhoto && room != null && editor.id != null) {
            loadPreview(editor.id)
        } else if (serverPhoto) {
            updateEditor { it.copy(photoLoading = false) }
        }
    }

    fun deleteLocalDraft(draft: ReviewDraft) {
        val session = state.value.session ?: return
        if (state.value.busy != null) return
        drafts.remove(session, draft.key)
        updateLocalDrafts(session)
    }

    private fun showEditor(editor: ReviewEditorState) {
        photoJob?.cancel()
        mutableState.update { it.copy(editor = editor, actionError = null, success = null) }
    }

    fun closeEditor() {
        photoJob?.cancel()
        mutableState.update { it.copy(editor = null, actionError = null, success = null) }
    }

    fun setAnswer(answer: String) {
        if (answer.unicodeLength() > 1000 || state.value.room?.phase == Phase.ENDED) return
        updateDraft { it.copy(answer = answer, dirty = true) }
    }

    fun chooseCaptureTarget(targetId: String) = updateDraft { it.copy(targetId = targetId, dirty = true) }

    fun prepareCameraPhoto(): Pair<String, Uri>? = runCatching {
        val app = getApplication<Application>()
        val file = drafts.newCameraFile()
        file.name to FileProvider.getUriForFile(app, "${app.packageName}.evidence", file)
    }.getOrElse {
        showError("无法打开相机，请选择已有照片。")
        null
    }

    fun finishCameraPhoto(name: String, taken: Boolean) {
        val file = drafts.cameraFile(name) ?: return
        val app = getApplication<Application>()
        if (taken && state.value.editor != null) {
            setPhoto(FileProvider.getUriForFile(app, "${app.packageName}.evidence", file)) { file.delete() }
        } else {
            file.delete()
        }
    }

    fun setPhoto(uri: Uri, afterRead: () -> Unit = {}) {
        val opened = state.value
        val session = opened.session ?: return
        val key = opened.editor?.draftKey ?: return
        photoJob?.cancel()
        updateEditor { it.copy(photoLoading = true, photoError = null) }
        photoJob = viewModelScope.launch {
            try {
                val photo = withContext(Dispatchers.IO) { readTaskPhoto(getApplication<Application>().contentResolver, uri) }
                if (state.value.session != session || state.value.editor?.draftKey != key || state.value.room?.phase == Phase.ENDED) {
                    return@launch
                }
                drafts.writePhoto(session, key, photo)
                updateDraft { it.copy(photo = photo, photoLoading = false, photoChanged = true, dirty = true) }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                updateEditor { it.copy(photoLoading = false, photoError = "无法处理这张照片，请重新选择。") }
            } finally {
                afterRead()
            }
        }
    }

    fun removePhoto() {
        photoJob?.cancel()
        val session = state.value.session ?: return
        state.value.editor?.draftKey?.let { drafts.removePhoto(session, it) }
        updateDraft { it.copy(photo = null, photoLoading = false, photoError = null, photoChanged = true, dirty = true) }
    }

    private fun loadPreview(id: String) {
        val session = state.value.session ?: return
        photoJob = viewModelScope.launch {
            try {
                val photo = api.reviewPhoto(session, id)
                updateEditor { it.copy(photo = photo, photoLoading = false) }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                updateEditor { it.copy(photoLoading = false, photoError = "照片预览暂时无法载入。") }
            }
        }
    }

    fun saveReview(submit: Boolean) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room ?: return
        val editor = current.editor ?: return
        if (submit && !editor.canSubmit(room)) return
        if (editor.photoLoading || current.syncProblem != null) return
        val verb = if (submit) "submit" else "draft"
        action(if (submit) "正在提交…" else "正在保存…") {
            val existing = editor.id ?: room.reviews.firstOrNull {
                it.status == "draft" && it.hasSameSubject(editor.kind, editor.taskId, editor.targetId)
            }?.id
            val body = withContext(Dispatchers.Default) {
                JSONObject().put("kind", editor.kind).put("action", verb).apply {
                    existing?.let { put("id", it) }
                    editor.taskId?.let { put("taskId", it) }
                    editor.targetId?.let { put("targetId", it) }
                    editor.cardId?.let { put("cardId", it) }
                    if (editor.kind != "purchase") put("answer", editor.answer.trim())
                    if (editor.photoChanged) put("photo", editor.photo?.let { Base64.encodeToString(it, Base64.NO_WRAP) }.orEmpty())
                }
            }
            val knownIds = room.reviews.map(Review::id).toSet()
            val latest = mutate(session, listOf("v2", "reviews"), body, synchronize = true)
                ?: error("Missing review snapshot")
            if (submit) {
                editor.draftKey?.let { drafts.remove(session, it) }
                mutableState.update { it.copy(editor = null, success = "已提交，请在审核查看进度") }
            } else {
                val saved = latest.reviews.lastOrNull {
                    if (existing != null) it.id == existing else it.id !in knownIds &&
                        it.kind == editor.kind && it.status == "draft" && it.taskId == editor.taskId &&
                        it.cardId == editor.cardId && it.targetId == editor.targetId
                } ?: error("Saved review not visible")
                editor.draftKey?.let { drafts.remove(session, it) }
                updateEditor { it.copy(id = saved.id, status = saved.status, hasSavedPhoto = saved.hasPhoto,
                    dirty = false, photoChanged = false, note = saved.note, localKey = null) }
                mutableState.update { it.copy(success = "草稿已保存") }
            }
            editor.taskId?.let { store.writeDraft(session, it, "") }
            updateLocalDrafts(session)
        }
    }

    fun deleteDraft(review: Review) {
        val session = state.value.session ?: return
        if (review.status != "draft") return
        action("正在删除…") {
            mutate(session, listOf("v2", "reviews"),
                JSONObject().put("kind", review.kind).put("action", "delete").put("id", review.id), synchronize = true)
            review.taskId?.let { store.writeDraft(session, it, "") }
            val draftKey = if (review.kind == "task") review.taskId?.let { "task:$it" } else "capture:${review.id}"
            draftKey?.let { drafts.remove(session, it) }
            updateLocalDrafts(session)
            mutableState.update { it.copy(editor = null, success = "草稿已删除") }
        }
    }

    fun buyCard(card: MarketCard) {
        val session = state.value.session ?: return
        action(if (card.status == "waitlist") "正在申请…" else "正在购买…") {
            mutate(session, listOf("v2", "cards", card.id, "purchase"), JSONObject(), synchronize = true)
            mutableState.update { it.copy(success = if (card.status == "waitlist") "已申请候补，等待主持人审核" else "已购买，可在卡包查看") }
        }
    }

    fun claimPacket(notice: Notice) {
        val session = state.value.session ?: return
        action("正在领取…") {
            mutate(session, listOf("v2", "announcements", notice.id, "claim"), JSONObject())
            mutableState.update { it.copy(success = "已领取游戏红包", claimedNotices = it.claimedNotices + notice.id) }
        }
    }

    fun downloadAttachment(attachment: Attachment, destination: Uri) {
        val session = state.value.session ?: return
        val id = attachment.id ?: return
        action("正在下载…") {
            val resolver = getApplication<Application>().contentResolver
            try {
                api.downloadMedia(session, id) { resolver.openOutputStream(destination) ?: throw IOException("Cannot open destination") }
            } catch (error: Exception) {
                withContext(kotlinx.coroutines.NonCancellable + Dispatchers.IO) {
                    runCatching { android.provider.DocumentsContract.deleteDocument(resolver, destination) }
                }
                throw error
            }
            mutableState.update { it.copy(success = "附件已下载") }
        }
    }

    fun locationError(message: String) = showError(message)

    fun locateOnMapOnly() {
        val current = state.value
        val room = current.room ?: return
        if (current.mapLocating || current.syncProblem != null || !room.locationSharing.publicActive || !room.viewer.active) return
        mutableState.update { it.copy(mapLocating = true) }
        viewModelScope.launch {
            try {
                val location = currentPlayerLocation(getApplication()) ?: run {
                    showError("地图暂时无法取得本机位置，请检查系统定位后重试。")
                    return@launch
                }
                mutableState.update {
                    if (it.room?.viewer?.id != room.viewer.id || !it.room.locationSharing.publicActive) it
                    else it.copy(mapSelf = Position(room.viewer.id, room.viewer.nickname, location.latitude, location.longitude,
                        location.accuracy.toDouble(), java.time.Instant.ofEpochMilli(location.time)))
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                showError(error.playerMessage())
            } finally {
                mutableState.update { it.copy(mapLocating = false) }
            }
        }
    }

    fun shareLocationOnce() {
        val session = state.value.session ?: return
        val room = state.value.room ?: return
        val app = getApplication<Application>()
        if (!room.locationSharing.enabled || !room.canSendLocations() ||
            LocationReports.state.value.pendingStop.isNotEmpty()) {
            showError("当前无法上报位置。")
            return
        }
        action("正在定位…") {
            val location = currentPlayerLocation(app)
            if (location == null) {
                LocationReports.issue(app, session, LocationIssue.WAITING_FIX)
                throw IllegalStateException("定位未返回，请检查系统定位后重试。")
            }
            if (LocationReports.state.value.pendingStop.isNotEmpty()) return@action
            try {
                mutate(session, listOf("v2", "location"), location.sample("once", includeTimestamp = false))
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                LocationReports.issue(app, session, if (error is ApiError) LocationIssue.NOT_ACCEPTED else LocationIssue.NETWORK)
                throw error
            }
            LocationReports.success(app, session, "once", location)
            mutableState.update { it.copy(success = "已发送当前位置") }
        }
    }

    fun setLocationConsent(enabled: Boolean, penalty: Boolean = false) {
        val session = state.value.session ?: return
        val room = state.value.room ?: return
        if (enabled && !penalty && (!room.locationSharing.enabled || !room.canSendLocations() ||
            LocationReports.state.value.pendingStop.isNotEmpty())) {
            showError("当前无法开启自动上报。")
            return
        }
        val application = getApplication<Application>()
        if (!enabled) LocationSharingService.stopMode(application, penalty)
        action(if (enabled) "正在开启…" else "正在关闭…") {
            val body = JSONObject().put("enabled", enabled)
            if (penalty) body.put("scope", "penalty")
            LocationReports.consentLock.withLock {
                if (enabled && LocationReports.isStopped(application, session,
                        if (penalty) LocationSharingService.PENALTY else LocationSharingService.AUTO)) return@action
                mutate(session, listOf("v2", "location", "consent"), body, synchronize = true)
                if (enabled && (penalty || LocationReports.state.value.pendingStop.isEmpty())) {
                    LocationSharingService.allowMode(application, penalty)
                }
            }
            mutableState.update { it.copy(success = when {
                enabled && penalty -> "已开始区域校验"
                enabled -> "已开启自动上报"
                penalty -> "已停止区域校验"
                else -> "已停止自动上报并撤回位置"
            }) }
        }
    }

    fun setPublicLocationConsent(enabled: Boolean) {
        val session = state.value.session ?: return
        val room = state.value.room ?: return
        if (enabled && (!room.locationSharing.enabled || !room.canSendLocations() || room.locationSharing.publicationMode == null ||
            LocationReports.state.value.pendingStop.isNotEmpty())) {
            showError("当前无法授权公开位置。")
            return
        }
        action(if (enabled) "正在授权…" else "正在取消公开授权…") {
            val body = JSONObject().put("enabled", enabled).put("scope", "public")
            LocationReports.consentLock.withLock {
                if (enabled && LocationReports.state.value.pendingStop.isNotEmpty()) return@action
                mutate(session, listOf("v2", "location", "consent"), body, synchronize = true)
            }
            mutableState.update { it.copy(success = if (enabled) "已允许向本房间玩家公开位置" else "已取消向玩家公开位置") }
        }
    }

    fun setLiveLocationConsent(consent: LiveLocationConsent, enabled: Boolean) {
        val session = state.value.session ?: return
        val room = state.value.room ?: return
        if (consent == LiveLocationConsent.STOP) {
            stopLocationSharing()
            return
        }
        if (!room.locationSharing.liveTracking || (enabled && !room.canSendLocations()) ||
            (enabled && LocationReports.state.value.pendingStop.isNotEmpty()) ||
            (enabled && consent == LiveLocationConsent.JOIN && (!room.locationSharing.publicActive || !room.liveLocationEligible))) {
            showError("实时共享状态已变化，请刷新后重试。")
            return
        }
        val application = getApplication<Application>()
        val mode = LocationSharingService.LIVE_REPORTING
        action(if (enabled) "正在开启位置上报…" else "正在更新位置授权…") {
            val running = mode in LocationSharingService.modes.value
            if (!enabled && running) {
                LocationSharingService.stopMode(application, mode)
                withTimeoutOrNull(1_000L) { LocationSharingService.modes.first { mode !in it } }
            }
            val body = JSONObject().put("enabled", enabled).put("scope", consent.wireValue)
            LocationReports.consentLock.withLock {
                if (LocationReports.state.value.pendingStop.isNotEmpty()) return@action
                mutate(session, listOf("v2", "location", "consent"), body, synchronize = true)
                if ((enabled || running) && state.value.room?.liveReportMode() != null &&
                    LocationReports.state.value.pendingStop.isEmpty()) {
                    LocationSharingService.allowMode(application, mode)
                }
            }
            val message = when (consent) {
                LiveLocationConsent.AUTO -> if (enabled) "已开启自动定位" else "已关闭自动定位"
                LiveLocationConsent.JOIN -> if (enabled) "已加入本次实时共享" else "已退出本次实时共享"
                LiveLocationConsent.STOP -> "已停止位置上报并撤回位置"
            }
            mutableState.update { it.copy(success = message) }
        }
    }

    fun resumeLiveLocation() {
        if (state.value.room?.liveReportMode() == null || LocationReports.state.value.pendingStop.isNotEmpty()) {
            showError("实时共享状态已变化，请刷新后重试。")
            return
        }
        action("正在恢复位置上报…") {
            LocationSharingService.allowMode(getApplication(), LocationSharingService.LIVE_REPORTING)
        }
    }

    fun stopLocationSharing() {
        val current = state.value
        val session = current.session ?: return
        val app = getApplication<Application>()
        val status = LocationReports.state.value
        if (status.stopping) return
        val pending = status.pendingStop
        val scopes = pending.ifEmpty {
            if (current.room?.locationSharing?.liveTracking == true) setOf(LiveLocationConsent.STOP.wireValue)
            else setOf("auto")
        }
        LocationReports.queueStop(app, session, scopes)
        LocationSharingService.stopMode(app, LocationSharingService.LIVE_REPORTING)
        LocationSharingService.stopMode(app, LocationSharingService.AUTO)
        viewModelScope.launch {
            try {
                LocationReports.sendStops(app, session, api)
                applyRoom(session, api.room(session))
                mutableState.update { it.copy(success = "已停止位置共享", actionError = null) }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                refresh()
            }
        }
    }

    fun leaveRoom() {
        val session = state.value.session ?: return
        action("正在退出…") {
            mutate(session, listOf("leave"), JSONObject(), refreshAfter = false)
            forgetSession(session)
        }
    }

    fun discardSession() {
        if (state.value.busy != null) return
        action("正在退出…") { forgetSession(state.value.session) }
    }

    private suspend fun forgetSession(session: Session?) {
        withContext(Dispatchers.IO) { store.clearSession(session) }
        photoJob?.cancel()
        session?.let(drafts::clear)
        if (session != null) LocationReports.clear(getApplication(), session)
        if (session != null) notifications.clear(session)
        LocationSharingService.stopAll(getApplication())
        mutableState.update { PlayerState(restoring = false, lastHost = it.lastHost) }
        reconcileFeed()
    }

    private fun updateEditor(transform: (ReviewEditorState) -> ReviewEditorState) {
        mutableState.update { it.copy(editor = it.editor?.let(transform)) }
    }

    private fun updateDraft(transform: (ReviewEditorState) -> ReviewEditorState) {
        updateEditor(transform)
        state.value.editor?.let(::persistEditor)
    }

    private fun persistEditor(editor: ReviewEditorState) {
        val session = state.value.session ?: return
        if (state.value.room?.phase == Phase.ENDED || editor.draftKey == null) return
        drafts.save(session, editor)
        updateLocalDrafts(session)
    }

    private fun updateLocalDrafts(session: Session) {
        mutableState.update { it.copy(localDrafts = drafts.list(session)) }
    }

    private fun showError(message: String) {
        mutableState.update { it.copy(actionError = message, success = null) }
    }

    private fun action(label: String, block: suspend () -> Unit) {
        if (state.value.busy != null || state.value.restoring) return
        mutableState.update { it.copy(busy = label, actionError = null, success = null) }
        viewModelScope.launch {
            try {
                block()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (error: Exception) {
                showError(error.playerMessage())
                refresh()
            } finally {
                mutableState.update { it.copy(busy = null) }
            }
        }
    }

    private suspend fun mutate(
        session: Session, path: List<String>, body: JSONObject,
        refreshAfter: Boolean = true, synchronize: Boolean = false
    ): Room? {
        val fingerprint = path.joinToString("/") + "\n" + body
        val key = withContext(Dispatchers.IO) { store.operationKey(session.playerId, fingerprint) }
        try {
            api.mutate(session, path, body, key)
        } catch (error: ApiError) {
            if (error.status in 400..499 && error.status != 429) store.forgetOperation(session.playerId, fingerprint)
            throw error
        }
        return if (synchronize) {
            val room = api.room(session)
            applyRoom(session, room)
            store.forgetOperation(session.playerId, fingerprint)
            room
        } else {
            store.forgetOperation(session.playerId, fingerprint)
            if (refreshAfter) refresh()
            null
        }
    }

    private fun applyRoom(session: Session, room: Room) {
        val current = state.value
        if (current.session != session || (current.room?.revision ?: -1) > room.revision) return
        val endedNow = current.room?.phase != Phase.ENDED && room.phase == Phase.ENDED
        if (endedNow) {
            photoJob?.cancel()
            store.clearRoomDrafts(session)
            drafts.clear(session)
            LocationReports.roomEnded(getApplication(), session)
        }
        val history = notifications.compare(session, current.room, room)
        LocationSharingService.updateLiveTracking(session, room)
        if (!room.canSendLocations()) {
            LocationSharingService.stopAll(getApplication())
        } else {
            if (room.locationSharing.liveTracking || !room.locationSharing.enabled || !room.locationConsent) {
                LocationSharingService.stopMode(getApplication(), penalty = false)
            }
            if (room.phase != Phase.ACTIVE || !room.penaltyLocationConsent || room.penalties.none { it.status == "active" }) {
                LocationSharingService.stopMode(getApplication(), penalty = true)
            }
        }
        mutableState.update {
            val editor = it.editor?.let { open ->
                val review = room.reviews.firstOrNull { entry -> entry.id == open.id }
                if (review != null && review.status !in EDITABLE_REVIEW_STATUSES) {
                    open.copy(status = review.status, note = review.note, answer = review.answer.orEmpty(), dirty = false)
                } else open
            }
            it.copy(room = room, roomReceivedAt = SystemClock.elapsedRealtime(),
                syncProblem = null, sessionUnavailable = false, editor = if (endedNow) null else editor,
                localDrafts = if (endedNow) emptyList() else it.localDrafts, history = history,
                mapSelf = it.mapSelf.takeIf { room.locationSharing.publicActive && room.viewer.active })
        }
    }

    private fun reconcileFeed() {
        val session = state.value.session
        val liveReporting = LocationSharingService.LIVE_REPORTING in LocationSharingService.modes.value
        if ((!foreground && !notifications.enabled() && !liveReporting) || session == null) {
            feed?.cancel()
            feed = null
            changes = null
            mutableState.update { it.copy(socketConnected = false) }
            return
        }
        if (feed?.isActive == true) return
        val invalidations = Channel<Unit>(Channel.CONFLATED)
        changes = invalidations
        feed = viewModelScope.launch {
            launch { followSocket(session, invalidations) }
            try {
                while (true) {
                    try {
                        val room = api.room(session)
                        applyRoom(session, room)
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (error: Exception) {
                        val unavailable = error is ApiError && error.status in setOf(401, 403, 404, 410)
                        mutableState.update {
                            if (it.session != session) return@update it
                            val message = if (unavailable) "房间暂时无法验证你的身份。可重试或退出本机房间。" else error.playerMessage()
                            it.copy(syncProblem = message, sessionUnavailable = unavailable)
                        }
                    }
                    val current = state.value
                    if (current.socketConnected && current.room?.locationSharing?.let { it.liveTracking && it.publicActive } == true) {
                        delay(500L)
                    }
                    val delayMillis = if (current.socketConnected && current.syncProblem == null) 25_000L else 5_000L
                    withTimeoutOrNull(delayMillis) { invalidations.receive() }
                }
            } finally {
                invalidations.cancel()
            }
        }
    }

    private suspend fun followSocket(session: Session, invalidations: Channel<Unit>) {
        var backoff = 1_000L
        while (true) {
            try {
                api.events(session).collect { event ->
                    if (event == FeedEvent.Connected) {
                        backoff = 1_000L
                        mutableState.update { if (it.session == session) it.copy(socketConnected = true) else it }
                    }
                    invalidations.trySend(Unit)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Exception) {
                // Periodic room requests continue while the live connection retries.
            }
            mutableState.update { if (it.session == session) it.copy(socketConnected = false) else it }
            invalidations.trySend(Unit)
            delay(backoff)
            backoff = (backoff * 2).coerceAtMost(12_000L)
        }
    }

}

internal fun Room.viewerCanPlay(): Boolean = phase == Phase.ACTIVE && viewer.active && viewer.role in setOf(Role.HUMAN, Role.GHOST)

internal fun Room.secondsAt(receivedAt: Long, now: Long): Int {
    if (phase == Phase.WAITING) return durationMinutes.coerceAtLeast(0) * 60
    if (phase != Phase.ACTIVE) return remainingSeconds.coerceAtLeast(0)
    val initialMillis = deadline?.let { Duration.between(serverNow, it).toMillis() } ?: remainingSeconds * 1000L
    val millisLeft = (initialMillis - (now - receivedAt)).coerceAtLeast(0L)
    return ((millisLeft + 999L) / 1_000L).toInt()
}

internal fun String.unicodeLength() = codePointCount(0, length)

private fun Throwable.playerMessage(): String = when (this) {
    is ApiError -> when {
        message?.any { it in '\u4E00'..'\u9FFF' } == true -> message.orEmpty()
        status == 401 || status == 403 -> "房间拒绝了这次操作，请同步房间后重试。"
        status == 404 -> "找不到房间或对应内容，请检查房间码。"
        status == 409 -> "房间状态刚刚变化，请刷新后重试。"
        status == 429 -> "请求过于频繁，请稍后重试。"
        status >= 500 -> "服务器暂时无法处理，请稍后重试。"
        status == 413 -> "内容超出服务器限制，请换一张较小的照片。"
        else -> "服务器未接受这次操作，请检查填写的内容。"
    }
    is java.net.UnknownHostException -> "无法找到服务器，请检查地址和网络。"
    is javax.net.ssl.SSLException -> "无法建立 HTTPS 连接，请检查服务器地址和证书。"
    is SecurityException -> "请在系统设置中允许定位后重试。"
    is IllegalStateException -> message?.takeIf { it.any { ch -> ch in '\u4E00'..'\u9FFF' } } ?: "暂时无法完成操作，请重试。"
    is IOException -> "暂时无法连接服务器，请检查网络后重试。"
    is JSONException -> "服务器返回的内容无法读取，请检查服务器地址。"
    else -> "暂时无法完成操作，请重试。"
}


internal val EDITABLE_REVIEW_STATUSES = setOf("draft", "pending", "rejected")

private fun Review.hasSameSubject(kind: String, taskId: String?, targetId: String?) =
    this.kind == kind && when (kind) {
        "task" -> taskId != null && this.taskId == taskId
        "capture" -> targetId != null && this.targetId == targetId
        else -> false
    }

internal fun Room.canSendLocations() = viewer.active && phase in setOf(Phase.ACTIVE, Phase.PAUSED)

internal fun ReviewEditorState.canSubmit(room: Room): Boolean {
    if ((status != null && status != "draft" && status != "rejected") || !room.viewerCanPlay()) return false
    return when (kind) {
        "task" -> answer.isNotBlank() && room.tasks.any { it.id == taskId && it.claimed && it.eligible && !it.expired } &&
            room.reviews.none { it.id != id && it.kind == "task" && it.taskId == taskId && it.status in setOf("pending", "approved") }
        "capture" -> room.viewer.role == Role.GHOST && hasPhoto &&
            room.players.any { it.id == targetId && it.active && it.role == Role.HUMAN } &&
            room.captures.none { it.id != id && it.ghostId == room.viewer.id && it.targetId == targetId && it.status == "pending" }
        "purchase" -> room.cards.any { it.id == cardId && it.status != "blocked" && room.viewer.score >= it.price }
        else -> false
    }
}
