package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.foundation.gestures.detectVerticalDragGestures
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.OutlineItem
import kotlin.math.roundToInt
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest

/** The thumb's height, and the width its touch target takes at the edge */
private val ThumbHeight = 56.dp
private val ThumbTarget = 48.dp

/**
 * A thumb on the end edge that shows while scrolling and drags through the whole document, with a
 * bubble from [describe] while dragged
 */
@Composable
internal fun BoxScope.FastScroller(list: LazyListState, map: ScrollMap, top: Dp, bottom: Dp, describe: (Int) -> String) {
    var dragging by remember { mutableStateOf(false) }
    // While dragging, the finger's place rather than the list's, so the thumb doesn't lag
    var dragged by remember { mutableFloatStateOf(0f) }
    var shown by remember { mutableStateOf(false) }
    LaunchedEffect(list) {
        snapshotFlow { list.isScrollInProgress || dragging }.collectLatest { active ->
            if (active) {
                shown = true
            } else {
                delay(1500)
                shown = false
            }
        }
    }
    val currentMap by rememberUpdatedState(map)
    AnimatedVisibility(
        visible = shown,
        modifier = Modifier.matchParentSize().padding(top = top, bottom = bottom),
        enter = fadeIn(MaterialTheme.motionScheme.fastEffectsSpec()) + slideInHorizontally(MaterialTheme.motionScheme.fastSpatialSpec()) { it / 8 },
        exit = fadeOut(MaterialTheme.motionScheme.slowEffectsSpec()) + slideOutHorizontally(MaterialTheme.motionScheme.defaultSpatialSpec()) { it / 8 },
    ) {
        BoxWithConstraints(Modifier.fillMaxSize()) {
            val thumb = with(LocalDensity.current) { ThumbHeight.toPx() }
            val track = (constraints.maxHeight - thumb).coerceAtLeast(1f)
            Row(
                Modifier
                    .align(Alignment.TopEnd)
                    .offset {
                        val fraction = if (dragging) dragged else currentMap.fraction(list)
                        IntOffset(0, (fraction * track).roundToInt())
                    },
                verticalAlignment = Alignment.CenterVertically,
            ) {
                if (dragging) {
                    val bubbleRow by remember(list, map) { derivedStateOf { map.at(list, dragged).first } }
                    Bubble(describe(bubbleRow))
                }
                Box(
                    Modifier
                        .size(ThumbTarget, ThumbHeight)
                        .pointerInput(list) {
                            detectVerticalDragGestures(
                                onDragStart = {
                                    dragged = currentMap.fraction(list)
                                    dragging = true
                                },
                                onDragEnd = { dragging = false },
                                onDragCancel = { dragging = false },
                            ) { change, dy ->
                                change.consume()
                                dragged = (dragged + dy / track).coerceIn(0f, 1f)
                                val (row, offset) = currentMap.at(list, dragged)
                                list.requestScrollToItem(row, offset)
                            }
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    val width by animateDpAsState(if (dragging) 12.dp else 8.dp, MaterialTheme.motionScheme.fastSpatialSpec(), label = "thumb")
                    Surface(
                        shape = CircleShape,
                        color = if (dragging) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.secondary,
                        shadowElevation = 2.dp,
                        modifier = Modifier.width(width).height(ThumbHeight - 8.dp),
                    ) {}
                }
            }
        }
    }
}

@Composable
private fun Bubble(text: String) {
    Surface(
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.primaryContainer,
        shadowElevation = 3.dp,
        modifier = Modifier.padding(end = 4.dp).widthIn(max = 280.dp).animateContentSize(),
    ) {
        Text(
            text,
            style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.onPrimaryContainer,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 10.dp),
        )
    }
}

/** The bubble's text for [page]: its label, and the section it's in */
internal fun describe(page: Int, labels: List<String?>?, outline: List<OutlineItem>?): String {
    val label = labels.pageLabel(page)
    val section = outline?.lastOrNull { it.page in 0..page }?.title
    return if (section != null) "$label · $section" else label
}
