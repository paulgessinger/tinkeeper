package com.paulgessinger.tinkeeper.design

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.SizeTransform
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp

/** @param labelLeads Whether the number of items left out comes before the packages or after them. */
@Composable
fun ShelfLineView(line: ShelfLine, modifier: Modifier = Modifier, labelLeads: Boolean = true) {
    Row(
        modifier.clearAndSetSemantics {},
        horizontalArrangement = Arrangement.spacedBy((ShelfLine.GAP * line.scale).dp),
        verticalAlignment = Alignment.Bottom,
    ) {
        if (line.hidden == 0) {
            PackageRow(line.items, line.scale)
        } else if (labelLeads) {
            HiddenLabel(line, TextAlign.End)
            PackageRow(line.items, line.scale)
        } else {
            val (missing, stock) = line.items.partition { it.isMissing }
            PackageRow(stock, line.scale)
            HiddenLabel(line, TextAlign.Start)
            PackageRow(missing, line.scale)
        }
    }
}

/** Drawn as one, because a list can show hundreds of packages. */
@Composable
private fun PackageRow(items: List<ShelfLine.Item>, scale: Float) {
    if (items.isEmpty()) return
    val colors = Theme.colors
    val width = items.sumOf { (it.art.width + ShelfLine.GAP).toDouble() } - ShelfLine.GAP
    Spacer(
        Modifier
            .size((width * scale).dp, (items.maxOf { it.art.height } * scale).dp)
            .drawBehind {
                var x = 0f
                for (item in items) {
                    drawPackage(item.art, scale, item.isMissing, colors, x)
                    x += (item.art.width + ShelfLine.GAP) * scale
                }
            },
    )
}

@Composable
private fun HiddenLabel(line: ShelfLine, align: TextAlign) {
    Text(
        "+${line.hidden}",
        Modifier.width((ShelfLine.LABEL_WIDTH - ShelfLine.GAP * line.scale).dp).padding(bottom = 1.dp),
        color = Theme.colors.secondary,
        style = MaterialTheme.typography.labelMedium.fixedSize(),
        fontWeight = FontWeight.SemiBold,
        textAlign = align,
        maxLines = 1,
        softWrap = false,
    )
}

/** For text next to drawings, which do not grow with the text size setting either. */
@Composable
fun TextStyle.fixedSize(): TextStyle =
    copy(fontSize = fontSize / LocalDensity.current.fontScale)

/** The board that things stand on. */
@Composable
fun ShelfBoard(modifier: Modifier = Modifier, color: Color = Theme.colors.shelf) {
    Spacer(modifier.fillMaxWidth().height(3.dp).background(color))
}

/** A number that rolls to its next value. */
@Composable
fun RollingCount(count: Int, style: TextStyle, modifier: Modifier = Modifier, color: Color = Theme.colors.ink) {
    AnimatedContent(
        count,
        modifier,
        transitionSpec = {
            val direction = if (targetState > initialState) 1 else -1
            (slideInVertically { direction * it / 2 } + fadeIn())
                .togetherWith(slideOutVertically { -direction * it / 2 } + fadeOut())
                .using(SizeTransform(clip = false))
        },
        contentAlignment = Alignment.BottomEnd,
        label = "count",
    ) {
        Text("$it", color = color, style = style, maxLines = 1, softWrap = false)
    }
}
