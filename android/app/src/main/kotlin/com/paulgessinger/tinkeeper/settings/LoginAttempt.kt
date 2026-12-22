package com.paulgessinger.tinkeeper.settings

import com.paulgessinger.tinkeeper.api.LoginExchange
import java.net.URI
import java.net.URISyntaxException
import java.net.URLDecoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Base64
import kotlinx.serialization.Serializable
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl

/** Proof that the app which redeems the code is the one that asked for it (RFC 7636). */
object Pkce {
    fun challenge(verifier: String): String =
        base64Url(MessageDigest.getInstance("SHA-256").digest(verifier.encodeToByteArray()))

    /** 256 random bits, 43 characters. */
    fun random(): String = base64Url(ByteArray(32).also { SecureRandom().nextBytes(it) })

    private fun base64Url(data: ByteArray): String = Base64.getUrlEncoder().withoutPadding().encodeToString(data)
}

/** One attempt to sign in, see "Signing in" in `api/README.md`. */
@Serializable
data class LoginAttempt(
    private val address: String,
    private val state: String = Pkce.random(),
    private val verifier: String = Pkce.random(),
) {
    val server: HttpUrl get() = address.toHttpUrl()

    val url: HttpUrl
        get() = server.newBuilder()
            .addPathSegment("login")
            .addQueryParameter("client", "app")
            .addQueryParameter("state", state)
            .addQueryParameter("code_challenge", Pkce.challenge(verifier))
            .build()

    /**
     * What to exchange for a session, after `tinkeeper://login?code=…&state=…` was opened. Null if that does not belong
     * to this attempt, because any app or page can open such an address.
     */
    fun exchange(callback: String): LoginExchange? {
        val parts = try {
            URI(callback)
        } catch (_: URISyntaxException) {
            return null
        }
        val items = parts.rawQuery.orEmpty().split('&').map { it.substringBefore('=') to it.substringAfter('=', "") }
        fun value(name: String): String? =
            items.singleOrNull { it.first == name }?.let { URLDecoder.decode(it.second, "UTF-8") }

        val code = value("code")
        val isOurs = parts.scheme == "tinkeeper" && parts.host == "login" && value("state") == state
        return if (isOurs && !code.isNullOrEmpty()) LoginExchange(code, verifier) else null
    }
}
