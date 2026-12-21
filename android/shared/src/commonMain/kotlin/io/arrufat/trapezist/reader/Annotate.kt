package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.drag
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.FloatingToolbarDefaults.VibrantFloatingActionButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TooltipAnchorPosition
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.VerticalDivider
import androidx.compose.material3.VerticalFloatingToolbar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.data.AnnotColors
import io.arrufat.trapezist.data.PenColors
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.resources.*
import io.arrufat.trapezist.statusBarsAlways
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Pointer drag gesture semantics for an annotation [Tool]. */
enum class Drag {
    /** Selects text dragged over for markup. */
    Text,

    /** Draws freehand ink strokes merged into one annotation after a pause. */
    Stroke,

    /** Drags out a rectangular box from corner to corner. */
    Box,
}

/** Active annotation tool. */
enum class Tool(val drags: Drag? = null, val opens: Int? = null) {
    Select,
    SelectArea(drags = Drag.Box),
    Marker(drags = Drag.Text),
    Note(opens = Annot.NOTE),
    Caret(opens = Annot.CARET),
    Text(opens = Annot.FREE_TEXT),
    Pen(drags = Drag.Stroke),
    Shape(drags = Drag.Box),
    FormField(drags = Drag.Box),
    EditText,
    Redact(drags = Drag.Box),
}

/** Item displayed in [AnnotateMainToolbar] in group order. */
enum class AnnotToolbarItem {
    Select,
    SelectArea,
    Marker,
    Note,
    Caret,
    Text,
    Pen,
    Shape,
    Image,
    Signature,
    FormField,
    EditText,
    Redact;

    val tool: Tool?
        get() = when (this) {
            Select -> Tool.Select
            SelectArea -> Tool.SelectArea
            Marker -> Tool.Marker
            Note -> Tool.Note
            Caret -> Tool.Caret
            Text -> Tool.Text
            Pen -> Tool.Pen
            Shape -> Tool.Shape
            FormField -> Tool.FormField
            EditText -> Tool.EditText
            Redact -> Tool.Redact
            Image, Signature -> null
        }
}

/** Four logical tool groups for [AnnotateMainToolbar]. */
object AnnotationToolGroups {
    val selection: List<AnnotToolbarItem> = listOf(
        AnnotToolbarItem.Select,
        AnnotToolbarItem.SelectArea,
    )

    val commenting: List<AnnotToolbarItem> = listOf(
        AnnotToolbarItem.Marker,
        AnnotToolbarItem.Note,
        AnnotToolbarItem.Caret,
    )

    fun adding(hasSignatures: Boolean): List<AnnotToolbarItem> = buildList {
        add(AnnotToolbarItem.Text)
        add(AnnotToolbarItem.Pen)
        add(AnnotToolbarItem.Shape)
        add(AnnotToolbarItem.Image)
        if (hasSignatures) add(AnnotToolbarItem.Signature)
        add(AnnotToolbarItem.FormField)
    }

    val pageModification: List<AnnotToolbarItem> = listOf(
        AnnotToolbarItem.EditText,
        AnnotToolbarItem.Redact,
    )

    fun groups(hasSignatures: Boolean = false): List<List<AnnotToolbarItem>> =
        listOf(selection, commenting, adding(hasSignatures), pageModification)
}

/** Contextual options bar variant shown in [AnnotateOptionsBar]. */
enum class OptionsKind {
    Marker,
    Note,
    Caret,
    Text,
    Pen,
    Shape,
    PolygonDraft,
    FormField,
    Redact,
    Stamp,
}

/**
 * Resolves the [OptionsKind] for active [tool], [selectedAnnotType], and [hasPolygonDraft],
 * or `null` when no options bar applies.
 */
fun optionsKindFor(
    tool: Tool,
    selectedAnnotType: Int? = null,
    hasPolygonDraft: Boolean = false,
): OptionsKind? {
    if (hasPolygonDraft) return OptionsKind.PolygonDraft
    if (selectedAnnotType != null) {
        return when (selectedAnnotType) {
            Annot.HIGHLIGHT, Annot.STRIKE_OUT, Annot.UNDERLINE, Annot.SQUIGGLY -> OptionsKind.Marker
            Annot.NOTE -> OptionsKind.Note
            Annot.CARET -> OptionsKind.Caret
            Annot.FREE_TEXT -> OptionsKind.Text
            Annot.INK -> OptionsKind.Pen
            Annot.LINE, Annot.SQUARE, Annot.CIRCLE, Annot.POLYGON, Annot.POLYLINE -> OptionsKind.Shape
            Annot.REDACT -> OptionsKind.Redact
            Annot.STAMP -> OptionsKind.Stamp
            Annot.WIDGET -> if (tool == Tool.FormField) OptionsKind.FormField else null
            else -> null
        }
    }
    return when (tool) {
        Tool.Marker -> OptionsKind.Marker
        Tool.Note -> OptionsKind.Note
        Tool.Caret -> OptionsKind.Caret
        Tool.Text -> OptionsKind.Text
        Tool.Pen -> OptionsKind.Pen
        Tool.Shape -> OptionsKind.Shape
        Tool.FormField -> OptionsKind.FormField
        Tool.Redact -> OptionsKind.Redact
        Tool.Select, Tool.SelectArea, Tool.EditText -> null
    }
}

internal fun Tool.icon(settings: Settings): DrawableResource = when (this) {
    Tool.Select -> Res.drawable.ic_select_pointer
    Tool.SelectArea -> Res.drawable.ic_select_area
    Tool.Marker -> settings.markKind.icon
    Tool.Note -> Res.drawable.ic_sticky_note_2
    Tool.Caret -> Res.drawable.ic_caret
    Tool.Text -> Res.drawable.ic_title
    Tool.Pen -> Res.drawable.ic_stylus
    Tool.Shape -> settings.shapeKind.icon
    Tool.FormField -> Res.drawable.ic_form_fields
    Tool.EditText -> Res.drawable.ic_edit_text
    Tool.Redact -> Res.drawable.ic_redact
}

internal fun Tool.label(settings: Settings): StringResource = when (this) {
    Tool.Select -> Res.string.select_tool
    Tool.SelectArea -> Res.string.select_area_tool
    Tool.Marker -> settings.markKind.label
    Tool.Note -> Res.string.note
    Tool.Caret -> Res.string.caret_tool
    Tool.Text -> Res.string.text_tool
    Tool.Pen -> Res.string.pen
    Tool.Shape -> settings.shapeKind.label
    Tool.FormField -> Res.string.form_field_tool
    Tool.EditText -> Res.string.edit_text_tool
    Tool.Redact -> Res.string.redact
}

/** Top app bar shown during annotation mode with active tool, attach, undo/redo, paste, and save. */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotateTopBar(
    tool: Tool,
    settings: Settings,
    edits: Edits,
    canUndo: Boolean,
    canRedo: Boolean,
    canPaste: Boolean,
    onUndo: () -> Unit,
    onRedo: () -> Unit,
    onPaste: () -> Unit,
    onAttachFile: () -> Unit = {},
    pendingAttachmentName: String? = null,
    onCancelAttachment: () -> Unit = {},
    onSave: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val placingAttachment = pendingAttachmentName != null
    val label = pendingAttachmentName ?: stringResource(tool.label(settings))
    val active = placingAttachment || tool != Tool.Select
    TopAppBar(
        modifier = modifier,
        windowInsets = WindowInsets.statusBarsAlways,
        colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
        title = {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Icon(
                    painterResource(if (placingAttachment) Res.drawable.ic_attach_file else tool.icon(settings)),
                    contentDescription = null,
                    tint = if (active) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.size(20.dp),
                )
                Text(
                    label,
                    style = MaterialTheme.typography.titleMedium,
                    color = if (active) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        },
        actions = {
            if (placingAttachment) {
                Tooltip(Res.string.cancel, TooltipAnchorPosition.Below) {
                    IconButton(onClick = onCancelAttachment, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.cancel))
                    }
                }
            } else {
                Tooltip(Res.string.attach_file, TooltipAnchorPosition.Below) {
                    IconButton(onClick = onAttachFile, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_attach_file), contentDescription = stringResource(Res.string.attach_file))
                    }
                }
            }
            Tooltip(Res.string.undo, TooltipAnchorPosition.Below) {
                IconButton(onClick = onUndo, enabled = canUndo, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_undo), contentDescription = stringResource(Res.string.undo))
                }
            }
            Tooltip(Res.string.redo, TooltipAnchorPosition.Below) {
                IconButton(onClick = onRedo, enabled = canRedo, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_redo), contentDescription = stringResource(Res.string.redo))
                }
            }
            if (canPaste) {
                Tooltip(Res.string.paste, TooltipAnchorPosition.Below) {
                    IconButton(onClick = onPaste, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_content_paste), contentDescription = stringResource(Res.string.paste))
                    }
                }
            }
            SaveButton(edits, onSave)
        },
    )
}

/** Right-anchored vertical floating toolbar listing all four annotation tool groups and Done FAB. */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotateMainToolbar(
    tool: Tool,
    onTool: (Tool) -> Unit,
    settings: Settings,
    onSign: (() -> Unit)?,
    onPicture: () -> Unit,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val groups = AnnotationToolGroups.groups(hasSignatures = onSign != null)
    val done: @Composable () -> Unit = {
        Tooltip(Res.string.done, TooltipAnchorPosition.Start) {
            VibrantFloatingActionButton(onClick = onDone) {
                Icon(painterResource(Res.drawable.ic_check), contentDescription = stringResource(Res.string.done))
            }
        }
    }
    VerticalFloatingToolbar(
        expanded = true,
        floatingActionButton = done,
        modifier = modifier,
        colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors(),
    ) {
        groups.forEachIndexed { groupIndex, items ->
            if (groupIndex > 0) {
                HorizontalDivider(
                    modifier = Modifier.width(28.dp).padding(vertical = 4.dp),
                    color = MaterialTheme.colorScheme.onPrimaryContainer.copy(alpha = 0.24f),
                )
            }
            for (item in items) {
                val itemTool = item.tool
                if (itemTool != null) {
                    val icon = itemTool.icon(settings)
                    val label = itemTool.label(settings)
                    Tooltip(label, TooltipAnchorPosition.Start) {
                        VibrantToggleButton(
                            checked = tool == itemTool,
                            onCheckedChange = { checked -> onTool(if (checked) itemTool else Tool.Select) },
                            icon = icon,
                            contentDescription = label,
                        )
                    }
                } else if (item == AnnotToolbarItem.Image) {
                    Tooltip(Res.string.picture, TooltipAnchorPosition.Start) {
                        IconButton(onClick = onPicture, shapes = IconButtonDefaults.shapes()) {
                            Icon(
                                painterResource(Res.drawable.ic_add_photo_alternate),
                                contentDescription = stringResource(Res.string.picture),
                            )
                        }
                    }
                } else if (item == AnnotToolbarItem.Signature && onSign != null) {
                    Tooltip(Res.string.signature, TooltipAnchorPosition.Start) {
                        IconButton(onClick = onSign, shapes = IconButtonDefaults.shapes()) {
                            Icon(
                                painterResource(Res.drawable.ic_signature),
                                contentDescription = stringResource(Res.string.signature),
                            )
                        }
                    }
                }
            }
        }
    }
}

/**
 * Contextual horizontal floating toolbar for the active annotation tool or selected annotation.
 * Dispatches style and selection mutations directly onto [session] when non-null.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotateOptionsBar(
    visible: Boolean,
    kind: OptionsKind?,
    tool: Tool,
    settings: Settings,
    picked: Picked?,
    selectedField: Listed?,
    polygonCorners: Int,
    fromTop: Boolean,
    session: AnnotationSession? = null,
    modifier: Modifier = Modifier,
) {
    val motion = MaterialTheme.motionScheme
    AnimatedVisibility(
        visible = visible && kind != null,
        modifier = modifier,
        enter = slideInVertically(motion.defaultSpatialSpec()) { if (fromTop) -it else it } + fadeIn(motion.fastEffectsSpec()),
        exit = slideOutVertically(motion.fastSpatialSpec()) { if (fromTop) -it else it } + fadeOut(motion.fastEffectsSpec()),
    ) {
        val activeKind = kind ?: return@AnimatedVisibility
        val tipPos = if (fromTop) TooltipAnchorPosition.Below else TooltipAnchorPosition.Above
        HorizontalFloatingToolbar(
            expanded = true,
            modifier = Modifier.height(FloatingToolbarDefaults.ContainerSize),
            colors = FloatingToolbarDefaults.standardFloatingToolbarColors(),
        ) {
            Row(
                modifier = Modifier.horizontalScroll(rememberScrollState()),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                when (activeKind) {
                    OptionsKind.Marker -> {
                        MarkupKindButtons(picked?.kind ?: settings.markKind, { session?.setMarkupKind(it) }, tipPos)
                        OptionsDivider()
                        ColorChoices(AnnotColors, picked?.color ?: settings.markColor) { session?.setMarkupColor(it) }
                    }
                    OptionsKind.Note -> {
                        ColorChoices(AnnotColors, picked?.color ?: settings.noteColor) { session?.setNoteColor(it) }
                    }
                    OptionsKind.Caret -> {
                        ColorChoices(AnnotColors, picked?.color ?: settings.caretColor) { session?.setCaretColor(it) }
                    }
                    OptionsKind.Text -> {
                        FontFamilyButtons(picked?.font ?: settings.freeTextFont) { session?.setFreeTextFont(it) }
                        OptionsDivider()
                        FontSizeStepper(picked?.fontSize ?: settings.freeTextSize, { session?.setFreeTextSize(it) }, tipPos)
                        OptionsDivider()
                        ColorChoices(PenColors, picked?.color ?: settings.freeTextColor) { session?.setFreeTextColor(it) }
                    }
                    OptionsKind.Pen -> {
                        StrokeWidthButtons(picked?.width ?: settings.penWidth, { session?.setPenWidth(it) }, tipPos)
                        OptionsDivider()
                        ColorChoices(PenColors, picked?.color ?: settings.penColor) { session?.setPenColor(it) }
                    }
                    OptionsKind.Shape -> {
                        if (picked == null && tool == Tool.Shape) {
                            ShapeKindButtons(settings.shapeKind, { session?.setShapeKind(it) }, tipPos)
                            OptionsDivider()
                        }
                        StrokeWidthButtons(picked?.width ?: settings.shapeWidth, { session?.setShapeWidth(it) }, tipPos)
                        OptionsDivider()
                        ColorChoices(PenColors, picked?.color ?: settings.shapeColor) { session?.setShapeColor(it) }
                    }
                    OptionsKind.PolygonDraft -> {
                        OutlinedButton(
                            onClick = { session?.undoPolygonCorner() },
                            enabled = polygonCorners > 0,
                            shapes = ButtonDefaults.shapes(),
                            contentPadding = PaddingValues(horizontal = 12.dp),
                        ) {
                            Icon(painterResource(Res.drawable.ic_undo), contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.size(6.dp))
                            Text(stringResource(Res.string.undo_corner), maxLines = 1)
                        }
                        FilledTonalButton(
                            onClick = { session?.finishPolygon() },
                            enabled = polygonCorners >= 3,
                            shapes = ButtonDefaults.shapes(),
                            contentPadding = PaddingValues(horizontal = 12.dp),
                        ) {
                            Icon(painterResource(Res.drawable.ic_check), contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.size(6.dp))
                            Text(stringResource(Res.string.close_polygon), maxLines = 1)
                        }
                        Tooltip(Res.string.cancel, tipPos) {
                            IconButton(onClick = { session?.cancelPolygon() }, shapes = IconButtonDefaults.shapes()) {
                                Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.cancel))
                            }
                        }
                    }
                    OptionsKind.FormField -> {
                        FieldKindButtons(settings.fieldKind, { session?.setFieldKind(it) }, tipPos)
                        if (selectedField != null) {
                            OptionsDivider()
                            FilledTonalButton(
                                onClick = { session?.openFieldProperties() },
                                shapes = ButtonDefaults.shapes(),
                                contentPadding = PaddingValues(horizontal = 12.dp),
                            ) {
                                Icon(painterResource(Res.drawable.ic_tune), contentDescription = null, modifier = Modifier.size(18.dp))
                                Spacer(Modifier.size(6.dp))
                                Text(stringResource(Res.string.field_properties_action), maxLines = 1)
                            }
                            if (selectedField.annot.widget != Annot.WIDGET_SIGNED) {
                                AnnotDeleteButton(tipPos) { session?.deleteSelected() }
                            }
                        }
                    }
                    OptionsKind.Redact -> {
                        val color = picked?.color ?: settings.redactColor
                        val overlayText = picked?.overlayText ?: settings.redactOverlayText
                        val overlayRepeat = picked?.overlayRepeat ?: settings.redactOverlayRepeat
                        ColorChoices(PenColors, color) { session?.setRedactColor(it) }
                        OptionsDivider()
                        OutlinedButton(
                            onClick = { session?.editRedactOverlayText() },
                            shapes = ButtonDefaults.shapes(),
                            contentPadding = PaddingValues(horizontal = 12.dp),
                        ) {
                            Icon(painterResource(Res.drawable.ic_title), contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.size(6.dp))
                            Text(
                                overlayText.ifBlank { stringResource(Res.string.overlay_text) },
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        Tooltip(Res.string.repeat_overlay_text, tipPos) {
                            IconToggleButton(
                                checked = overlayRepeat,
                                onCheckedChange = { session?.updateRedactOverlayRepeat(it) },
                                shapes = IconButtonDefaults.toggleableShapes(),
                            ) {
                                Icon(
                                    painterResource(Res.drawable.ic_repeat),
                                    contentDescription = stringResource(Res.string.repeat_overlay_text),
                                )
                            }
                        }
                        OptionsDivider()
                        FilledTonalButton(
                            onClick = { session?.askToApplyRedactions() },
                            shapes = ButtonDefaults.shapes(),
                            colors = ButtonDefaults.filledTonalButtonColors(
                                containerColor = MaterialTheme.colorScheme.errorContainer,
                                contentColor = MaterialTheme.colorScheme.onErrorContainer,
                            ),
                            contentPadding = PaddingValues(horizontal = 14.dp),
                        ) {
                            Text(stringResource(Res.string.apply), maxLines = 1)
                        }
                    }
                    OptionsKind.Stamp -> {
                        FilledTonalButton(
                            onClick = { session?.requestChangeStampImage() },
                            shapes = ButtonDefaults.shapes(),
                            contentPadding = PaddingValues(horizontal = 12.dp),
                        ) {
                            Icon(painterResource(Res.drawable.ic_add_photo_alternate), contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.size(6.dp))
                            Text(stringResource(Res.string.change_image), maxLines = 1)
                        }
                    }
                }
                val showSelectedActions = (picked != null || activeKind == OptionsKind.Stamp) &&
                    activeKind != OptionsKind.PolygonDraft &&
                    activeKind != OptionsKind.FormField
                if (showSelectedActions) {
                    OptionsDivider()
                    SelectedActionsRow(
                        includeComment = activeKind != OptionsKind.Text && activeKind != OptionsKind.Redact,
                        readonly = picked?.readonly == true,
                        tooltipPosition = tipPos,
                        onComment = { session?.commentSelected() },
                        onCopy = { session?.copySelected() },
                        onCut = { session?.cutSelected() },
                        onDelete = { session?.deleteSelected() },
                    )
                }
            }
        }
    }
}

@Composable
private fun OptionsDivider() {
    VerticalDivider(
        modifier = Modifier.height(24.dp),
        color = MaterialTheme.colorScheme.outlineVariant,
    )
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun FontSizeStepper(
    size: Float,
    onSize: (Float) -> Unit,
    tooltipPosition: TooltipAnchorPosition = TooltipAnchorPosition.Above,
) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(2.dp)) {
        Tooltip(Res.string.decrease_font_size, tooltipPosition) {
            IconButton(
                onClick = { onSize(stepFontSize(size, -1)) },
                enabled = size > MinFreeTextSize,
                shapes = IconButtonDefaults.shapes(),
            ) {
                Icon(painterResource(Res.drawable.ic_text_decrease), contentDescription = stringResource(Res.string.decrease_font_size))
            }
        }
        Text(
            stringResource(Res.string.points, size.roundToInt()),
            style = MaterialTheme.typography.labelLarge,
            maxLines = 1,
        )
        Tooltip(Res.string.increase_font_size, tooltipPosition) {
            IconButton(
                onClick = { onSize(stepFontSize(size, 1)) },
                enabled = size < MaxFreeTextSize,
                shapes = IconButtonDefaults.shapes(),
            ) {
                Icon(painterResource(Res.drawable.ic_text_increase), contentDescription = stringResource(Res.string.increase_font_size))
            }
        }
    }
}

/**
 * Captures single-pointer drawing gestures for pointer types accepted by [draws] and stylus eraser
 * strokes via [onErase]; cancels when a second pointer arrives so pinch/scroll takes over.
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
                        // Consume on Initial pass before the scrollable page list claims the drag.
                        change.consume()
                        moved = true
                        for (past in change.historical) onDrag(from, past.position)
                        onDrag(from, change.position)
                    }
                }
                if (moved) onEnd()
            }
        }
    }

/** Returns the text selection dragged from [from] to [to] on the starting page, or `null` if empty. */
internal suspend fun markedText(document: Document, rows: Rows, list: LazyListState, zoom: ZoomState, from: Offset, to: Offset): Selection? {
    val start = pagePointAt(rows, list, zoom, from) ?: return null
    val placement = placementOf(rows, list, zoom, start.page) ?: return null
    val end = placement.toPoints(to)
    return document.select(start.page, start.x, start.y, end.x, end.y).takeUnless { it.isEmpty }
}
