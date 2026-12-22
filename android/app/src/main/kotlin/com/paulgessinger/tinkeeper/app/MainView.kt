package com.paulgessinger.tinkeeper.app

import androidx.activity.compose.BackHandler
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.annotation.DrawableRes
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.material3.Icon
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.painterResource
import androidx.core.view.WindowCompat
import androidx.navigation3.runtime.entryProvider
import androidx.navigation3.ui.NavDisplay
import com.paulgessinger.tinkeeper.R
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.api.User
import com.paulgessinger.tinkeeper.design.Theme
import com.paulgessinger.tinkeeper.design.TinkeeperTheme
import com.paulgessinger.tinkeeper.settings.LocalNetwork
import com.paulgessinger.tinkeeper.settings.SettingsView
import com.paulgessinger.tinkeeper.settings.SignInView
import com.paulgessinger.tinkeeper.stock.ChangeConfirmation
import com.paulgessinger.tinkeeper.stock.ChangeProblem
import com.paulgessinger.tinkeeper.stock.HistoryPages
import com.paulgessinger.tinkeeper.stock.HistoryView
import com.paulgessinger.tinkeeper.stock.ParentView
import com.paulgessinger.tinkeeper.stock.StockChanges
import com.paulgessinger.tinkeeper.stock.StockPage
import com.paulgessinger.tinkeeper.stock.StockView
import java.util.UUID

@Composable
fun RootView(model: AppModel) {
    val isDark = isSystemInDarkTheme()
    val api = model.api
    val view = LocalView.current
    val window = LocalActivity.current?.window
    LaunchedEffect(isDark, api == null) {
        if (window == null) return@LaunchedEffect
        // The sign-in page is always dark green.
        WindowCompat.getInsetsController(window, view).run {
            isAppearanceLightStatusBars = !isDark && api != null
            isAppearanceLightNavigationBars = !isDark && api != null
        }
    }
    TinkeeperTheme(isDark) {
        Surface(Modifier.fillMaxSize(), color = Theme.colors.background) {
            if (api == null) SignInView(model) else key(api) { MainView(api, model) }
        }
    }
}

private sealed interface Route {
    data object Tabs : Route

    /** A parent product's page. The name is shown until the page has loaded. */
    data class Parent(val id: UUID, val name: String) : Route
}

private enum class Tab(val title: String, @DrawableRes val icon: Int) {
    STOCK("Stock", R.drawable.ic_shelves),
    HISTORY("History", R.drawable.ic_history),
    SETTINGS("Settings", R.drawable.ic_tune),
}

@Composable
private fun MainView(api: TinkeeperApi, model: AppModel) {
    val scope = rememberCoroutineScope()
    // Here, because a page is forgotten while another one covers it.
    val changes = remember { StockChanges(api, model, scope) }
    val stock = remember { StockPage(api, model) }
    val history = remember { HistoryPages(api, model) }
    val user = remember { PageLoader<User>(model) }
    val routes = remember { mutableStateListOf<Route>(Route.Tabs) }

    AskForLocalNetwork(model)
    NavDisplay(
        routes,
        onBack = { routes.removeLastOrNull() },
        transitionSpec = {
            (slideInHorizontally(tween(DURATION)) { it / 4 } + fadeIn(tween(DURATION)))
                .togetherWith(fadeOut(tween(DURATION)))
        },
        popTransitionSpec = {
            fadeIn(tween(DURATION))
                .togetherWith(slideOutHorizontally(tween(DURATION)) { it / 4 } + fadeOut(tween(DURATION)))
        },
        entryProvider = entryProvider {
            entry<Route.Tabs> {
                Tabs(changes) { tab, modifier ->
                    when (tab) {
                        Tab.STOCK -> StockView(
                            api,
                            model,
                            changes,
                            stock,
                            onOpen = { id, name ->
                                // A second tap can come while the page is still sliding in.
                                if (routes.last() == Route.Tabs) routes += Route.Parent(id, name)
                            },
                            modifier,
                        )
                        Tab.HISTORY -> HistoryView(history, changes, model.stockRevision, modifier)
                        Tab.SETTINGS -> SettingsView(api, model, user, modifier)
                    }
                }
            }
            entry<Route.Parent> { route ->
                ParentView(
                    api,
                    model,
                    changes,
                    route.id,
                    route.name,
                    stock.stock.value?.locations.orEmpty(),
                    onBack = { if (routes.last() == route) routes.removeLastOrNull() },
                    onMerged = { target ->
                        routes[routes.lastIndex] = Route.Parent(target.id, target.name)
                        model.stockChanged()
                    },
                )
            }
        },
    )
    ChangeProblem(changes)
}

/** Again after signing in, because Android takes back permissions of apps that are not used for a while. */
@Composable
private fun AskForLocalNetwork(model: AppModel) {
    val context = LocalContext.current
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { isGranted ->
        if (isGranted) model.stockChanged()
    }
    LaunchedEffect(Unit) {
        val server = model.server
        if (server != null && LocalNetwork.hasToAsk(context, server)) permission.launch(LocalNetwork.PERMISSION)
    }
}

private const val DURATION = 250

@Composable
private fun Tabs(changes: StockChanges, page: @Composable (Tab, Modifier) -> Unit) {
    var tab by rememberSaveable { mutableStateOf(Tab.STOCK) }
    val states = rememberSaveableStateHolder()
    BackHandler(enabled = tab != Tab.STOCK) { tab = Tab.STOCK }
    Column(Modifier.fillMaxSize().background(Theme.colors.background)) {
        states.SaveableStateProvider(tab) {
            page(tab, Modifier.weight(1f).consumeWindowInsets(WindowInsets.navigationBars))
        }
        ChangeConfirmation(changes)
        NavigationBar(containerColor = Theme.colors.fill) {
            for (choice in Tab.entries) {
                NavigationBarItem(
                    selected = tab == choice,
                    onClick = { tab = choice },
                    icon = { Icon(painterResource(choice.icon), null) },
                    label = { Text(choice.title) },
                )
            }
        }
    }
}
