package com.paulgessinger.tinkeeper

import android.content.Context
import android.content.Intent
import com.paulgessinger.tinkeeper.api.ServerApi
import com.paulgessinger.tinkeeper.app.AppModel
import okhttp3.HttpUrl.Companion.toHttpUrl

/**
 * Skips signing in when started with `adb shell am start -n com.paulgessinger.tinkeeper/.MainActivity` and
 * `--ez examples true`, or `--es server <url> --es token <token>`.
 */
fun launchForDebugging(context: Context, model: AppModel, intent: Intent) {
    val server = intent.getStringExtra("server")
    val token = intent.getStringExtra("token")
    if (intent.getBooleanExtra("examples", false)) {
        model.signedIn(ExampleApi(context.applicationContext.assets))
    } else if (server != null && token != null) {
        val url = server.toHttpUrl()
        model.signedIn(ServerApi(url, token), url)
    }
}
