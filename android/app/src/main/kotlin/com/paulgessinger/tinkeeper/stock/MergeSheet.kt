package com.paulgessinger.tinkeeper.stock

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.paulgessinger.tinkeeper.R
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.ParentMerge
import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.design.NothingFound
import com.paulgessinger.tinkeeper.design.Placeholder
import com.paulgessinger.tinkeeper.design.ProblemLine
import com.paulgessinger.tinkeeper.design.Sheet
import com.paulgessinger.tinkeeper.design.SkeletonRows
import com.paulgessinger.tinkeeper.design.Theme
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** Finds the parent product that takes over the products of this one. */
@Composable
fun MergeSheet(
    api: TinkeeperApi,
    model: AppModel,
    parent: ParentSummary,
    onClose: () -> Unit,
    onMerged: (ParentSummary) -> Unit,
) {
    val scope = rememberCoroutineScope()
    var query by remember { mutableStateOf("") }
    var results by remember { mutableStateOf<List<ParentSummary>?>(null) }
    var chosen by remember { mutableStateOf<ParentSummary?>(null) }
    var isMerging by remember { mutableStateOf(false) }
    var problem by remember { mutableStateOf<String?>(null) }
    var attempt by remember { mutableIntStateOf(0) }

    LaunchedEffect(query.trim(), attempt) {
        if (results != null) delay(200)
        try {
            results = api.parents(query.trim()).filter { it.id != parent.id }
            problem = null
        } catch (error: ApiException) {
            problem = model.report(error)
        }
    }

    Sheet("Merge parent product", onClose, canCancel = !isMerging) {
        Column(
            Modifier.fillMaxHeight().padding(horizontal = 20.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text("Choose what “${parent.name}” becomes part of", color = Theme.colors.secondary)
            OutlinedTextField(
                query,
                { query = it },
                Modifier.fillMaxWidth(),
                enabled = !isMerging,
                placeholder = { Text("Parent product") },
                leadingIcon = { Icon(painterResource(R.drawable.ic_search), null) },
                singleLine = true,
            )
            problem?.let { message ->
                ProblemLine(message)
                if (results == null) TextButton({ attempt += 1 }) { Text("Try again") }
            }
            val found = results
            Box(Modifier.weight(1f)) {
                if (isMerging) {
                    CircularProgressIndicator(Modifier.align(Alignment.Center))
                } else if (found == null && problem == null) {
                    SkeletonRows()
                } else if (found != null && found.isEmpty()) {
                    if (query.isBlank()) {
                        Placeholder(R.drawable.ic_shelves, "There is no other parent product", message = null)
                    } else {
                        NothingFound(query.trim())
                    }
                } else if (found != null) {
                    LazyColumn { items(found, key = { "${it.id}" }) { TargetRow(it) { chosen = it } } }
                }
            }
        }
    }

    chosen?.let { target ->
        AlertDialog(
            onDismissRequest = { chosen = null },
            title = { Text("Merge into “${target.name}”?") },
            text = { Text(explanation(parent, target)) },
            confirmButton = {
                TextButton({
                    chosen = null
                    isMerging = true
                    scope.launch {
                        try {
                            // Sending it again does no harm, so an answer that got lost needs no special care.
                            onMerged(api.mergeParent(parent.id, ParentMerge(target.id)))
                        } catch (error: ApiException) {
                            problem = model.report(error)
                        } finally {
                            isMerging = false
                        }
                    }
                }) { Text("Merge", color = Theme.colors.danger) }
            },
            dismissButton = { TextButton({ chosen = null }) { Text("Cancel") } },
        )
    }
}

@Composable
private fun TargetRow(target: ParentSummary, onChoose: () -> Unit) {
    Column(
        Modifier.fillMaxWidth().clickable(onClick = onChoose).heightIn(min = 56.dp).padding(top = 8.dp),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Text(target.name, style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.SemiBold)
        Text(
            StockText.atHome(target),
            Modifier.padding(bottom = 6.dp),
            color = Theme.colors.secondary,
            style = MaterialTheme.typography.bodyMedium,
        )
        HorizontalDivider()
    }
}

private fun explanation(parent: ParentSummary, target: ParentSummary): String {
    val minimum = parent.minimum.takeIf { target.minimum == null }
    val takesOver = if (minimum == null) "" else " and takes over the minimum of ${StockText.minimum(minimum)}"
    return "All products of “${parent.name}” move to “${target.name}”, with their stock and history. " +
        "“${target.name}” keeps its settings$takesOver. This cannot be undone."
}
