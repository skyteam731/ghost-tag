package com.ghosttag.client

import android.content.Context
import android.util.AtomicFile
import java.io.File
import org.json.JSONObject

internal data class ReviewDraft(
    val key: String,
    val kind: String,
    val title: String,
    val id: String?,
    val taskId: String?,
    val targetId: String?,
    val status: String?,
    val answer: String,
    val photoChanged: Boolean,
    val hasPhoto: Boolean,
    val cardId: String? = null
)

internal class ReviewDraftStore(context: Context) {
    private val records = context.getSharedPreferences("review_drafts", Context.MODE_PRIVATE)
    private val storage = File(context.noBackupFilesDir, "review-evidence")
    private val camera = File(context.cacheDir, "evidence-camera")

    fun list(session: Session): List<ReviewDraft> = records.all.entries.asSequence()
        .filter { it.key.startsWith(prefix(session)) }
        .mapNotNull { (_, value) -> (value as? String)?.let(::decode) }
        .sortedWith(compareBy(ReviewDraft::kind, ReviewDraft::title))
        .toList()

    fun get(session: Session, key: String): ReviewDraft? =
        records.getString(preferenceKey(session, key), null)?.let(::decode)

    fun save(session: Session, editor: ReviewEditorState) {
        val key = editor.draftKey ?: return
        val data = JSONObject().put("key", key).put("kind", editor.kind).put("title", editor.title)
            .put("id", editor.id).put("taskId", editor.taskId).put("targetId", editor.targetId).put("cardId", editor.cardId)
            .put("status", editor.status).put("answer", editor.answer)
            .put("photoChanged", editor.photoChanged).put("hasPhoto", editor.hasPhoto)
        records.edit().putString(preferenceKey(session, key), data.toString()).apply()
    }

    fun readPhoto(session: Session, key: String): ByteArray? = runCatching {
        photoFile(session, key).openRead().use { input ->
            input.readBytes().takeIf { it.size in 1..MAX_PHOTO_BYTES }
        }
    }.getOrNull()

    fun writePhoto(session: Session, key: String, bytes: ByteArray) {
        require(bytes.size in 1..MAX_PHOTO_BYTES)
        val file = photoFile(session, key)
        val stream = file.startWrite()
        try {
            stream.write(bytes)
            file.finishWrite(stream)
        } catch (error: Exception) {
            file.failWrite(stream)
            throw error
        }
    }

    fun removePhoto(session: Session, key: String) = photoFile(session, key).delete()

    fun remove(session: Session, key: String) {
        records.edit().remove(preferenceKey(session, key)).apply()
        removePhoto(session, key)
    }

    fun clear(session: Session) {
        val editor = records.edit()
        records.all.keys.filter { it.startsWith(prefix(session)) }.forEach(editor::remove)
        editor.apply()
        sessionFolder(session).deleteRecursively()
        camera.listFiles()?.filter { it.isFile }?.forEach(File::delete)
    }

    fun newCameraFile(): File {
        camera.mkdirs()
        camera.listFiles()?.filter { it.isFile && System.currentTimeMillis() - it.lastModified() > 86_400_000L }
            ?.forEach(File::delete)
        return File.createTempFile("photo-", ".jpg", camera)
    }

    fun cameraFile(name: String): File? = File(camera, name)
        .takeIf { it.name == name && it.parentFile == camera && name.startsWith("photo-") && name.endsWith(".jpg") }

    private fun prefix(session: Session) = "${secureHash(session.playerId)}."
    private fun preferenceKey(session: Session, key: String) = prefix(session) + secureHash(key)
    private fun sessionFolder(session: Session) = File(storage, secureHash(session.playerId))
    private fun photoFile(session: Session, key: String) = AtomicFile(File(sessionFolder(session), "${secureHash(key)}.jpg"))

    private fun decode(value: String): ReviewDraft? = runCatching {
        val fields = JSONObject(value)
        fun optional(key: String) = fields.optString(key).takeIf { it.isNotEmpty() && it != "null" }
        ReviewDraft(fields.getString("key"), fields.getString("kind"), fields.getString("title"), optional("id"),
            optional("taskId"), optional("targetId"), optional("status"), fields.optString("answer"),
            fields.optBoolean("photoChanged"), fields.optBoolean("hasPhoto"), optional("cardId"))
    }.getOrNull()
}

internal val ReviewEditorState.draftKey: String?
    get() = localKey ?: when (kind) {
        "task" -> taskId?.let { "task:$it" }
        "capture" -> "capture:${id ?: "new"}"
        "redeem" -> cardId?.let { "redeem:$it" }
        else -> null
    }
