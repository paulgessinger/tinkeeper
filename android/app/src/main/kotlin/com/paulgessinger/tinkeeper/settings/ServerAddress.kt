package com.paulgessinger.tinkeeper.settings

import java.net.URI
import java.net.URISyntaxException
import okhttp3.HttpUrl

/** Turns what somebody types into the address of a server. */
object ServerAddress {
    /** The message is for the user. */
    sealed class Problem(override val message: String) : Exception(message) {
        class Invalid : Problem("This is not a server address. Enter something like tinkeeper.example.org.")
        class Insecure : Problem("http is only possible for servers on your own network. Use https for this one.")
    }

    /** Only scheme, host and port are kept, so that a pasted page address works too. */
    fun parse(text: String): HttpUrl {
        val trimmed = text.trim()
        // HttpUrl accepts too much, such as "https:example.org" and "10.0.1".
        val parts = try {
            URI(if ("://" in trimmed) trimmed else "https://$trimmed")
        } catch (_: URISyntaxException) {
            throw Problem.Invalid()
        }
        val scheme = parts.scheme?.lowercase()
        val host = parts.host?.lowercase()?.removeSurrounding("[", "]")
        if (scheme !in listOf("http", "https") || host == null || !isPlausible(host)) throw Problem.Invalid()
        if (scheme == "http" && !isLocal(host)) throw Problem.Insecure()
        return try {
            HttpUrl.Builder().scheme(scheme!!).host(host).apply { if (parts.port != -1) port(parts.port) }.build()
        } catch (_: IllegalArgumentException) {
            throw Problem.Invalid()
        }
    }

    /** Without the scheme when it is https, which is what people expect. */
    fun display(url: HttpUrl): String = "$url".removePrefix("https://").removeSuffix("/")

    /**
     * Names without a dot, `.local`, and addresses that are never routed on the internet.
     * 100.64.0.0/10 is included because Tailscale uses it, and encrypts by itself.
     */
    private fun isLocal(host: String): Boolean {
        if (':' in host) return host == "::1" || Regex("^(fe[89ab][0-9a-f]|f[cd][0-9a-f]{2}):").containsMatchIn(host)
        val ip = ipv4(host) ?: return '.' !in host || host.endsWith(".local")
        return when (ip[0]) {
            10, 127 -> true
            192 -> ip[1] == 168
            169 -> ip[1] == 254
            172 -> ip[1] in 16..31
            100 -> ip[1] in 64..127
            else -> false
        }
    }

    /** Digits and dots only must be a real address: "10.0.1" is a typing mistake. */
    private fun isPlausible(host: String): Boolean =
        ':' in host || ipv4(host) != null || host.any { !it.isDigit() && it != '.' }

    private fun ipv4(host: String): List<Int>? {
        val numbers = host.split('.').map { part -> part.toIntOrNull()?.takeIf { it in 0..255 } ?: return null }
        return numbers.takeIf { it.size == 4 }
    }
}
