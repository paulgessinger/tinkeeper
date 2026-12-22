package com.paulgessinger.tinkeeper.stock

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalAccessibilityManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.paulgessinger.tinkeeper.design.Theme
import kotlinx.coroutines.delay

/** Says what was just changed and offers to undo it, for a few seconds. */
@Composable
fun ChangeConfirmation(changes: StockChanges, modifier: Modifier = Modifier) {
    val current = changes.confirmation
    // Still there while it moves out.
    var shown by remember { mutableStateOf(current) }
    if (current != null) shown = current

    val haptics = LocalHapticFeedback.current
    val accessibility = LocalAccessibilityManager.current
    LaunchedEffect(current) {
        if (current == null) return@LaunchedEffect
        haptics.performHapticFeedback(HapticFeedbackType.Confirm)
        delay(
            accessibility?.calculateRecommendedTimeoutMillis(6000, containsText = true, containsControls = true)
                ?: 6000,
        )
        changes.closeConfirmation(current)
    }

    AnimatedVisibility(
        current != null,
        modifier,
        enter = slideInVertically { it } + fadeIn(),
        exit = slideOutVertically { it } + fadeOut(),
    ) {
        shown?.let { Bar(it, changes) }
    }
}

@Composable
private fun Bar(confirmation: StockChanges.Confirmation, changes: StockChanges) {
    val colors = Theme.colors
    Surface(
        Modifier
            .fillMaxWidth()
            .padding(horizontal = 16.dp, vertical = 8.dp)
            .semantics { liveRegion = LiveRegionMode.Polite },
        shape = RoundedCornerShape(16.dp),
        color = colors.ink,
        contentColor = colors.background,
        shadowElevation = 4.dp,
    ) {
        Row(
            Modifier.heightIn(min = 52.dp).padding(start = 20.dp, end = 8.dp, top = 4.dp, bottom = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                confirmation.text,
                Modifier.weight(1f),
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.Medium,
            )
            confirmation.undoes?.let { eventId ->
                TextButton(
                    { changes.undo(eventId) },
                    enabled = !changes.isSending,
                    colors = ButtonDefaults.textButtonColors(
                        contentColor = colors.selection,
                        disabledContentColor = colors.selection,
                    ),
                ) { Text("Undo", fontWeight = FontWeight.SemiBold) }
            }
        }
    }
}

/** Reports what went wrong with changes made by [StockChanges.perform]. */
@Composable
fun ChangeProblem(changes: StockChanges) {
    val problem = changes.problem ?: return
    val request = problem.request
    AlertDialog(
        onDismissRequest = changes::closeProblem,
        title = { Text(if (request == null) "Nothing was changed" else "Not saved yet") },
        text = { Text(problem.message) },
        confirmButton = {
            if (request == null) {
                TextButton(changes::closeProblem) { Text("OK") }
            } else {
                TextButton({ changes.perform(request) }) { Text("Try again") }
            }
        },
        dismissButton = if (request == null) null else ({ TextButton(changes::closeProblem) { Text("Cancel") } }),
    )
}
