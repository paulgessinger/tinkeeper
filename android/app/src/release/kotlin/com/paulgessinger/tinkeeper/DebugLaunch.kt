package com.paulgessinger.tinkeeper

import android.content.Context
import android.content.Intent
import com.paulgessinger.tinkeeper.app.AppModel

/** Only debug builds can skip signing in. */
@Suppress("UNUSED_PARAMETER")
fun launchForDebugging(context: Context, model: AppModel, intent: Intent) = Unit
