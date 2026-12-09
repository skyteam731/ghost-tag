package com.ghosttag.client

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import java.security.MessageDigest
import java.util.UUID
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import org.json.JSONObject

internal class LocalStore(context: Context) {
    private val preferences = context.getSharedPreferences("player_state", Context.MODE_PRIVATE)

    fun lastHost(): String = preferences.getString("last_host", "").orEmpty()

    fun readSession(): Session? {
        val encoded = preferences.getString("session", null) ?: return null
        val payload = Base64.decode(encoded, Base64.NO_WRAP)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, sessionKey(), GCMParameterSpec(128, payload.copyOfRange(0, 12)))
        val content = JSONObject(cipher.doFinal(payload, 12, payload.size - 12).decodeToString())
        return Session(
            content.getString("host"), content.getString("code"),
            content.getString("token"), content.getString("playerId")
        )
    }

    fun saveSession(session: Session, joinFingerprint: String) {
        val content = JSONObject().put("host", session.host).put("code", session.code)
            .put("token", session.token).put("playerId", session.playerId)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, sessionKey())
        val encoded = Base64.encodeToString(cipher.iv + cipher.doFinal(content.toString().encodeToByteArray()), Base64.NO_WRAP)
        check(preferences.edit().putString("session", encoded).putString("last_host", session.host)
            .remove(operationPreference("join", joinFingerprint)).commit())
    }

    fun clearSession(session: Session?) {
        val editor = preferences.edit().remove("session")
        if (session != null) {
            roomPreferenceKeys(session, includeOperations = true).forEach(editor::remove)
        }
        check(editor.commit())
    }

    fun clearRoomDrafts(session: Session) {
        val editor = preferences.edit()
        roomPreferenceKeys(session, includeOperations = false).forEach(editor::remove)
        editor.apply()
    }

    fun draft(session: Session, taskId: String): String = preferences.getString(draftPreference(session, taskId), "").orEmpty()

    fun writeDraft(session: Session, taskId: String, text: String) {
        val key = draftPreference(session, taskId)
        val edit = preferences.edit()
        if (text.isEmpty()) edit.remove(key) else edit.putString(key, text)
        edit.apply()
    }

    @Synchronized
    fun operationKey(scope: String, fingerprint: String): String {
        val key = operationPreference(scope, fingerprint)
        return preferences.getString(key, null) ?: UUID.randomUUID().toString().also {
            check(preferences.edit().putString(key, it).commit())
        }
    }

    @Synchronized
    fun forgetOperation(scope: String, fingerprint: String) {
        preferences.edit().remove(operationPreference(scope, fingerprint)).apply()
    }

    private fun operationPreference(scope: String, fingerprint: String) =
        "operation.${secureHash(scope)}.${secureHash(fingerprint)}"

    private fun draftPreference(session: Session, taskId: String) =
        "draft.${secureHash(session.playerId)}.${secureHash(taskId)}"

    private fun roomPreferenceKeys(session: Session, includeOperations: Boolean): List<String> {
        val playerScope = secureHash(session.playerId)
        return preferences.all.keys.filter {
            it.startsWith("draft.$playerScope.") || (includeOperations && it.startsWith("operation.$playerScope."))
        }
    }

    @Synchronized
    private fun sessionKey(): SecretKey {
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        val keyGenerator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        keyGenerator.init(KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .build())
        return keyGenerator.generateKey()
    }

    private companion object {
        const val KEY_ALIAS = "ghost_tag_player_session_v1"
    }
}

internal fun secureHash(value: String) =
    MessageDigest.getInstance("SHA-256").digest(value.encodeToByteArray()).joinToString("") { "%02x".format(it) }
