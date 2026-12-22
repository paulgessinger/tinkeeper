package com.paulgessinger.tinkeeper

import android.content.SharedPreferences
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.LoginExchange
import com.paulgessinger.tinkeeper.api.Session
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.app.SessionStore
import com.paulgessinger.tinkeeper.app.Vault
import com.paulgessinger.tinkeeper.settings.LocalNetwork
import com.paulgessinger.tinkeeper.settings.LoginAttempt
import com.paulgessinger.tinkeeper.settings.Pkce
import com.paulgessinger.tinkeeper.settings.ServerAddress
import java.net.InetAddress
import java.time.Instant
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class ServerAddressTest {
    @Test
    fun accepts() {
        for ((text, url) in listOf(
            "tinkeeper.example.org" to "https://tinkeeper.example.org",
            "  Tinkeeper.Example.org/ " to "https://tinkeeper.example.org",
            "https://food.example.org:8443/login?x=1" to "https://food.example.org:8443",
            "https://food.example.org:443" to "https://food.example.org",
            "https://me:secret@food.example.org" to "https://food.example.org",
            "localhost:8377" to "https://localhost:8377",
            "http://localhost:8377" to "http://localhost:8377",
            "http://nas.local" to "http://nas.local",
            "http://nas" to "http://nas",
            "http://192.168.1.5:8377" to "http://192.168.1.5:8377",
            "http://100.101.102.103" to "http://100.101.102.103",
            "http://[fd7a:115c::1]:8377" to "http://[fd7a:115c::1]:8377",
        )) {
            assertEquals("$url/", "${ServerAddress.parse(text)}")
        }
    }

    @Test
    fun refusesPlainHttpOutside() {
        for (text in listOf(
            "http://example.org", "http://172.32.0.1", "http://8.8.8.8", "http://100.128.0.1",
            "http://local.example.org", "http://10.example.org", "http://[2001:db8::1]",
        )) {
            assertThrows(text, ServerAddress.Problem.Insecure::class.java) { ServerAddress.parse(text) }
        }
    }

    @Test
    fun refusesNonsense() {
        for (text in listOf(
            "", "   ", "ftp://example.org", "https://", "two words", "a..b", "10.0.1", "example.org:99999",
        )) {
            assertThrows(text, ServerAddress.Problem.Invalid::class.java) { ServerAddress.parse(text) }
        }
    }

    @Test
    fun display() {
        assertEquals("example.org", ServerAddress.display(ServerAddress.parse("example.org")))
        assertEquals("http://nas", ServerAddress.display(ServerAddress.parse("http://nas")))
    }
}

class LocalNetworkTest {
    @Test
    fun whatIsLocal() {
        for (local in listOf("192.168.1.5", "10.0.2.2", "172.16.0.1", "169.254.1.1", "fe80::1", "fd00::1")) {
            assertTrue(local, LocalNetwork.isLocal(InetAddress.getByName(local)))
        }
        for (other in listOf("93.184.216.34", "100.101.102.103", "127.0.0.1", "2001:db8::1", "fd7a:115c:a1e0::1")) {
            assertFalse(other, LocalNetwork.isLocal(InetAddress.getByName(other)))
        }
    }
}

class LoginAttemptTest {
    private val attempt = LoginAttempt("https://example.org", state = "s", verifier = "v")

    /** RFC 7636, appendix B. */
    @Test
    fun loginPage() {
        val attempt = attempt.copy(verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        assertEquals(
            "https://example.org/login?client=app&state=s" +
                "&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
            "${attempt.url}",
        )
    }

    @Test
    fun randomValues() {
        val values = List(100) { Pkce.random() }.toSet()
        assertEquals(100, values.size)
        assertTrue(values.all { Regex("[A-Za-z0-9_-]{43}").matches(it) })
    }

    @Test
    fun callback() {
        assertEquals(LoginExchange("c+1", "v"), attempt.exchange("tinkeeper://login?code=c%2B1&state=s"))
    }

    @Test
    fun refusesOtherAnswers() {
        for (text in listOf(
            "tinkeeper://login?code=c&state=other", "tinkeeper://login?code=c", "tinkeeper://login?state=s",
            "tinkeeper://login?code=&state=s", "tinkeeper://other?code=c&state=s", "https://login?code=c&state=s",
            "tinkeeper://login?code=c&state=s&state=other", "tinkeeper://login", "tinkeeper:login",
            "tinkeeper://login?code=%&state=s", "tinkeeper://login?code=%zz&state=s",
        )) {
            assertNull(text, attempt.exchange(text))
        }
    }
}

class SessionTest {
    private val server = "https://example.org".toHttpUrl()
    private val store = emptyStore()

    private fun session(expiresIn: Long) =
        Examples.load<Session>("session").copy(expiresAt = Instant.now().plusSeconds(expiresIn))

    @Test
    fun survivesALaunch() {
        AppModel(store).signedIn(server, session(expiresIn = 1000))
        val next = AppModel(store).apply { restore() }
        assertNotNull(next.api)
        assertEquals(server, next.server)
    }

    @Test
    fun expiredSessionIsNotUsed() {
        AppModel(store).signedIn(server, session(expiresIn = -1))
        assertNull(AppModel(store).apply { restore() }.api)
    }

    @Test
    fun signingOutForgetsTheSessionButNotTheServer() {
        val model = AppModel(store)
        model.signedIn(server, session(expiresIn = 1000))
        assertNull(model.report(ApiException.SignedOut()))
        assertNull(model.api)
        assertNotNull(model.signInNotice)
        assertNull(store.session)
        assertEquals(server, store.server)
    }

    @Test
    fun otherErrorsAreForTheUser() {
        val model = AppModel(store)
        model.signedIn(server, session(expiresIn = 1000))
        assertEquals("Too bad", model.report(ApiException.Rejected("x", "Too bad")))
        assertNotNull(model.api)
    }

    @Test
    fun attemptIsKept() {
        val attempt = LoginAttempt("$server")
        store.attempt = attempt
        assertEquals(attempt, store.attempt)
        store.attempt = null
        assertNull(store.attempt)
    }
}

fun emptyStore() = SessionStore(MemoryPreferences(), PlainVault)

private object PlainVault : Vault {
    override fun lock(text: String) = "locked $text"
    override fun unlock(text: String) = text.removePrefix("locked ")
}

/** Only what [SessionStore] uses. */
private class MemoryPreferences : SharedPreferences, SharedPreferences.Editor {
    private val values = mutableMapOf<String, String?>()

    override fun getString(key: String, default: String?) = values[key] ?: default
    override fun putString(key: String, value: String?) = apply { values[key] = value }
    override fun remove(key: String) = apply { values.remove(key) }
    override fun edit() = this
    override fun apply() {}
    override fun commit() = true

    override fun clear() = TODO()
    override fun contains(key: String) = TODO()
    override fun getAll() = TODO()
    override fun getStringSet(key: String, default: Set<String>?) = TODO()
    override fun getInt(key: String, default: Int) = TODO()
    override fun getLong(key: String, default: Long) = TODO()
    override fun getFloat(key: String, default: Float) = TODO()
    override fun getBoolean(key: String, default: Boolean) = TODO()
    override fun putStringSet(key: String, value: Set<String>?) = TODO()
    override fun putInt(key: String, value: Int) = TODO()
    override fun putLong(key: String, value: Long) = TODO()
    override fun putFloat(key: String, value: Float) = TODO()
    override fun putBoolean(key: String, value: Boolean) = TODO()
    override fun registerOnSharedPreferenceChangeListener(l: SharedPreferences.OnSharedPreferenceChangeListener) = TODO()
    override fun unregisterOnSharedPreferenceChangeListener(l: SharedPreferences.OnSharedPreferenceChangeListener) = TODO()
}
