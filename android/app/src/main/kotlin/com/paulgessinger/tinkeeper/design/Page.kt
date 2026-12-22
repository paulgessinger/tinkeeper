package com.paulgessinger.tinkeeper.design

import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.paulgessinger.tinkeeper.R
import kotlinx.coroutines.launch

/** Text is so large that things have to go below each other. */
val isTextLarge: Boolean
    @Composable get() = LocalDensity.current.fontScale >= 1.6f

/** The title of a tab in the wide face. */
@Composable
fun PageTitle(text: String) {
    // In line with the page below, which has a margin of 20 dp and not 16.
    Text(text, Modifier.padding(start = 4.dp).semantics { heading() }, style = Theme.wide(28.sp), maxLines = 1)
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun plainTopBarColors() = TopAppBarDefaults.topAppBarColors(
    containerColor = Theme.colors.background,
    scrolledContainerColor = Theme.colors.background,
)

@Composable
fun IconAction(@DrawableRes icon: Int, label: String, onClick: () -> Unit, enabled: Boolean = true) {
    IconButton(onClick, enabled = enabled) { Icon(painterResource(icon), label) }
}

/** Pull down to load again. The indicator stays until [refresh] has finished. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun Refreshable(refresh: suspend () -> Unit, modifier: Modifier = Modifier, content: @Composable BoxScope.() -> Unit) {
    val scope = rememberCoroutineScope()
    var isRefreshing by remember { mutableStateOf(false) }
    PullToRefreshBox(
        isRefreshing,
        onRefresh = {
            scope.launch {
                isRefreshing = true
                try {
                    refresh()
                } finally {
                    isRefreshing = false
                }
            }
        },
        modifier,
        content = content,
    )
}

/** The page still shows what was loaded before. */
@Composable
fun RefreshProblem(message: String, modifier: Modifier = Modifier, retry: suspend () -> Unit) {
    val scope = rememberCoroutineScope()
    Row(
        modifier
            .fillMaxWidth()
            .padding(horizontal = 20.dp, vertical = 8.dp)
            .background(Theme.colors.fill, RoundedCornerShape(16.dp))
            .padding(start = 16.dp, end = 4.dp, top = 4.dp, bottom = 4.dp)
            .semantics { liveRegion = LiveRegionMode.Polite },
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(painterResource(R.drawable.ic_warning), null, Modifier.size(20.dp), tint = Theme.colors.attention)
        Text(
            "This may be out of date. $message",
            Modifier.weight(1f),
            style = MaterialTheme.typography.bodySmall,
        )
        TextButton({ scope.launch { retry() } }) { Text("Retry") }
    }
}

/** Instead of a page that has nothing to show. Scrolls, so that pulling down works here too. */
@Composable
fun Placeholder(
    @DrawableRes icon: Int,
    title: String,
    message: String?,
    modifier: Modifier = Modifier,
    action: (@Composable () -> Unit)? = null,
) {
    Column(
        modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(32.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Icon(painterResource(icon), null, Modifier.size(48.dp), tint = Theme.colors.secondary)
        Text(
            title,
            Modifier.semantics { heading() },
            style = MaterialTheme.typography.titleLarge,
            fontWeight = FontWeight.SemiBold,
            textAlign = TextAlign.Center,
        )
        if (message != null) Text(message, color = Theme.colors.secondary, textAlign = TextAlign.Center)
        if (action != null) Box(Modifier.padding(top = 12.dp)) { action() }
    }
}

@Composable
fun LoadingFailed(message: String, modifier: Modifier = Modifier, retry: suspend () -> Unit) {
    val scope = rememberCoroutineScope()
    Placeholder(R.drawable.ic_cloud_off, "Could not load", message, modifier) {
        Button({ scope.launch { retry() } }) { Text("Try again") }
    }
}

@Composable
fun Loading(modifier: Modifier = Modifier) {
    Box(modifier.fillMaxSize(), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
}

@Composable
fun NothingFound(query: String, modifier: Modifier = Modifier) =
    Placeholder(R.drawable.ic_search, "No results for “$query”", "Check the spelling or try something else.", modifier)

/** Says that something did not work, in a form or on the sign-in page. */
@Composable
fun ProblemLine(message: String, modifier: Modifier = Modifier, color: Color = Theme.colors.attention) {
    Row(
        modifier.semantics(mergeDescendants = true) { liveRegion = LiveRegionMode.Assertive },
        horizontalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        Icon(painterResource(R.drawable.ic_warning), null, Modifier.size(20.dp), tint = color)
        Text(message, color = color, style = MaterialTheme.typography.bodyMedium)
    }
}
