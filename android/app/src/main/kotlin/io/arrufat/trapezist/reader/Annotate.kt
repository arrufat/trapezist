package io.arrufat.trapezist.reader

import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.FloatingToolbarDefaults.VibrantFloatingActionButton
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.Selection

/** What a finger does on the pages while annotating */
enum class Tool {
    /** Scrolls, as when reading */
    Hand,

    /** Marks the text it's drawn over */
    Marker,
}

/**
 * While annotating, the reader's toolbar: the tools, the marker's kind and color, undo and
 * redo; its button ends annotating
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotateToolbar(
    tool: Tool,
    onTool: (Tool) -> Unit,
    kind: Markup,
    color: Int,
    onKind: (Markup) -> Unit,
    onColor: (Int) -> Unit,
    edits: Edits,
    onUndo: () -> Unit,
    onRedo: () -> Unit,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
) {
    var choosing by remember { mutableStateOf(false) }
    val toggleColors = IconButtonDefaults.iconToggleButtonVibrantColors(
        checkedContainerColor = MaterialTheme.colorScheme.onPrimaryContainer,
        checkedContentColor = MaterialTheme.colorScheme.primaryContainer,
    )
    HorizontalFloatingToolbar(
        expanded = true,
        modifier = modifier,
        colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors(),
        floatingActionButton = {
            VibrantFloatingActionButton(onClick = onDone) {
                Icon(painterResource(R.drawable.ic_check), contentDescription = stringResource(R.string.done))
            }
        },
    ) {
        IconToggleButton(
            checked = tool == Tool.Hand,
            onCheckedChange = { onTool(Tool.Hand) },
            shapes = IconButtonDefaults.toggleableShapes(),
            colors = toggleColors,
        ) {
            Icon(painterResource(R.drawable.ic_pan_tool), contentDescription = stringResource(R.string.hand))
        }
        IconToggleButton(
            checked = tool == Tool.Marker,
            onCheckedChange = { onTool(Tool.Marker) },
            shapes = IconButtonDefaults.toggleableShapes(),
            colors = toggleColors,
        ) {
            Icon(painterResource(kind.icon), contentDescription = stringResource(kind.label))
        }
        // The marker's color, and a menu of colors and kinds
        Box {
            IconButton(onClick = { choosing = true }) {
                Box(
                    Modifier
                        .size(24.dp)
                        .clip(CircleShape)
                        .background(MaterialTheme.colorScheme.onPrimaryContainer)
                        .padding(2.dp)
                        .clip(CircleShape)
                        .background(Color(color)),
                )
            }
            DropdownMenu(expanded = choosing, onDismissRequest = { choosing = false }) {
                MarkupChoices(
                    kind,
                    color,
                    onKind = {
                        onKind(it)
                        onTool(Tool.Marker)
                    },
                    onColor = {
                        onColor(it)
                        onTool(Tool.Marker)
                        choosing = false
                    },
                    modifier = Modifier.padding(horizontal = 4.dp),
                )
            }
        }
        IconButton(onClick = onUndo, enabled = edits.canUndo) {
            Icon(painterResource(R.drawable.ic_undo), contentDescription = stringResource(R.string.undo))
        }
        IconButton(onClick = onRedo, enabled = edits.canRedo) {
            Icon(painterResource(R.drawable.ic_redo), contentDescription = stringResource(R.string.redo))
        }
    }
}

/**
 * One finger drawn across the pages, from where it touched to where it is, as [onDrag]
 * hears it, then [onEnd] when it lifts; [onCancel] if a second finger comes to pinch or
 * scroll, which this leaves to the gestures before it. Restarts when [key] changes, as the
 * callbacks may then.
 */
internal fun Modifier.drawing(key: Any?, enabled: Boolean, onDrag: (from: Offset, to: Offset) -> Unit, onEnd: () -> Unit, onCancel: () -> Unit): Modifier =
    if (!enabled) {
        this
    } else {
        pointerInput(key) {
            awaitEachGesture {
                val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                val from = down.position
                var moved = false
                while (true) {
                    val event = awaitPointerEvent(PointerEventPass.Initial)
                    if (event.changes.count { it.pressed } >= 2) {
                        if (moved) onCancel()
                        return@awaitEachGesture
                    }
                    val change = event.changes.firstOrNull { it.id == down.id } ?: break
                    if (!change.pressed) break
                    if (change.position != change.previousPosition) {
                        // Taken before the list scrolls with it
                        change.consume()
                        moved = true
                        onDrag(from, change.position)
                    }
                }
                if (moved) onEnd()
            }
        }
    }

/** The text a marker drawn [from] a point [to] another, in the pages' box, goes over: on the page it began on */
internal suspend fun markedText(document: Document, rows: Rows, list: LazyListState, zoom: ZoomState, from: Offset, to: Offset): Selection? {
    val start = pagePointAt(rows, list, zoom, from) ?: return null
    val placement = placementOf(rows, list, zoom, start.page) ?: return null
    val end = placement.toPoints(to)
    return document.select(start.page, start.x, start.y, end.x, end.y).takeUnless { it.isEmpty }
}
