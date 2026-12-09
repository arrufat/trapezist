package io.arrufat.trapezist.reader

import io.arrufat.trapezist.resources.*
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandHorizontally
import androidx.compose.material3.VerticalFloatingToolbar
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.drag
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import io.arrufat.trapezist.statusBarsAlways
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.FloatingToolbarDefaults.VibrantFloatingActionButton
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.pointerInput
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.data.Settings

/** What dragging on the pages does with a tool */
enum class Drag {
    /** Marks the text dragged over */
    Text,

    /** Draws a stroke, joined with the next ones into one drawing */
    Stroke,

    /** Drags out a box, from corner to corner */
    Box,
}

/**
 * What a finger does on the pages while annotating; [Hand] scrolls, as when reading. A tool that
 * [drags] draws so; one that [opens] an annotation type opens one of those where tapped, or starts
 * a new one.
 */
enum class Tool(val drags: Drag? = null, val opens: Int? = null) {
    Hand,
    Marker(drags = Drag.Text),
    Pen(drags = Drag.Stroke),
    Note(opens = Annot.NOTE),
    Text(opens = Annot.FREE_TEXT),
    Shape(drags = Drag.Box),
    Redact(drags = Drag.Box),
}

/** Top app bar while annotating: active tool state, undo/redo, and save when modified */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotateTopBar(
    tool: Tool,
    settings: Settings,
    edits: Edits,
    canUndo: Boolean,
    canRedo: Boolean,
    onUndo: () -> Unit,
    onRedo: () -> Unit,
    onSave: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val label = stringResource(
        when (tool) {
            Tool.Hand -> Res.string.scroll
            Tool.Marker -> settings.markKind.label
            Tool.Pen -> Res.string.pen
            Tool.Note -> Res.string.note
            Tool.Text -> Res.string.text_tool
            Tool.Shape -> settings.shapeKind.label
            Tool.Redact -> Res.string.redact
        },
    )
    TopAppBar(
        modifier = modifier,
        windowInsets = WindowInsets.statusBarsAlways,
        colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
        title = {
            Text(
                label,
                style = MaterialTheme.typography.titleMedium,
                color = if (tool == Tool.Hand) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.primary,
            )
        },
        actions = {
            IconButton(onClick = onUndo, enabled = canUndo, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_undo), contentDescription = stringResource(Res.string.undo))
            }
            IconButton(onClick = onRedo, enabled = canRedo, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_redo), contentDescription = stringResource(Res.string.redo))
            }
            if (edits.unsaved) {
                FilledTonalButton(
                    onClick = onSave,
                    enabled = !edits.saving,
                    shapes = ButtonDefaults.shapes(),
                    contentPadding = PaddingValues(horizontal = 16.dp),
                    modifier = Modifier.padding(end = 8.dp).heightIn(min = 40.dp),
                ) {
                    if (edits.saving) {
                        LoadingIndicator(Modifier.size(24.dp))
                    } else {
                        Text(stringResource(Res.string.save))
                    }
                }
            }
        },
    )
}

/**
 * The tools, the chosen one tapped again to scroll, shapes and redaction among more tools with
 * pictures and signatures; the marker's, pen's or shape's style when one is active, or applying
 * redactions; its button ends annotating
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotateToolbar(
    tool: Tool,
    onTool: (Tool) -> Unit,
    settings: Settings,
    onUpdateSettings: ((Settings) -> Settings) -> Unit,
    /** Null where signatures can't be put on pages */
    onSign: (() -> Unit)?,
    onPicture: () -> Unit,
    onApplyRedactions: () -> Unit,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
    /** Down the end edge, as on tablets, rather than across the bottom */
    vertical: Boolean = false,
) {
    val styled = tool == Tool.Marker || tool == Tool.Pen || tool == Tool.Shape
    // Closed again whenever the style button goes away
    var choosing by remember(styled) { mutableStateOf(false) }
    val done: @Composable () -> Unit = {
        VibrantFloatingActionButton(onClick = onDone) {
            Icon(painterResource(Res.drawable.ic_check), contentDescription = stringResource(Res.string.done))
        }
    }
    val colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors()
    val motion = MaterialTheme.motionScheme
    val tools: @Composable () -> Unit = {
        VibrantToggleButton(tool == Tool.Marker, { onTool(if (it) Tool.Marker else Tool.Hand) }, settings.markKind.icon, settings.markKind.label)
        VibrantToggleButton(tool == Tool.Pen, { onTool(if (it) Tool.Pen else Tool.Hand) }, Res.drawable.ic_stylus, Res.string.pen)
        VibrantToggleButton(tool == Tool.Note, { onTool(if (it) Tool.Note else Tool.Hand) }, Res.drawable.ic_sticky_note_2, Res.string.note)
        VibrantToggleButton(tool == Tool.Text, { onTool(if (it) Tool.Text else Tool.Hand) }, Res.drawable.ic_title, Res.string.text_tool)
        MoreTools(tool, settings, onTool, onSign, onPicture)
        AnimatedVisibility(
            visible = tool == Tool.Redact,
            enter = (if (vertical) expandVertically(motion.fastSpatialSpec()) else expandHorizontally(motion.fastSpatialSpec())) +
                fadeIn(motion.fastEffectsSpec()),
            exit = (if (vertical) shrinkVertically(motion.fastSpatialSpec()) else shrinkHorizontally(motion.fastSpatialSpec())) +
                fadeOut(motion.fastEffectsSpec()),
        ) {
            IconButton(onClick = onApplyRedactions, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_check_all), contentDescription = stringResource(Res.string.apply_redactions))
            }
        }
        AnimatedVisibility(
            visible = styled,
            enter = (if (vertical) expandVertically(motion.fastSpatialSpec()) else expandHorizontally(motion.fastSpatialSpec())) +
                fadeIn(motion.fastEffectsSpec()),
            exit = (if (vertical) shrinkVertically(motion.fastSpatialSpec()) else shrinkHorizontally(motion.fastSpatialSpec())) +
                fadeOut(motion.fastEffectsSpec()),
        ) {
            val pen = tool == Tool.Pen
            val color = when (tool) {
                Tool.Pen -> settings.penColor
                Tool.Shape -> settings.shapeColor
                else -> settings.markColor
            }
            val styleLabel = stringResource(Res.string.style)
            Box {
                IconButton(
                    onClick = { choosing = true },
                    shapes = IconButtonDefaults.shapes(),
                    modifier = Modifier.semantics { contentDescription = styleLabel },
                ) {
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
                    if (tool == Tool.Shape) {
                        ShapeChoices(
                            settings.shapeKind,
                            settings.shapeWidth,
                            color,
                            onShape = { shape -> onUpdateSettings { it.copy(shapeKind = shape) } },
                            onWidth = { width -> onUpdateSettings { it.copy(shapeWidth = width) } },
                            onColor = { chosen ->
                                onUpdateSettings { it.copy(shapeColor = chosen) }
                                choosing = false
                            },
                            modifier = Modifier.padding(horizontal = 8.dp),
                        )
                    } else if (pen) {
                        InkChoices(
                            settings.penWidth,
                            color,
                            onWidth = { width -> onUpdateSettings { it.copy(penWidth = width) } },
                            onColor = { chosen ->
                                onUpdateSettings { it.copy(penColor = chosen) }
                                choosing = false
                            },
                            modifier = Modifier.padding(horizontal = 8.dp),
                        )
                    } else {
                        MarkupChoices(
                            settings.markKind,
                            color,
                            onKind = { kind ->
                                onUpdateSettings { it.copy(markKind = kind) }
                                onTool(Tool.Marker)
                            },
                            onColor = { chosen ->
                                onUpdateSettings { it.copy(markColor = chosen) }
                                onTool(Tool.Marker)
                                choosing = false
                            },
                            modifier = Modifier.padding(horizontal = 8.dp),
                        )
                    }
                }
            }
        }
    }
    if (vertical) {
        VerticalFloatingToolbar(expanded = true, floatingActionButton = done, modifier = modifier, colors = colors) { tools() }
    } else {
        HorizontalFloatingToolbar(expanded = true, floatingActionButton = done, modifier = modifier, colors = colors) { tools() }
    }
}

/**
 * Shapes and redaction, toggled as the tools before them, showing the one chosen; and what goes on
 * a page once: a picture, a signature
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun MoreTools(tool: Tool, settings: Settings, onTool: (Tool) -> Unit, onSign: (() -> Unit)?, onPicture: () -> Unit) {
    var open by remember { mutableStateOf(false) }
    val chosen = tool.drags == Drag.Box
    Box {
        VibrantToggleButton(
            chosen,
            { open = true },
            when (tool) {
                Tool.Shape -> settings.shapeKind.icon
                Tool.Redact -> Res.drawable.ic_redact
                else -> Res.drawable.ic_shapes
            },
            Res.string.more_tools,
        )
        DropdownMenu(expanded = open, onDismissRequest = { open = false }) {
            val item = @Composable { label: StringResource, icon: DrawableResource, checked: Boolean, onClick: () -> Unit ->
                DropdownMenuItem(
                    text = { Text(stringResource(label)) },
                    leadingIcon = { Icon(painterResource(icon), contentDescription = null) },
                    trailingIcon = if (checked) ({ Icon(painterResource(Res.drawable.ic_check), contentDescription = null) }) else null,
                    onClick = {
                        open = false
                        onClick()
                    },
                )
            }
            item(Res.string.shapes, settings.shapeKind.icon, tool == Tool.Shape) { onTool(if (tool == Tool.Shape) Tool.Hand else Tool.Shape) }
            item(Res.string.redact, Res.drawable.ic_redact, tool == Tool.Redact) { onTool(if (tool == Tool.Redact) Tool.Hand else Tool.Redact) }
            item(Res.string.picture, Res.drawable.ic_add_photo_alternate, false, onPicture)
            if (onSign != null) item(Res.string.signature, Res.drawable.ic_signature, false, onSign)
        }
    }
}

/**
 * A finger or stylus drawn across the pages, if [draws] takes its kind; [onCancel] if a second
 * finger comes to pinch or scroll. A stylus's eraser goes to [onErase]. Restarts when [key]
 * changes, as the callbacks may then.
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
                    drag(down.id) { change ->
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

/** The text a marker drawn [from] a point [to] another goes over, on the page it began on */
internal suspend fun markedText(document: Document, rows: Rows, list: LazyListState, zoom: ZoomState, from: Offset, to: Offset): Selection? {
    val start = pagePointAt(rows, list, zoom, from) ?: return null
    val placement = placementOf(rows, list, zoom, start.page) ?: return null
    val end = placement.toPoints(to)
    return document.select(start.page, start.x, start.y, end.x, end.y).takeUnless { it.isEmpty }
}
