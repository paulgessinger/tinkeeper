package com.paulgessinger.tinkeeper.app

import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import androidx.core.content.edit
import com.paulgessinger.tinkeeper.api.Session
import com.paulgessinger.tinkeeper.api.TinkeeperJson
import com.paulgessinger.tinkeeper.settings.LoginAttempt
import java.security.GeneralSecurityException
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlinx.serialization.SerializationException
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** Encrypts what may only be read on this phone. */
interface Vault {
    fun lock(text: String): String

    /** Null if it cannot be read, for example after moving to another phone. */
    fun unlock(text: String): String?
}

/** Who is signed in, and where. */
class SessionStore(private val settings: SharedPreferences, private val vault: Vault) {
    /** The server last signed in to. Stays after signing out, to offer it again. */
    var server: HttpUrl?
        get() = settings.getString("server", null)?.toHttpUrlOrNull()
        set(value) = settings.edit { putString("server", value?.toString()) }

    var session: Session?
        get() = read("session")
        set(value) = write("session", value)

    /** Kept while the login page is open, because Android may stop the app during that time. */
    var attempt: LoginAttempt?
        get() = read("attempt")
        set(value) = write("attempt", value)

    private inline fun <reified T : Any> read(key: String): T? {
        val text = settings.getString(key, null)?.let(vault::unlock) ?: return null
        return try {
            TinkeeperJson.decodeFromString<T>(text)
        } catch (_: SerializationException) {
            null
        }
    }

    private inline fun <reified T : Any> write(key: String, value: T?) = settings.edit {
        if (value == null) remove(key) else putString(key, vault.lock(TinkeeperJson.encodeToString(value)))
    }
}

/** With a key that never leaves the phone's Keystore. */
object KeystoreVault : Vault {
    private const val STORE = "AndroidKeyStore"
    private const val ALIAS = "session"
    private const val IV_SIZE = 12

    override fun lock(text: String): String {
        val cipher = cipher()
        cipher.init(Cipher.ENCRYPT_MODE, key() ?: createKey())
        return Base64.encodeToString(cipher.iv + cipher.doFinal(text.encodeToByteArray()), Base64.NO_WRAP)
    }

    override fun unlock(text: String): String? = try {
        val data = Base64.decode(text, Base64.NO_WRAP)
        val cipher = cipher()
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, data, 0, IV_SIZE))
        cipher.doFinal(data, IV_SIZE, data.size - IV_SIZE).decodeToString()
    } catch (_: GeneralSecurityException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    }

    private fun cipher(): Cipher = Cipher.getInstance("AES/GCM/NoPadding")

    private fun key(): SecretKey? = KeyStore.getInstance(STORE).run {
        load(null)
        getKey(ALIAS, null) as SecretKey?
    }

    private fun createKey(): SecretKey = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, STORE).run {
        init(
            KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build(),
        )
        generateKey()
    }
}
