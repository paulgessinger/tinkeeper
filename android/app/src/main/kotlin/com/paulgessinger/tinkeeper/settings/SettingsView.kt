package com.paulgessinger.tinkeeper.settings

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.paulgessinger.tinkeeper.BuildConfig
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.api.User
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.app.PageLoader
import com.paulgessinger.tinkeeper.design.PageTitle
import com.paulgessinger.tinkeeper.design.ProblemLine
import com.paulgessinger.tinkeeper.design.Refreshable
import com.paulgessinger.tinkeeper.design.Skeleton
import com.paulgessinger.tinkeeper.design.SkeletonBlock
import com.paulgessinger.tinkeeper.design.Theme
import com.paulgessinger.tinkeeper.design.plainTopBarColors
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SettingsView(api: TinkeeperApi, model: AppModel, user: PageLoader<User>, modifier: Modifier = Modifier) {
    val scope = rememberCoroutineScope()
    var isSigningOut by remember { mutableStateOf(false) }
    var signOutProblem by remember { mutableStateOf<String?>(null) }
    val load: suspend () -> Unit = { user.load { api.me() } }
    LaunchedEffect(Unit) { load() }

    fun signOut() {
        isSigningOut = true
        scope.launch {
            try {
                api.signOut()
                model.signedOut()
            } catch (_: ApiException.SignedOut) {
                model.signedOut()
            } catch (error: ApiException) {
                signOutProblem = model.report(error)
            } finally {
                isSigningOut = false
            }
        }
    }

    Column(modifier.fillMaxSize().background(Theme.colors.background)) {
        TopAppBar({ PageTitle("Settings") }, colors = plainTopBarColors())
        Refreshable(load, Modifier.weight(1f)) {
            Column(
                Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(20.dp),
            ) {
                Section("Account") {
                    val name = user.value?.name
                    Entry("Signed in as") {
                        if (name != null || user.problem != null) {
                            Value(name ?: "Unknown")
                        } else {
                            Skeleton { SkeletonBlock(80, 16) }
                        }
                    }
                    Entry("Server") { Value(model.server?.let(ServerAddress::display) ?: "Example data") }
                    user.problem?.let { problem ->
                        ProblemLine(problem, Modifier.padding(horizontal = 16.dp, vertical = 8.dp))
                        TextButton({ scope.launch { load() } }) { Text("Try again") }
                    }
                }
                Section {
                    TextButton(::signOut, Modifier.fillMaxWidth().heightIn(min = 52.dp), enabled = !isSigningOut) {
                        Text("Sign out", color = Theme.colors.danger, style = MaterialTheme.typography.bodyLarge)
                    }
                }
                Section {
                    Entry("Version") { Value("${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})") }
                }
                AppMark(Modifier.align(Alignment.CenterHorizontally).padding(top = 12.dp).size(44.dp))
            }
        }
    }

    signOutProblem?.let { problem ->
        AlertDialog(
            onDismissRequest = { signOutProblem = null },
            title = { Text("The server could not be told") },
            text = { Text("$problem You can sign out on this phone only.") },
            confirmButton = {
                TextButton(model::signedOut) { Text("Sign out here only", color = Theme.colors.danger) }
            },
            dismissButton = { TextButton({ signOutProblem = null }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun Section(title: String? = null, content: @Composable ColumnScope.() -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (title != null) {
            Text(
                title,
                Modifier.semantics { heading() },
                color = Theme.colors.secondary,
                style = MaterialTheme.typography.labelLarge,
            )
        }
        Column(Modifier.fillMaxWidth().background(Theme.colors.fill, RoundedCornerShape(16.dp)), content = content)
    }
}

@Composable
private fun Entry(label: String, value: @Composable () -> Unit) {
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = 52.dp)
            .padding(horizontal = 16.dp, vertical = 8.dp)
            .semantics(mergeDescendants = true) {},
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(label, Modifier.padding(end = 16.dp), style = MaterialTheme.typography.bodyLarge)
        value()
    }
}

@Composable
private fun Value(text: String) {
    Text(
        text,
        color = Theme.colors.secondary,
        style = MaterialTheme.typography.bodyLarge,
        textAlign = TextAlign.End,
    )
}
