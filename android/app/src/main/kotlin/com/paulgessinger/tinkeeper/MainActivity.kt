package com.paulgessinger.tinkeeper

import android.app.Application
import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.app.KeystoreVault
import com.paulgessinger.tinkeeper.app.RootView
import com.paulgessinger.tinkeeper.app.SessionStore
import com.paulgessinger.tinkeeper.design.Packages

class TinkeeperApplication : Application() {
    val model by lazy {
        val store = SessionStore(getSharedPreferences("session", MODE_PRIVATE), KeystoreVault)
        AppModel(store).apply { restore() }
    }

    override fun onCreate() {
        super.onCreate()
        Packages.load(assets.open("packages.json").use { it.readBytes().decodeToString() })
    }
}

class MainActivity : ComponentActivity() {
    private val model get() = (application as TinkeeperApplication).model

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        // Not when Android brings back the activity with the intent of long ago.
        if (savedInstanceState == null) open(intent)
        setContent { RootView(model) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        open(intent)
    }

    private fun open(intent: Intent) {
        launchForDebugging(this, model, intent)
        // Only sign-in is interested in it.
        if (intent.data?.scheme == "tinkeeper" && model.api == null) model.loginAnswer = intent.dataString
    }
}
