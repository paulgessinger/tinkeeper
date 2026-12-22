package com.paulgessinger.tinkeeper.settings

import android.content.ActivityNotFoundException
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.browser.customtabs.CustomTabsIntent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.layout.wrapContentWidth
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.net.toUri
import androidx.lifecycle.compose.LifecycleResumeEffect
import com.paulgessinger.tinkeeper.R
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.ServerApi
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.design.PackageArt
import com.paulgessinger.tinkeeper.design.PackageDrawing
import com.paulgessinger.tinkeeper.design.ProblemLine
import com.paulgessinger.tinkeeper.design.ShelfBoard
import com.paulgessinger.tinkeeper.design.Theme
import com.paulgessinger.tinkeeper.design.TinkeeperTheme
import kotlinx.coroutines.launch
import okhttp3.HttpUrl

private enum class Step { IDLE, CHECKING, IN_BROWSER, EXCHANGING }

@Composable
fun SignInView(model: AppModel) {
    val context = LocalContext.current
    val focus = LocalFocusManager.current
    val scope = rememberCoroutineScope()
    val server = remember { model.store.server }
    var address by remember { mutableStateOf("") }
    var isEditing by remember { mutableStateOf(false) }
    var step by remember { mutableStateOf(Step.IDLE) }
    var problem by remember { mutableStateOf(model.signInNotice) }
    var isTyping by remember { mutableStateOf(false) }
    val asksForServer = server == null || isEditing

    fun openLoginPage(target: HttpUrl) {
        val attempt = LoginAttempt("$target")
        model.store.attempt = attempt
        try {
            CustomTabsIntent.Builder().build().launchUrl(context, "${attempt.url}".toUri())
            step = Step.IN_BROWSER
        } catch (_: ActivityNotFoundException) {
            problem = "Signing in needs a browser, and this phone has none."
            step = Step.IDLE
        }
    }

    var asking by remember { mutableStateOf<HttpUrl?>(null) }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { isGranted ->
        val target = asking
        if (isGranted && target != null) {
            openLoginPage(target)
        } else {
            problem = "This server is in your local network, which Tinkeeper may not use yet. " +
                "Allow “Nearby devices” for Tinkeeper in the settings of your phone."
            step = Step.IDLE
        }
        asking = null
    }

    fun signIn() {
        if (step != Step.IDLE) return
        problem = null
        val target = try {
            if (asksForServer) ServerAddress.parse(address) else server
        } catch (error: ServerAddress.Problem) {
            problem = error.message
            return
        }
        focus.clearFocus()
        step = Step.CHECKING
        scope.launch {
            if (LocalNetwork.hasToAsk(context, target)) {
                asking = target
                permission.launch(LocalNetwork.PERMISSION)
            } else {
                openLoginPage(target)
            }
        }
    }

    // Coming back without an answer means that the user closed the page. The answer is there before this.
    LifecycleResumeEffect(Unit) {
        if (step == Step.IN_BROWSER) step = Step.IDLE
        onPauseOrDispose {}
    }

    LaunchedEffect(model.loginAnswer) {
        val answer = model.loginAnswer ?: return@LaunchedEffect
        val attempt = model.store.attempt
        val exchange = attempt?.exchange(answer)
        if (exchange == null) {
            problem = "Signing in did not work. Please try again."
            model.loginAnswer = null
            return@LaunchedEffect
        }
        step = Step.EXCHANGING
        problem = null
        try {
            val session = ServerApi(attempt.server, token = null).exchange(exchange)
            // A code works only once.
            model.store.attempt = null
            model.signedIn(attempt.server, session)
        } catch (error: ApiException) {
            problem = model.report(error) ?: "Signing in did not work. Please try again."
        }
        step = Step.IDLE
        model.loginAnswer = null
    }

    // White on green, whatever the phone is set to.
    TinkeeperTheme(isDark = false) {
        BoxWithConstraints(
            Modifier.fillMaxSize().background(Theme.brand).windowInsetsPadding(WindowInsets.safeDrawing),
        ) {
            Column(
                Modifier.fillMaxSize().verticalScroll(rememberScrollState()).heightIn(min = maxHeight),
                verticalArrangement = Arrangement.SpaceBetween,
            ) {
                Column {
                    AnimatedVisibility(!isTyping) { Shelves() }
                    Welcome()
                }
                Column(
                    Modifier.padding(start = 20.dp, end = 20.dp, top = 24.dp, bottom = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(14.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    problem?.let {
                        ProblemLine(
                            it,
                            Modifier
                                .fillMaxWidth()
                                .background(Color.Black.copy(alpha = 0.22f), RoundedCornerShape(14.dp))
                                .padding(12.dp),
                            color = Color.White,
                        )
                    }
                    if (server == null || isEditing) {
                        AddressField(address, isEditing, { address = it }, ::signIn) { isTyping = it }
                    } else {
                        Column(horizontalAlignment = Alignment.CenterHorizontally) {
                            val style = MaterialTheme.typography.bodyMedium
                            Text("Opens the login page of", color = Color(0xFFDCEBE5), style = style)
                            Text(
                                ServerAddress.display(server),
                                color = Color.White,
                                style = style,
                                fontWeight = FontWeight.SemiBold,
                            )
                        }
                    }
                    val isBusy = step != Step.IDLE
                    SignInButton(isBusy, enabled = !isBusy && (!asksForServer || address.isNotBlank()), ::signIn)
                    if (server != null) {
                        TextButton(
                            {
                                isEditing = !isEditing
                                problem = null
                            },
                            enabled = !isBusy,
                            colors = ButtonDefaults.textButtonColors(
                                contentColor = Color.White,
                                disabledContentColor = Color.White.copy(alpha = 0.6f),
                            ),
                        ) { Text(if (isEditing) "Cancel" else "Use a different server") }
                    }
                }
            }
        }
    }
}

@Composable
private fun Welcome() {
    Column(
        Modifier.padding(start = 24.dp, end = 24.dp, top = 28.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        AppMark(Modifier.size(60.dp))
        Text("Tinkeeper", Modifier.semantics { heading() }, color = Color.White, style = Theme.wide(34.sp))
        Text(
            "Know what food you have at home.",
            color = Color.White,
            style = MaterialTheme.typography.titleLarge,
        )
    }
}

@Composable
private fun ColumnScope.AddressField(
    address: String,
    takesFocus: Boolean,
    onChange: (String) -> Unit,
    onDone: () -> Unit,
    onFocus: (Boolean) -> Unit,
) {
    val requester = remember { FocusRequester() }
    LaunchedEffect(Unit) { if (takesFocus) requester.requestFocus() }
    val label = "Address of your server"
    Text(
        label,
        Modifier.align(Alignment.Start).clearAndSetSemantics {},
        color = Color.White,
        style = MaterialTheme.typography.bodyMedium,
        fontWeight = FontWeight.SemiBold,
    )
    TextField(
        address,
        onChange,
        Modifier
            .fillMaxWidth()
            .focusRequester(requester)
            .onFocusChanged { onFocus(it.isFocused) }
            .semantics { contentDescription = label },
        placeholder = { Text("tinkeeper.example.org") },
        keyboardOptions = KeyboardOptions(
            capitalization = KeyboardCapitalization.None,
            autoCorrectEnabled = false,
            keyboardType = KeyboardType.Uri,
            imeAction = ImeAction.Go,
        ),
        keyboardActions = KeyboardActions { onDone() },
        singleLine = true,
        shape = CircleShape,
        colors = TextFieldDefaults.colors(
            focusedContainerColor = Color.White,
            unfocusedContainerColor = Color.White,
            focusedIndicatorColor = Color.Transparent,
            unfocusedIndicatorColor = Color.Transparent,
        ),
    )
}

@Composable
private fun SignInButton(isBusy: Boolean, enabled: Boolean, onClick: () -> Unit) {
    Button(
        onClick,
        Modifier.fillMaxWidth().height(56.dp),
        enabled = enabled,
        colors = ButtonDefaults.buttonColors(
            containerColor = Color.White,
            contentColor = Theme.brand,
            disabledContainerColor = Color.White.copy(alpha = 0.6f),
            disabledContentColor = Theme.brand,
        ),
    ) {
        if (isBusy) {
            CircularProgressIndicator(Modifier.size(24.dp), color = Theme.brand)
        } else {
            Text("Sign in", style = MaterialTheme.typography.titleMedium)
        }
    }
}

class SignInShelf(val start: Int, val items: List<PackageArt>)

/** The full shelves of the mockup. */
val signInShelves = listOf(
    SignInShelf(
        start = 26,
        listOf(
            PackageArt("tall-box", "pasta"),
            PackageArt("tall-box", "pasta"),
            PackageArt("tin", "tomato"),
            PackageArt("tin", "tomato"),
            PackageArt("tin", "basil"),
            PackageArt("jar", "apricot"),
            PackageArt("jar", "honey"),
            PackageArt("carton", "apple"),
        ),
    ),
    SignInShelf(
        start = 0,
        listOf(
            PackageArt("carton", "milk"),
            PackageArt("carton", "milk"),
            PackageArt("tray", "eggs"),
            PackageArt("bottle", "bottle-green"),
            PackageArt("tin", "teal"),
            PackageArt("tin", "teal"),
            PackageArt("bag", "wrap"),
        ),
    ),
    SignInShelf(
        start = 22,
        listOf(
            PackageArt("jar", "honey"),
            PackageArt("flat-box", "ice"),
            PackageArt("tin", "amber"),
            PackageArt("tin", "amber"),
            PackageArt("tin", "amber"),
            PackageArt("carton", "apple"),
            PackageArt("carton", "apple"),
            PackageArt("bottle", "bottle-green"),
        ),
    ),
)

@Composable
private fun Shelves() {
    Column(Modifier.fillMaxWidth().padding(top = 8.dp).clipToBounds().clearAndSetSemantics {}) {
        for (shelf in signInShelves) {
            Box(Modifier.height(104.dp), contentAlignment = Alignment.BottomStart) {
                Row(
                    // Longer than the screen is wide.
                    Modifier.wrapContentWidth(Alignment.Start, unbounded = true).padding(start = shelf.start.dp),
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    verticalAlignment = Alignment.Bottom,
                ) {
                    for (art in shelf.items) PackageDrawing(art, scale = 2f)
                }
            }
            ShelfBoard(color = Theme.brandShelf)
        }
    }
}

/** The smiling tin. */
@Composable
fun AppMark(modifier: Modifier = Modifier) {
    Image(painterResource(R.drawable.mark), null, modifier)
}
