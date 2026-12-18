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
import java.time.Instant
import java.util.Locale
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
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
    private var locationSampleJob: Job? = null
    private var locationStopJob: Job? = null
    private var preauthorizedLocation: Session? = null
    private val notifications = MatchNotifications(application)

    init {
        restoreSession()
        viewModelScope.launch {
            LocationSharingService.modes.collect { reconcileFeed() }
        }
        viewModelScope.launch {
            LocationReports.state.map { it.retryableStopPending }.distinctUntilChanged().collect { pending ->
                reconcileFeed()
                if (pending) refresh()
            }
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
        if (foreground == value) return
        foreground = value
        if (value && feed?.isActive == true) refresh()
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

    fun setReady(ready: Boolean) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room ?: return
        val readyPlayerIds = room.readyPlayerIds ?: return
        if (current.sessionUnavailable || room.phase != Phase.WAITING || !room.viewer.active || room.viewer.role == Role.GM ||
            (room.viewer.id in readyPlayerIds) == ready) return
        action(UPDATING_READY) {
            mutate(session, listOf("v2", "ready"), JSONObject().put("ready", ready),
                synchronize = true, operationRevision = room.revision)
        }
    }

    fun claim(task: GameTask, openEditor: Boolean = false) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room ?: return
        val now = current.playingTime(room)
        if (!room.viewerCanPlay() || room.isStayRestricted(now) || current.syncProblem != null ||
            room.tasks.none { it.id == task.id && it.published && it.eligible && !it.teamTaken && !room.taskExpired(it, now) && !it.claimed }) return
        action("正在领取…") {
            mutate(session, listOf("tasks", task.id, "claim"), JSONObject(), synchronize = true)
            mutableState.update { it.copy(success = "已领取任务") }
            if (openEditor) editTask(task.id)
        }
    }

    fun unlockTaskHint(taskId: String, cardId: String) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room ?: return
        val task = room.tasks.firstOrNull { it.id == taskId } ?: return
        if (current.syncProblem != null || !room.canUnlockTaskHint(task, current.playingTime(room)) ||
            room.taskHintCards().none { it.id == cardId }) return
        action("正在解锁提示…") {
            mutate(session, listOf("v2", "tasks", taskId, "hint"), JSONObject().put("cardId", cardId), synchronize = true)
        }
    }

    fun editTask(taskId: String) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room ?: return
        val task = room.tasks.firstOrNull { it.id == taskId } ?: return
        if (room.phase == Phase.ENDED) return
        val prior = room.taskReviews(task.id).preferredTaskReview()
        val saved = drafts.get(session, "task:$taskId")
        if (prior != null) {
            openReview(prior)
        } else if (saved != null) {
            openLocalDraft(saved)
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
        val current = state.value
        val session = current.session ?: return
        val editor = review.editor()
        val local = editor.draftKey?.let { drafts.get(session, it) }
        if (local != null && (local.id == null || local.id == review.id) && editor.canEdit(current.room, current.room?.let(current::playingTime))) {
            openLocalDraft(local)
            return
        }
        showEditor(editor)
        if (review.hasPhoto) loadPreview(review.id)
    }

    fun requestCardUse(card: MarketCard) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room ?: return
        if (!room.canRequestCardUse(card.id)) return
        val prior = room.redeemReviews(card.id).filter { it.status in EDITABLE_REVIEW_STATUSES }.preferredTaskReview()
        val local = drafts.get(session, "redeem:${card.id}")
        when {
            prior != null -> openReview(prior)
            local != null -> openLocalDraft(local)
            else -> showEditor(ReviewEditorState("redeem", "申请使用「${card.title}」", cardId = card.id))
        }
    }

    fun startCapture() {
        val session = state.value.session ?: return
        val current = drafts.get(session, "capture:new")
        if (current == null) showEditor(ReviewEditorState("capture", "抓捕报告")) else openLocalDraft(current)
    }

    fun openLocalDraft(draft: ReviewDraft) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room
        val now = room?.let(current::playingTime)
        if (room?.phase == Phase.ENDED) return
        val review = room?.reviews?.firstOrNull { it.id == draft.id } ?: room?.reviews?.firstOrNull {
            draft.id == null && it.hasSameSubject(draft.kind, draft.taskId, draft.targetId, draft.cardId) &&
                (it.status == "draft" && it.answer.orEmpty() == draft.answer.trim() ||
                    it.status == "pending" && draft.kind == "redeem")
        }
        if (review != null && !review.editor().canEdit(room, now)) {
            openReview(review)
            return
        }
        if (draft.kind == "task" && room != null && now != null && room.tasks.any { it.id == draft.taskId && room.taskExpired(it, now) }) {
            val pending = room.taskReviews(draft.taskId).firstOrNull { it.status == "pending" }
            if (pending != null) {
                openReview(pending)
                return
            }
        }
        val serverPhoto = review?.hasPhoto ?: (!draft.photoChanged && draft.hasPhoto)
        val editor = ReviewEditorState(
            kind = draft.kind, title = draft.title, id = review?.id ?: draft.id, status = review?.status ?: draft.status,
            taskId = draft.taskId, targetId = draft.targetId, cardId = draft.cardId, note = review?.note,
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
        val current = state.value
        if (answer.unicodeLength() > 1000 || current.editor?.canEdit(current.room, current.room?.let(current::playingTime)) != true) return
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
        val editor = opened.editor ?: return
        val key = editor.draftKey ?: return
        if (editor.kind !in setOf("task", "capture") || !editor.canEdit(opened.room, opened.room?.let(opened::playingTime))) {
            afterRead()
            return
        }
        photoJob?.cancel()
        updateEditor { it.copy(photoLoading = true, photoError = null) }
        photoJob = viewModelScope.launch {
            try {
                val photo = withContext(Dispatchers.IO) { readTaskPhoto(getApplication<Application>().contentResolver, uri) }
                val latest = state.value
                if (latest.session != session || latest.editor?.draftKey != key ||
                    latest.editor?.canEdit(latest.room, latest.room?.let(latest::playingTime)) != true) {
                    if (latest.session == session && latest.editor?.draftKey == key) updateEditor { it.copy(photoLoading = false) }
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
        val current = state.value
        val editor = current.editor ?: return
        if (editor.kind !in setOf("task", "capture") || !editor.canEdit(current.room, current.room?.let(current::playingTime))) return
        photoJob?.cancel()
        val session = current.session ?: return
        editor.draftKey?.let { drafts.removePhoto(session, it) }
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
        val now = current.playingTime(room)
        if (!editor.canEdit(room, now) || submit && !editor.canSubmit(room, now)) return
        if (editor.photoLoading || current.syncProblem != null) return
        val verb = if (submit) "submit" else "draft"
        action(if (submit) "正在提交…" else "正在保存…") {
            val existing = editor.id ?: room.reviews.firstOrNull {
                it.status == "draft" && it.hasSameSubject(editor.kind, editor.taskId, editor.targetId, editor.cardId)
            }?.id
            val body = withContext(Dispatchers.Default) { editor.reviewBody(verb, existing) }
            val knownIds = room.reviews.map(Review::id).toSet()
            val latest = mutate(session, listOf("v2", "reviews"), body, synchronize = true)
                ?: error("Missing review snapshot")
            if (submit) {
                editor.draftKey?.let { drafts.remove(session, it) }
                val feedback = if (editor.kind == "redeem") "用卡申请已送审，通过后扣除 1 张" else "已提交，请在审核查看进度"
                mutableState.update { it.copy(editor = null, success = feedback) }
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
        val current = state.value
        val session = current.session ?: return
        val phase = current.room?.phase ?: return
        if (current.syncProblem != null || review.status != "draft" || phase in setOf(Phase.SETTLING, Phase.ENDED) ||
            review.kind == "redeem" && phase !in setOf(Phase.ACTIVE, Phase.PAUSED)) return
        action("正在删除…") {
            mutate(session, listOf("v2", "reviews"), review.editor().reviewBody("delete"), synchronize = true)
            review.taskId?.let { store.writeDraft(session, it, "") }
            val draftKey = review.editor().draftKey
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

    fun activateCard(card: MarketCard, targetId: String? = null) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room ?: return
        val effect = card.effect?.takeIf { it in setOf("skipShare", "bonus3", "stay3") } ?: return
        val quantity = room.inventory[card.id] ?: 0
        if (!room.viewerCanPlay() || current.syncProblem != null || quantity < 1 ||
            (effect == "stay3" && (targetId == null || room.players.none { it.id == targetId && it.isOpponentOf(room.viewer) }))) return
        action("正在使用卡片…") {
            val body = JSONObject().put("playEffect", effect).put("expectedCardQuantity", quantity).apply {
                if (effect == "stay3") put("targetId", targetId)
            }
            mutate(session, listOf("v2", "cards", card.id, "activate"), body, synchronize = true)
            mutableState.update { it.copy(success = when (effect) {
                "skipShare" -> "已使用跳过共享卡，将跳过下一轮公开共享"
                "bonus3" -> "已使用加分卡，获得 3 分"
                else -> "已对目标玩家使用停留卡，对方 3 分钟内不能领取或送审任务"
            }) }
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
        if (current.mapLocating || !room.canUseLocalMap()) return
        mutableState.update { it.copy(mapLocating = true) }
        viewModelScope.launch {
            try {
                val location = currentPlayerLocation(getApplication()) ?: run {
                    showError("地图暂时无法取得本机位置，请检查系统定位后重试。")
                    return@launch
                }
                mutableState.update {
                    if (it.room?.viewer?.id != room.viewer.id || !it.room.canUseLocalMap()) it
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
        if (room.skipShareActive || !room.canSendMapLocations() || !room.locationSharing.enabled || LocationReports.state.value.sharingStopPending) {
            showError("当前无法上报位置。")
            return
        }
        val job = action("正在定位…") {
            val location = currentPlayerLocation(app)
            if (location == null) {
                LocationReports.issue(app, session, LocationIssue.WAITING_FIX)
                throw IllegalStateException("定位未返回，请检查系统定位后重试。")
            }
            val latest = state.value
            if (latest.session != session || latest.room?.canSendMapLocations() != true ||
                !latest.room.locationSharing.enabled || LocationReports.state.value.sharingStopPending) return@action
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
        if (job != null) locationSampleJob = job
    }

    fun setLocationConsent(enabled: Boolean, penalty: Boolean = false) {
        val session = state.value.session ?: return
        val room = state.value.room ?: return
        if (!enabled && !penalty) {
            stopLocationSharing()
            return
        }
        if (enabled && (penalty && !room.canSendLocations() || !penalty && (!room.locationSharing.enabled ||
            !room.canSendMapLocations() || LocationReports.state.value.sharingStopPending))) {
            showError("当前无法开启自动上报。")
            return
        }
        val application = getApplication<Application>()
        if (!enabled) LocationSharingService.stopMode(application, penalty)
        action(if (enabled) "正在开启…" else "正在关闭…") {
            val body = JSONObject().put("enabled", enabled)
            if (penalty) body.put("scope", "penalty")
            val lock = if (penalty) LocationReports.penaltyConsentLock else LocationReports.consentLock
            lock.withLock {
                if (enabled && LocationReports.isStopped(application, session,
                        if (penalty) LocationSharingService.PENALTY else LocationSharingService.AUTO)) return@action
                mutate(session, listOf("v2", "location", "consent"), body, synchronize = true)
                val latest = state.value.room
                if (enabled && (penalty && latest?.canSendLocations() == true || !penalty && latest?.canSendMapLocations() == true &&
                    !LocationReports.state.value.sharingStopPending)) {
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
        if (enabled && (!room.locationSharing.enabled || !room.canSendMapLocations() || room.locationSharing.publicationMode == null ||
            LocationReports.state.value.sharingStopPending)) {
            showError("当前无法授权公开位置。")
            return
        }
        action(if (enabled) "正在授权…" else "正在取消公开授权…") {
            val body = JSONObject().put("enabled", enabled).put("scope", "public")
            LocationReports.consentLock.withLock {
                if (enabled && LocationReports.state.value.sharingStopPending) return@action
                mutate(session, listOf("v2", "location", "consent"), body, synchronize = true)
            }
            mutableState.update { it.copy(success = if (enabled) "已允许向本房间玩家公开位置" else "已取消向玩家公开位置") }
        }
    }

    fun setLiveLocationConsent(
        consent: LiveLocationConsent, enabled: Boolean, expectedWindowId: String? = null,
        historyConsent: Boolean? = null, historyOnly: Boolean = false
    ) {
        val current = state.value
        val session = current.session ?: return
        val room = current.room ?: return
        if (consent == LiveLocationConsent.STOP ||
            (consent == LiveLocationConsent.AUTO && !enabled && room.phase == Phase.WAITING)) {
            stopLocationSharing()
            return
        }
        val windowChoice = consent == LiveLocationConsent.JOIN
        if (windowChoice && (!room.locationSharing.publicActive || room.liveWindowId != expectedWindowId)) {
            showError("这次公开共享已结束，请重新选择。")
            return
        }
        val application = getApplication<Application>()
        if (windowChoice && !enabled) {
            LocationReports.queueStop(application, session, setOf(windowExitScope(expectedWindowId)))
            val snapshotFresh = current.syncProblem == null && SystemClock.elapsedRealtime() - current.roomReceivedAt <= 5_000L
            retryLocationStops(session, tryLegacyExit = expectedWindowId == null && snapshotFresh)
            return
        }
        val allowed = if (consent == LiveLocationConsent.AUTO) room.canAuthorizeLiveAuto() else
            room.liveRoundOpen(room.serverNow.plusMillis((SystemClock.elapsedRealtime() - current.roomReceivedAt).coerceAtLeast(0L))) &&
                !room.skipShareActive && current.syncProblem == null
        if (!room.locationSharing.liveTracking || (enabled && !allowed) ||
            (enabled && LocationReports.state.value.sharingStopPending) ||
            (windowChoice && (!room.liveLocationEligible ||
                (expectedWindowId != null && LocationReports.state.value.windowExitPending(expectedWindowId))))) {
            showError("实时共享状态已变化，请刷新后重试。")
            return
        }
        val mode = LocationSharingService.LIVE_REPORTING
        if (historyOnly && (historyConsent == null || !room.liveLocationJoined || !room.locationSharing.retainLastPoint || expectedWindowId == null)) {
            showError("当前轮次已变化，请重新确认回看授权。")
            return
        }
        action(if (enabled && !historyOnly) "正在开启位置上报…" else "正在更新位置授权…") {
            val running = mode in LocationSharingService.modes.value
            if (!enabled && running) {
                LocationSharingService.stopMode(application, mode)
                withTimeoutOrNull(1_000L) { LocationSharingService.modes.first { mode !in it } }
            }
            val body = if (historyOnly) JSONObject().put("enabled", historyConsent).put("scope", "liveHistory")
                else JSONObject().put("enabled", enabled).put("scope", consent.wireValue)
            if (windowChoice && expectedWindowId != null) {
                body.put("windowId", expectedWindowId)
                if (!historyOnly && room.locationSharing.retainLastPoint && historyConsent != null) body.put("historyConsent", historyConsent)
            }
            LocationReports.consentLock.withLock {
                if (LocationReports.state.value.sharingStopPending) return@action
                if (windowChoice && state.value.room?.let {
                        !it.liveRoundOpen(it.serverNow) || it.liveWindowId != expectedWindowId || it.skipShareActive ||
                            !it.liveLocationEligible || (room.liveLocationJoined && !it.liveLocationJoined)
                    } != false) return@action
                mutate(session, listOf("v2", "location", "consent"), body, synchronize = true,
                    operationRevision = room.revision)
                if (windowChoice && expectedWindowId == null) {
                    LocationReports.discardStops(application, session, setOf(windowExitScope(null)))
                }
                if (!historyOnly && (enabled || running) && state.value.room?.liveReportMode() != null &&
                    !LocationReports.state.value.sharingStopPending) {
                    LocationSharingService.allowMode(application, mode)
                }
            }
            // Consent and history status come from the latest room. A persistent success
            // banner would outlive the window after an exit, pause or roster change.
        }
    }

    fun resumeLiveLocation() {
        val room = state.value.room
        val delivery = LocationReports.state.value
        if (room == null || room.liveReportMode(delivery.windowExitPending(room.liveWindowId)) == null || delivery.sharingStopPending) {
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
        val scopes = if (current.room?.locationSharing?.liveTracking == true) setOf(LiveLocationConsent.STOP.wireValue)
            else setOf("auto")
        LocationReports.queueStop(app, session, scopes)
        preauthorizedLocation = null
        locationSampleJob?.cancel()
        LocationSharingService.stopMode(app, LocationSharingService.LIVE_REPORTING)
        LocationSharingService.stopMode(app, LocationSharingService.AUTO)
        retryLocationStops(session)
    }

    private fun retryLocationStops(session: Session, tryLegacyExit: Boolean = false) {
        val delivery = LocationReports.state.value
        if (state.value.session != session || delivery.playerId != session.playerId || delivery.stopping ||
            (!delivery.retryableStopPending && !tryLegacyExit) || locationStopJob?.isActive == true) return
        locationStopJob = viewModelScope.launch {
            if (LocationReports.sendStops(getApplication(), session, api, tryLegacyExit)) refresh()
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
        locationSampleJob?.cancel()
        locationStopJob?.cancel()
        preauthorizedLocation = null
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

    private fun action(label: String, block: suspend () -> Unit): Job? {
        if (state.value.busy != null || state.value.restoring) return null
        mutableState.update { it.copy(busy = label, actionError = null, success = null) }
        return viewModelScope.launch {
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
        refreshAfter: Boolean = true, synchronize: Boolean = false, operationRevision: Long? = null
    ): Room? {
        val fingerprint = path.joinToString("/") + "\n" + body
        val storedKey = withContext(Dispatchers.IO) { store.operationKey(session.playerId, fingerprint) }
        // Derive a key per revision while keeping one stored key per desired state.
        val key = if (operationRevision == null) storedKey
            else UUID.nameUUIDFromBytes("$storedKey:$operationRevision".encodeToByteArray()).toString()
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
        if (current.session != session || current.room?.let {
                it.revision > room.revision || (it.revision == room.revision && it.serverNow.isAfter(room.serverNow))
            } == true) return
        val app = getApplication<Application>()
        val sharing = room.locationSharing
        if (!room.canSendLocations()) locationSampleJob?.cancel()
        val endedNow = current.room?.phase != Phase.ENDED && room.phase == Phase.ENDED
        if (endedNow) {
            photoJob?.cancel()
            store.clearRoomDrafts(session)
            drafts.clear(session)
            LocationReports.roomEnded(app, session)
        }
        LocationReports.reconcileStops(app, session, room)
        if (room.liveReportMode() != LiveReportMode.PUBLIC || current.room?.liveWindowId != room.liveWindowId) {
            LocationReports.clearPublicPosition(session)
        }
        if (sharing.sharingDisabled) {
            locationSampleJob?.cancel()
            LocationSharingService.stopMode(app, LocationSharingService.LIVE_REPORTING)
        }
        if (!room.canAuthorizeLiveAuto() || !room.liveAutoConsent || LocationReports.state.value.sharingStopPending) {
            preauthorizedLocation = null
        } else if (room.phase == Phase.WAITING || (room.phase == Phase.PAUSED && current.room?.liveAutoConsent == false)) {
            preauthorizedLocation = session
        }
        val history = notifications.compare(session, current.room, room)
        LocationSharingService.updateLiveTracking(session, room)
        if (room.phase != Phase.PAUSED && !room.canSendLocations() || !room.viewer.active) {
            LocationSharingService.stopAll(app)
        } else {
            if (sharing.sharingDisabled || sharing.liveTracking || !sharing.enabled || !room.locationConsent) {
                LocationSharingService.stopMode(app, penalty = false)
            }
            if (room.phase != Phase.ACTIVE || !room.penaltyLocationConsent || room.penalties.none { it.status == "active" }) {
                LocationSharingService.stopMode(app, penalty = true)
            }
        }
        val sharingJustDisabled = sharing.sharingDisabled && current.room?.locationSharing?.sharingDisabled != true
        var restoreSubmittedPhoto: String? = null
        mutableState.update {
            val editor = it.editor?.let { open ->
                val review = room.reviews.firstOrNull { entry -> entry.id == open.id }
                val authoritative = review?.editor()
                if (authoritative != null && (!authoritative.canEdit(room) &&
                    (open.status != authoritative.status || open.dirty || open.photoChanged || open.canEdit(current.room)) ||
                    !open.dirty && (open.status != authoritative.status || open.answer != authoritative.answer || open.note != authoritative.note))) {
                    if (authoritative.hasSavedPhoto) restoreSubmittedPhoto = authoritative.id
                    authoritative
                } else if (authoritative != null && open.status != authoritative.status) {
                    open.copy(status = authoritative.status, note = authoritative.note)
                } else open
            }
            it.copy(room = room, roomReceivedAt = SystemClock.elapsedRealtime(),
                syncProblem = null, sessionUnavailable = false, editor = if (endedNow) null else editor,
                localDrafts = if (endedNow) emptyList() else it.localDrafts, history = history,
                mapSelf = it.mapSelf.takeIf { room.canUseLocalMap() && !sharingJustDisabled })
        }
        restoreSubmittedPhoto?.takeUnless { endedNow }?.let {
            photoJob?.cancel()
            loadPreview(it)
        }
        if (foreground && preauthorizedLocation == session && room.liveReportMode() != null && app.hasLocationPermission()) {
            if (runCatching { LocationSharingService.allowMode(app, LocationSharingService.LIVE_REPORTING) }.isSuccess) {
                preauthorizedLocation = null
            }
        }
    }

    private fun reconcileFeed() {
        val session = state.value.session
        val liveReporting = LocationSharingService.LIVE_REPORTING in LocationSharingService.modes.value
        val delivery = LocationReports.state.value
        val pendingStop = session?.playerId == delivery.playerId && delivery.retryableStopPending
        if ((!foreground && !notifications.enabled() && !liveReporting && !pendingStop) || session == null) {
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
                        if (room.viewer.active && room.phase in setOf(Phase.WAITING, Phase.ACTIVE, Phase.PAUSED)) {
                            retryLocationStops(session)
                        }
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
                    val delayMillis = if (current.socketConnected && current.syncProblem == null &&
                        !LocationReports.state.value.retryableStopPending) 25_000L else 5_000L
                    val elapsedMillis = (SystemClock.elapsedRealtime() - current.roomReceivedAt).coerceAtLeast(0L)
                    val planDelay = if (current.syncProblem == null) current.room?.nextPlanRefreshDelayMillis(elapsedMillis) else null
                    withTimeoutOrNull(minOf(delayMillis, planDelay ?: delayMillis)) { invalidations.receive() }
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

internal const val UPDATING_READY = "正在更新准备状态…"

internal fun Room.viewerCanPlay(): Boolean = phase == Phase.ACTIVE && viewer.active && viewer.role in setOf(Role.HUMAN, Role.GHOST)

internal fun Room.taskHintCards(): List<MarketCard> = cards.filter { it.isTaskHint && (inventory[it.id] ?: 0) > 0 }

internal fun Room.canUnlockTaskHint(task: GameTask, now: Instant = playingTime()): Boolean = viewerCanPlay() && task.published && task.claimed &&
    task.eligible && !task.teamTaken && !taskExpired(task, now) && task.hintAvailable && task.hint == null &&
    reviews.none { it.kind == "task" && it.taskId == task.id && it.status in setOf("pending", "approved") }

internal fun PlayerState.playingTime(room: Room) = room.playingTime((SystemClock.elapsedRealtime() - roomReceivedAt).coerceAtLeast(0L))

internal fun Room.playingTime(elapsedMillis: Long = 0L): Instant = when (phase) {
    Phase.ACTIVE -> serverNow.plusMillis(elapsedMillis)
    Phase.PAUSED -> pausedAt ?: serverNow
    else -> serverNow
}

internal fun Room.matchDeadline() = deadline ?: serverNow.plusSeconds(remainingSeconds.toLong())

internal fun Room.taskExpired(task: GameTask, now: Instant = playingTime()) = task.expired ||
    task.endsAt?.let { it <= now } == true || phase == Phase.ACTIVE && matchDeadline() <= now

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

private fun Review.hasSameSubject(kind: String, taskId: String?, targetId: String?, cardId: String?) =
    this.kind == kind && when (kind) {
        "task" -> taskId != null && this.taskId == taskId
        "capture" -> targetId != null && this.targetId == targetId
        "redeem" -> cardId != null && this.cardId == cardId
        else -> false
    }

internal fun Room.canSendLocations() = viewer.active && phase == Phase.ACTIVE

internal fun Room.canSendMapLocations() = canSendLocations() && !locationSharing.sharingDisabled

internal fun Room.canAuthorizeLiveAuto() = locationSharing.liveTracking && !locationSharing.sharingDisabled &&
    viewer.active && phase in setOf(Phase.WAITING, Phase.ACTIVE, Phase.PAUSED)

internal fun Room.canUseLocalMap() = viewer.active && (liveRoundOpen(serverNow) || locationSharing.sharingDisabled)
internal fun Room.isStayRestricted(now: Instant = playingTime()) = staySecondsAt(now) > 0

internal fun Room.staySecondsAt(now: Instant): Long {
    val millis = when (phase) {
        Phase.PAUSED -> stayRemainingSeconds?.let { it * 1000L }
            ?: stayUntil?.let { Duration.between(playingTime(), it).toMillis() }
        Phase.ACTIVE -> stayUntil?.let { Duration.between(now, it).toMillis() }
            ?: stayRemainingSeconds?.let { it * 1000L - Duration.between(serverNow, now).toMillis() }
        else -> null
    } ?: 0L
    return (millis.coerceAtLeast(0L) + 999L) / 1000L
}

internal fun Review.editor() = ReviewEditorState(
    kind = kind, title = title, id = id, status = status, taskId = taskId, targetId = targetId,
    cardId = cardId, note = note, answer = answer.orEmpty(), hasSavedPhoto = hasPhoto, photoLoading = hasPhoto
)

internal fun ReviewEditorState.reviewBody(action: String, reviewId: String? = id) =
    JSONObject().put("kind", kind).put("action", action).apply {
        reviewId?.let { put("id", it) }
        if (action != "delete") {
            taskId?.let { put("taskId", it) }
            targetId?.let { put("targetId", it) }
            cardId?.let { put("cardId", it) }
            if (kind != "purchase") put("answer", answer.trim())
            if (kind != "redeem" && photoChanged) put("photo", photo?.let { Base64.encodeToString(it, Base64.NO_WRAP) }.orEmpty())
        } else if (kind == "redeem") put("cardId", cardId)
    }

internal fun Room.taskReviews(taskId: String?) = reviews.filter { it.kind == "task" && it.taskId == taskId }

internal fun Room.redeemReviews(cardId: String) = reviews.filter { it.kind == "redeem" && it.cardId == cardId }

internal fun List<Review>.preferredTaskReview(): Review? = minByOrNull {
    when (it.status) { "approved" -> 0; "pending" -> 1; "draft" -> 2; "rejected" -> 3; else -> 4 }
}

internal fun Room.canRequestCardUse(cardId: String?) = manualCardReview && viewer.active &&
    viewer.role in setOf(Role.HUMAN, Role.GHOST) && phase in setOf(Phase.ACTIVE, Phase.PAUSED) &&
    cards.any { it.id == cardId && it.effect.isNullOrEmpty() && (inventory[it.id] ?: 0) > 0 }

internal fun ReviewEditorState.isExpiredPendingTask(room: Room?, now: Instant? = room?.playingTime()) =
    kind == "task" && status == "pending" && room != null && now != null &&
        room.tasks.any { it.id == taskId && room.taskExpired(it, now) }

internal fun ReviewEditorState.canEdit(room: Room?, now: Instant? = room?.playingTime()): Boolean {
    if (status != null && status !in EDITABLE_REVIEW_STATUSES || isExpiredPendingTask(room, now) ||
        room?.phase in setOf(Phase.SETTLING, Phase.ENDED)) return false
    return when (kind) {
        "task", "capture", "purchase" -> true
        "redeem" -> room == null || room.canRequestCardUse(cardId)
        else -> false
    }
}

internal fun ReviewEditorState.canSubmit(room: Room, now: Instant = room.playingTime()): Boolean {
    if (!canEdit(room, now) || !room.viewerCanPlay() || room.matchDeadline() <= now ||
        status == "pending" && (id == null || !dirty || kind == "purchase")) return false
    return when (kind) {
        "task" -> !room.isStayRestricted(now) && answer.isNotBlank() && room.tasks.any {
            it.id == taskId && it.published && it.claimed && it.eligible && !it.teamTaken && !room.taskExpired(it, now)
        } &&
            room.reviews.none { it.id != id && it.kind == "task" && it.taskId == taskId && it.status in setOf("pending", "approved") }
        "capture" -> room.viewer.role == Role.GHOST && hasPhoto &&
            room.players.any { it.id == targetId && it.active && it.role == Role.HUMAN } &&
            room.captures.none { it.id != id && it.ghostId == room.viewer.id && it.targetId == targetId && it.status == "pending" }
        "purchase" -> room.cards.any { it.id == cardId && it.status != "blocked" && room.viewer.score >= it.price }
        "redeem" -> cardId != null && answer.trim().unicodeLength() <= 1000 &&
            room.redeemReviews(cardId).none { it.id != id && it.status == "pending" }
        else -> false
    }
}
