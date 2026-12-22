package com.paulgessinger.tinkeeper.app

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.paulgessinger.tinkeeper.api.ApiException

/** What a page shows from the server. A failed refresh keeps what was there. */
class PageLoader<T : Any>(private val model: AppModel) {
    var value by mutableStateOf<T?>(null)
        private set
    var problem by mutableStateOf<String?>(null)
        private set
    private var latest = 0

    suspend fun load(fetch: suspend () -> T) {
        latest += 1
        val current = latest
        try {
            val new = fetch()
            if (current != latest) return
            value = new
            problem = null
        } catch (error: ApiException) {
            val message = model.report(error)
            if (current == latest) problem = message
        }
    }

    fun clear() {
        latest += 1
        value = null
        problem = null
    }
}
