package com.paulgessinger.tinkeeper.app

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.ServerApi
import com.paulgessinger.tinkeeper.api.Session
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import java.time.Instant
import okhttp3.HttpUrl

class AppModel(val store: SessionStore) {
    /** Null while signed out. */
    var api by mutableStateOf<TinkeeperApi?>(null)
        private set

    /** Null while signed out and when running on examples. */
    var server by mutableStateOf<HttpUrl?>(null)
        private set

    /** Changes whenever the stock may have changed. Pages load again when it does. */
    var stockRevision by mutableIntStateOf(0)
        private set

    /** Why the user has to sign in again, if it was not their own choice. */
    var signInNotice by mutableStateOf<String?>(null)
        private set

    /** `tinkeeper://login?…`, opened by the login page and not dealt with yet. */
    var loginAnswer by mutableStateOf<String?>(null)

    /** Not for sessions given when launching a debug build. */
    private var keepsSession = false

    /** Starts signed in if there is a session. */
    fun restore(now: Instant = Instant.now()) {
        val server = store.server ?: return
        val session = store.session?.takeIf { it.expiresAt > now } ?: return
        signedIn(ServerApi(server, session.token), server)
        keepsSession = true
    }

    /** Until the app is closed. */
    fun signedIn(api: TinkeeperApi, server: HttpUrl? = null) {
        this.server = server
        this.api = api
        signInNotice = null
    }

    /** Keeps the session, so that the next launch starts signed in. */
    fun signedIn(server: HttpUrl, session: Session) {
        store.server = server
        store.session = session
        signedIn(ServerApi(server, session.token), server)
        keepsSession = true
    }

    fun signedOut() {
        api = null
        server = null
        if (keepsSession) store.session = null
        keepsSession = false
    }

    /**
     * The one place to take errors from the server to. Returns to sign-in if the session has ended. Otherwise returns
     * what to tell the user, or null if there is nothing to tell.
     */
    fun report(error: ApiException): String? {
        if (error !is ApiException.SignedOut) return error.message
        if (api != null) {
            signedOut()
            signInNotice = "Your session has ended. Please sign in again."
        }
        return null
    }

    fun stockChanged() {
        stockRevision += 1
    }
}
