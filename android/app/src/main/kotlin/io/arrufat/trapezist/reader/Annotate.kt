package io.arrufat.trapezist.reader

import android.content.Context
import android.content.SharedPreferences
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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.core.content.edit
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.Selection
import kotlinx.coroutines.flow.drop

/** What a finger does on the pages while annotating */
enum class Tool {
    /** Scrolls, as when reading: no tool chosen */
    Hand,

    /** Marks the text it's drawn over */
    Marker,

    /** Draws */
    Pen,

    /** Puts a note where it taps */
    Note,
}

/** What the marker makes and how the pen draws, as last chosen */
@Stable
internal class Styles {
    var markKind by mutableStateOf(Markup.Highlight)
    var markColor by mutableIntStateOf(MarkupColors[0])
    var penWidth by mutableFloatStateOf(PenWidths[1])
    var penColor by mutableIntStateOf(PenColors[0])

    /** As [prefs] keep them, from the last document annotated */
    fun load(prefs: SharedPreferences) = apply {
        markKind = Markup.entries.firstOrNull { it.name == prefs.getString(MARK_KIND, null) } ?: markKind
        markColor = prefs.getInt(MARK_COLOR, markColor)
        penWidth = prefs.getFloat(PEN_WIDTH, penWidth)
        penColor = prefs.getInt(PEN_COLOR, penColor)
    }

    fun store(prefs: SharedPreferences) = prefs.edit {
        putString(MARK_KIND, markKind.name)
        putInt(MARK_COLOR, markColor)
        putFloat(PEN_WIDTH, penWidth)
        putInt(PEN_COLOR, penColor)
    }

    companion object {
        private const val MARK_KIND = "mark_kind"
        private const val MARK_COLOR = "mark_color"
        private const val PEN_WIDTH = "pen_width"
        private const val PEN_COLOR = "pen_color"

        val Saver = listSaver<Styles, Any>(
            save = { listOf(it.markKind.ordinal, it.markColor, it.penWidth, it.penColor) },
            restore = {
                Styles().apply {
                    markKind = Markup.entries[it[0] as Int]
                    markColor = it[1] as Int
                    penWidth = it[2] as Float
                    penColor = it[3] as Int
                }
            },
        )
    }
}

/** The styles last chosen, in any document, kept as they change */
@Composable
internal fun rememberStyles(): Styles {
    val context = LocalContext.current
    val prefs = remember { context.getSharedPreferences("settings", Context.MODE_PRIVATE) }
    val styles = rememberSaveable(saver = Styles.Saver) { Styles().load(prefs) }
    LaunchedEffect(styles) {
        snapshotFlow { listOf(styles.markKind, styles.markColor, styles.penWidth, styles.penColor) }.drop(1).collect { styles.store(prefs) }
    }
    return styles
}

/**
 * While annotating, the reader's toolbar: the tools, the chosen one tapped again to scroll,
 * signatures, the marker's or the pen's style, undo and redo; its button ends annotating
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotateToolbar(
    tool: Tool,
    onTool: (Tool) -> Unit,
    styles: Styles,
    canUndo: Boolean,
    canRedo: Boolean,
    onUndo: () -> Unit,
    onRedo: () -> Unit,
    onSign: () -> Unit,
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
            checked = tool == Tool.Marker,
            onCheckedChange = { onTool(if (it) Tool.Marker else Tool.Hand) },
            shapes = IconButtonDefaults.toggleableShapes(),
            colors = toggleColors,
        ) {
            Icon(painterResource(styles.markKind.icon), contentDescription = stringResource(styles.markKind.label))
        }
        IconToggleButton(
            checked = tool == Tool.Pen,
            onCheckedChange = { onTool(if (it) Tool.Pen else Tool.Hand) },
            shapes = IconButtonDefaults.toggleableShapes(),
            colors = toggleColors,
        ) {
            Icon(painterResource(R.drawable.ic_stylus), contentDescription = stringResource(R.string.pen))
        }
        IconToggleButton(
            checked = tool == Tool.Note,
            onCheckedChange = { onTool(if (it) Tool.Note else Tool.Hand) },
            shapes = IconButtonDefaults.toggleableShapes(),
            colors = toggleColors,
        ) {
            Icon(painterResource(R.drawable.ic_sticky_note_2), contentDescription = stringResource(R.string.note))
        }
        IconButton(onClick = onSign) {
            Icon(painterResource(R.drawable.ic_signature), contentDescription = stringResource(R.string.signature))
        }
        // The pen's color, else the marker's, and a menu of its colors and kinds or widths
        val pen = tool == Tool.Pen
        val color = if (pen) styles.penColor else styles.markColor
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
                if (pen) {
                    InkChoices(
                        styles.penWidth,
                        color,
                        onWidth = { styles.penWidth = it },
                        onColor = {
                            styles.penColor = it
                            choosing = false
                        },
                        modifier = Modifier.padding(horizontal = 4.dp),
                    )
                } else {
                    MarkupChoices(
                        styles.markKind,
                        color,
                        onKind = {
                            styles.markKind = it
                            onTool(Tool.Marker)
                        },
                        onColor = {
                            styles.markColor = it
                            onTool(Tool.Marker)
                            choosing = false
                        },
                        modifier = Modifier.padding(horizontal = 4.dp),
                    )
                }
            }
        }
        IconButton(onClick = onUndo, enabled = canUndo) {
            Icon(painterResource(R.drawable.ic_undo), contentDescription = stringResource(R.string.undo))
        }
        IconButton(onClick = onRedo, enabled = canRedo) {
            Icon(painterResource(R.drawable.ic_redo), contentDescription = stringResource(R.string.redo))
        }
    }
}

/**
 * A finger or a stylus drawn across the pages, if [draws] takes its kind, from where it
 * touched to where it is, as [onDrag] hears it, then [onEnd] when it lifts; [onCancel] if a
 * second finger comes to pinch or scroll, which this leaves to the gestures before it. A
 * stylus's eraser end goes to [onErase] wherever it touches. Restarts when [key] changes, as
 * the callbacks may then.
 */
internal fun Modifier.drawing(
    key: Any?,
    enabled: Boolean,
    draws: (PointerType) -> Boolean,
    onDrag: (from: Offset, to: Offset) -> Unit,
    onEnd: () -> Unit,
    onCancel: () -> Unit,
    onErase: (Offset) -> Unit,
): Modifier =
    if (!enabled) {
        this
    } else {
        pointerInput(key) {
            awaitEachGesture {
                val down = awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
                if (down.type == PointerType.Eraser) {
                    down.consume()
                    onErase(down.position)
                    while (true) {
                        val change = awaitPointerEvent(PointerEventPass.Initial).changes.firstOrNull { it.id == down.id } ?: break
                        if (!change.pressed) break
                        change.consume()
                        onErase(change.position)
                    }
                    return@awaitEachGesture
                }
                if (!draws(down.type)) return@awaitEachGesture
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
                        // Points between frames too, for smooth strokes
                        for (past in change.historical) onDrag(from, past.position)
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
