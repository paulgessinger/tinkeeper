package com.paulgessinger.tinkeeper.design

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.HorizontalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.delay

/** Fades from the grey shapes to what has loaded. A new value of [state] is another page, not a change within it. */
@Composable
fun <State> SkeletonFade(state: State, modifier: Modifier = Modifier, content: @Composable BoxScope.(State) -> Unit) {
    AnimatedContent(
        state,
        modifier.fillMaxSize(),
        transitionSpec = { fadeIn(tween(350)) togetherWith fadeOut(tween(350)) },
        label = "skeleton",
    ) { shown ->
        Box(Modifier.fillMaxSize()) { content(shown) }
    }
}

/** What a page shows. */
enum class PageState { LOADING, FAILED, READY }

/** Most answers come before that, and nothing should flash. */
@Composable
fun isSkeletonDue(): Boolean {
    var isDue by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        delay(200)
        isDue = true
    }
    return isDue
}

/** Grey shapes where something will be once it has loaded. They appear after a moment, and breathe. */
@Composable
fun Skeleton(modifier: Modifier = Modifier, content: @Composable () -> Unit) {
    val isDue = isSkeletonDue()
    val pulse = rememberInfiniteTransition(label = "skeleton")
    val strength by pulse.animateFloat(
        1f,
        0.55f,
        infiniteRepeatable(tween(800), RepeatMode.Reverse),
        label = "strength",
    )
    Box(
        modifier
            .graphicsLayer { alpha = if (isDue) strength else 0f }
            .clearAndSetSemantics { contentDescription = "Loading" },
    ) { content() }
}

@Composable
fun SkeletonBlock(width: Int, height: Int, modifier: Modifier = Modifier) {
    Box(modifier.size(width.dp, height.dp).background(Theme.colors.fill, RoundedCornerShape(5.dp)))
}

/** Names with a line below them, for lists of which the rest is there already. */
@Composable
fun SkeletonRows(modifier: Modifier = Modifier, count: Int = 6) = Skeleton(modifier.fillMaxWidth()) {
    Column {
        repeat(count) { index ->
            Column(
                Modifier.heightIn(min = 56.dp).padding(top = 8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
                horizontalAlignment = Alignment.Start,
            ) {
                SkeletonBlock(listOf(130, 90, 160, 110)[index % 4], 16)
                SkeletonBlock(80, 14, Modifier.padding(bottom = 6.dp))
                HorizontalDivider()
            }
        }
    }
}
