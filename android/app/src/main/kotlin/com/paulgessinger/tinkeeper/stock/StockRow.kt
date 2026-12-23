package com.paulgessinger.tinkeeper.stock

import androidx.annotation.DrawableRes
import androidx.compose.animation.core.Animatable
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.draggable
import androidx.compose.foundation.gestures.rememberDraggableState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.paulgessinger.tinkeeper.R
import com.paulgessinger.tinkeeper.api.Location
import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.design.RollingCount
import com.paulgessinger.tinkeeper.design.ShelfBoard
import com.paulgessinger.tinkeeper.design.ShelfLine
import com.paulgessinger.tinkeeper.design.ShelfLineView
import com.paulgessinger.tinkeeper.design.Theme
import com.paulgessinger.tinkeeper.design.isTextLarge
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlinx.coroutines.launch

/**
 * One parent product on its own shelf. Swiping it to the left takes one out, to the right puts something in.
 *
 * @param width Of the whole list, in dp.
 */
@Composable
fun StockRow(
    parent: ParentSummary,
    locations: List<Location>,
    width: Float,
    onOpen: () -> Unit,
    onPutIn: () -> Unit,
    onTakeOut: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val putIn = SwipeAction("Put in", R.drawable.ic_add, onPutIn)
    val takeOut = SwipeAction("Take out", R.drawable.ic_remove, onTakeOut).takeIf { parent.count > 0 }
    val label = StockText.label(parent, locations)
    SwipeRow(toRight = putIn, toLeft = takeOut, modifier) {
        Box(
            Modifier
                .background(Theme.colors.background)
                .clickable(onClick = onOpen)
                .semantics {
                    contentDescription = label
                    customActions = listOfNotNull(takeOut, putIn).map { action ->
                        CustomAccessibilityAction(action.title) {
                            action.perform()
                            true
                        }
                    }
                },
        ) {
            RowContent(parent, locations, width, Modifier.clearAndSetSemantics {})
        }
    }
}

@Composable
private fun RowContent(parent: ParentSummary, locations: List<Location>, width: Float, modifier: Modifier) {
    val isStacked = isTextLarge
    // With room between the packages and the number.
    val countWidth = max(46f, 21 * LocalDensity.current.fontScale * "${parent.count}".length + 14)
    // Names keep about half of the row, whatever is in stock.
    val room = max(0f, width - 40 - countWidth)
    val packagesWidth = if (isStacked) room else min(room * 0.52f, 220f)
    val line = remember(parent, packagesWidth) { ShelfLine(parent, packagesWidth) }

    val names = @Composable { nameModifier: Modifier ->
        Column(nameModifier.padding(vertical = 9.dp), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            val lines = if (isStacked) 4 else 2
            Text(
                parent.name,
                style = MaterialTheme.typography.bodyLarge,
                fontWeight = FontWeight.SemiBold,
                maxLines = lines,
                overflow = TextOverflow.Ellipsis,
            )
            Subtitle(parent, locations, lines)
        }
    }
    val shelf = @Composable { shelfModifier: Modifier ->
        Row(shelfModifier, horizontalArrangement = Arrangement.End, verticalAlignment = Alignment.Bottom) {
            ShelfLineView(line)
            Box(Modifier.width(countWidth.dp).padding(bottom = 2.dp), contentAlignment = Alignment.BottomEnd) {
                RollingCount(parent.count, Theme.wide(27.sp))
            }
        }
    }
    Column(modifier.padding(start = 20.dp)) {
        if (isStacked) {
            names(Modifier)
            shelf(Modifier.fillMaxWidth().padding(end = 20.dp))
        } else {
            Row(
                Modifier.heightIn(min = 63.dp).padding(end = 20.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.Bottom,
            ) {
                names(Modifier.weight(1f))
                shelf(Modifier)
            }
        }
        ShelfBoard()
    }
}

@Composable
private fun Subtitle(parent: ParentSummary, locations: List<Location>, maxLines: Int) {
    val places = StockText.names(StockList.locationIds(parent), locations)
    val known = (places + listOfNotNull(StockText.productCount(parent))).joinToString()
    val keep = parent.minimum?.takeIf { parent.isLow }?.let { "keep ${StockText.minimum(it)}" }
    val attention = SpanStyle(color = Theme.colors.attention, fontWeight = FontWeight.SemiBold)
    Text(
        buildAnnotatedString {
            append(known)
            if (keep != null) {
                if (known.isNotEmpty()) append(", ")
                withStyle(attention) { append(keep) }
            }
        },
        color = Theme.colors.secondary,
        style = MaterialTheme.typography.bodyMedium,
        maxLines = maxLines,
        overflow = TextOverflow.Ellipsis,
    )
}

private class SwipeAction(val title: String, @DrawableRes val icon: Int, val perform: () -> Unit)

/** Goes back to its place when let go. The action happens if it was pulled far enough. */
@Composable
private fun SwipeRow(
    toRight: SwipeAction?,
    toLeft: SwipeAction?,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val haptics = LocalHapticFeedback.current
    val offset = remember { Animatable(0f) }
    val threshold = with(LocalDensity.current) { 96.dp.toPx() }
    val isFarEnough by remember(threshold) { derivedStateOf { abs(offset.value) >= threshold } }
    LaunchedEffect(isFarEnough) {
        if (isFarEnough) haptics.performHapticFeedback(HapticFeedbackType.GestureThresholdActivate)
    }
    val drag = rememberDraggableState { delta ->
        // Hard to pull further than needed.
        val step = if (abs(offset.value) > threshold) delta / 4 else delta
        val min = if (toLeft == null) 0f else -2 * threshold
        val max = if (toRight == null) 0f else 2 * threshold
        scope.launch { offset.snapTo((offset.value + step).coerceIn(min, max)) }
    }
    Box(
        modifier.draggable(
            drag,
            Orientation.Horizontal,
            onDragStopped = {
                if (isFarEnough) (if (offset.value > 0) toRight else toLeft)?.perform?.invoke()
                offset.animateTo(0f)
            },
        ),
    ) {
        val side by remember { derivedStateOf { offset.value.compareTo(0f) } }
        val action = if (side > 0) toRight else toLeft
        if (side != 0 && action != null) {
            val color = if (isFarEnough) Theme.colors.onTint else Theme.colors.tint
            Row(
                Modifier
                    .matchParentSize()
                    .background(if (isFarEnough) Theme.colors.tint else Theme.colors.selection)
                    .padding(horizontal = 20.dp)
                    .clearAndSetSemantics {},
                horizontalArrangement =
                    Arrangement.spacedBy(6.dp, if (side > 0) Alignment.Start else Alignment.End),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(painterResource(action.icon), null, tint = color)
                Text(action.title, color = color, style = MaterialTheme.typography.labelLarge)
            }
        }
        Box(Modifier.offset { IntOffset(offset.value.roundToInt(), 0) }) { content() }
    }
}
