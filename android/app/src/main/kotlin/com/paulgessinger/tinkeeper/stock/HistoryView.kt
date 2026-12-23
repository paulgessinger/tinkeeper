package com.paulgessinger.tinkeeper.stock

import android.text.format.DateFormat
import androidx.annotation.DrawableRes
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp
import com.paulgessinger.tinkeeper.R
import com.paulgessinger.tinkeeper.api.StockEvent
import com.paulgessinger.tinkeeper.design.IconAction
import com.paulgessinger.tinkeeper.design.LoadingFailed
import com.paulgessinger.tinkeeper.design.PageState
import com.paulgessinger.tinkeeper.design.PageTitle
import com.paulgessinger.tinkeeper.design.Placeholder
import com.paulgessinger.tinkeeper.design.RefreshProblem
import com.paulgessinger.tinkeeper.design.Refreshable
import com.paulgessinger.tinkeeper.design.Skeleton
import com.paulgessinger.tinkeeper.design.SkeletonBlock
import com.paulgessinger.tinkeeper.design.SkeletonFade
import com.paulgessinger.tinkeeper.design.Theme
import com.paulgessinger.tinkeeper.design.plainTopBarColors
import com.paulgessinger.tinkeeper.design.time
import java.util.UUID
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun HistoryView(
    history: HistoryPages,
    changes: StockChanges,
    stockRevision: Int,
    onOpen: (UUID, String) -> Unit,
    modifier: Modifier = Modifier,
) {
    LaunchedEffect(stockRevision) { history.reload() }
    Column(modifier.fillMaxSize().background(Theme.colors.background)) {
        TopAppBar({ PageTitle("History") }, colors = plainTopBarColors())
        Refreshable(history::reload, Modifier.weight(1f)) {
            val state = when {
                history.events.isNotEmpty() -> PageState.READY
                history.problem != null -> PageState.FAILED
                history.isLoaded -> PageState.READY
                else -> PageState.LOADING
            }
            SkeletonFade(state) { shown ->
                when (shown) {
                    PageState.LOADING -> Skeleton { EventShapes(count = 8, hasDay = true) }
                    PageState.FAILED -> LoadingFailed(history.problem.orEmpty(), retry = history::reload)
                    PageState.READY -> if (history.events.isNotEmpty()) {
                        Events(history, changes, onOpen)
                    } else {
                        Placeholder(
                            R.drawable.ic_history,
                            "No changes yet",
                            "Everything that is put in or taken out is listed here.",
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun Events(history: HistoryPages, changes: StockChanges, onOpen: (UUID, String) -> Unit) {
    val days = remember(history.events) { HistoryDay.of(history.events) }
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 24.dp)) {
        history.problem?.let { problem ->
            item("problem") { RefreshProblem(problem, retry = history::reload) }
        }
        for (day in days) {
            stickyHeader("${day.day}") {
                Text(
                    day.title(),
                    Modifier
                        .fillMaxWidth()
                        .background(Theme.colors.background)
                        .padding(start = 20.dp, end = 20.dp, top = 12.dp, bottom = 4.dp)
                        .semantics { heading() },
                    color = Theme.colors.secondary,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.SemiBold,
                )
            }
            items(day.events, key = { "${it.id}" }) { event ->
                EventRow(event, changes, { onOpen(event.parent.id, event.parent.name) }, Modifier.animateItem())
            }
        }
        if (history.next != null) item("more") { More(history) }
    }
}

@Composable
private fun EventRow(event: StockEvent, changes: StockChanges, onOpen: () -> Unit, modifier: Modifier = Modifier) {
    val isFaded = event.isUndone || event.type == StockEvent.Type.UNDO
    val is24Hour = DateFormat.is24HourFormat(LocalContext.current)
    Column(modifier.clickable(onClick = onOpen).padding(start = 20.dp, end = 8.dp)) {
        Row(
            Modifier.heightIn(min = 56.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(
                painterResource(event.type.icon),
                null,
                Modifier.size(22.dp),
                tint = if (isFaded) Theme.colors.secondary else Theme.colors.tint,
            )
            Column(
                Modifier.weight(1f).padding(vertical = 8.dp).semantics(mergeDescendants = true) {},
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                Text(
                    StockText.sentence(event),
                    color = if (isFaded) Theme.colors.secondary else Theme.colors.ink,
                    style = MaterialTheme.typography.bodyLarge,
                    textDecoration = if (event.isUndone) TextDecoration.LineThrough else null,
                )
                Text(
                    buildAnnotatedString {
                        append("Part of ")
                        withStyle(SpanStyle(color = Theme.colors.tint, fontWeight = FontWeight.SemiBold)) {
                            append(event.parent.name)
                        }
                    },
                    color = Theme.colors.secondary,
                    style = MaterialTheme.typography.bodyMedium,
                )
                Text(
                    "${event.userName}, ${event.createdAt.time(is24Hour)}" + if (event.isUndone) ", undone" else "",
                    color = Theme.colors.secondary,
                    style = MaterialTheme.typography.bodyMedium,
                )
            }
            if (event.canBeUndone) UndoMenu(event, changes)
        }
        HorizontalDivider(Modifier.padding(end = 12.dp))
    }
}

/** Behind a menu, because an undo cannot itself be undone. */
@Composable
private fun UndoMenu(event: StockEvent, changes: StockChanges) {
    var isOpen by remember { mutableStateOf(false) }
    Box {
        IconAction(R.drawable.ic_more_vert, "More", { isOpen = true })
        DropdownMenu(isOpen, { isOpen = false }) {
            DropdownMenuItem(
                { Text("Undo") },
                {
                    isOpen = false
                    changes.undo(event.id)
                },
                leadingIcon = { Icon(painterResource(R.drawable.ic_undo), null) },
                enabled = !changes.isSending,
            )
        }
    }
}

@Composable
private fun More(history: HistoryPages) {
    val scope = rememberCoroutineScope()
    if (history.moreProblem != null) {
        Box(Modifier.fillMaxWidth().heightIn(min = 56.dp), contentAlignment = Alignment.Center) {
            TextButton({ scope.launch { history.loadMore() } }) {
                Text("Older changes could not be loaded. Try again")
            }
        }
    } else {
        Skeleton { EventShapes(count = 2, hasDay = false) }
        LaunchedEffect(history.next) { history.loadMore() }
    }
}

/** Grey shapes in the places of the changes. */
@Composable
private fun EventShapes(count: Int, hasDay: Boolean) {
    Column(Modifier.fillMaxWidth().padding(start = 20.dp)) {
        if (hasDay) SkeletonBlock(70, 14, Modifier.padding(top = 15.dp, bottom = 7.dp))
        repeat(count) { index ->
            Row(
                Modifier.heightIn(min = 56.dp),
                horizontalArrangement = Arrangement.spacedBy(12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                SkeletonBlock(22, 22)
                Column(Modifier.padding(vertical = 12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    SkeletonBlock(listOf(210, 160, 240, 180)[index % 4], 16)
                    SkeletonBlock(120, 14)
                    SkeletonBlock(90, 14)
                }
            }
            HorizontalDivider(Modifier.padding(end = 20.dp))
        }
    }
}

@get:DrawableRes
private val StockEvent.Type.icon: Int
    get() = when (this) {
        StockEvent.Type.ADD -> R.drawable.ic_add
        StockEvent.Type.USE -> R.drawable.ic_remove
        StockEvent.Type.DISCARD -> R.drawable.ic_delete
        StockEvent.Type.MOVE -> R.drawable.ic_arrow_forward
        StockEvent.Type.SET_EXPIRY -> R.drawable.ic_calendar_month
        StockEvent.Type.CORRECT -> R.drawable.ic_tag
        StockEvent.Type.UNDO -> R.drawable.ic_undo
    }
