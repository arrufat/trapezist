package io.arrufat.trapezist.reader

import io.arrufat.trapezist.resources.*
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
import androidx.compose.foundation.layout.heightIn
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
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import io.arrufat.trapezist.TooltipPosition
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.VerticalDivider
import androidx.compose.material3.VerticalFloatingToolbar
import io.arrufat.trapezist.Tooltip
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.FieldKind
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.core.Shape
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.data.AnnotColors
import io.arrufat.trapezist.data.MarkupColors
import io.arrufat.trapezist.data.PenColors
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.statusBarsAlways
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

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
 * Active annotation tool, matching GTK's `Annotator/Bar.zig` tool set:
 * - Group 1 (Selection): [Select], [SelectArea]
 * - Group 2 (Commenting): [Marker], [Note], [Caret]
 * - Group 3 (Adding): [Text], [Pen], [Shape], *(Image, Signature actions)*, [FormField]
 * - Group 4 (Page Modification): [EditText], [Redact]
 */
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

/** An item displayed inside the right-anchored annotation toolbar, in exact GTK group order */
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

/**
 * The 4 logical annotation tool groups matching GTK `src/gtk/Annotator/Bar.zig` (`tool_groups = { 2, 3, 5, 2 }`),
 * with optional Handwritten Signature inside Group 3 when the platform supports it.
 */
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

/** Which contextual options bar content is currently shown */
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
 * Determines which options bar to show from active [tool], [selectedAnnotType] (even while in
 * [Tool.Select] mode, matching GTK `Annotator.zig:syncBar`), and whether a polygon draft is active.
 * Returns null when no options bar should be shown.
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

/** Top app bar while annotating: active tool icon + name, undo/redo, attach file, paste, and save when modified */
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
                Tooltip(Res.string.cancel, TooltipPosition.Below) {
                    IconButton(onClick = onCancelAttachment, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.cancel))
                    }
                }
            } else {
                Tooltip(Res.string.attach_file, TooltipPosition.Below) {
                    IconButton(onClick = onAttachFile, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_attach_file), contentDescription = stringResource(Res.string.attach_file))
                    }
                }
            }
            Tooltip(Res.string.undo, TooltipPosition.Below) {
                IconButton(onClick = onUndo, enabled = canUndo, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_undo), contentDescription = stringResource(Res.string.undo))
                }
            }
            Tooltip(Res.string.redo, TooltipPosition.Below) {
                IconButton(onClick = onRedo, enabled = canRedo, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_redo), contentDescription = stringResource(Res.string.redo))
                }
            }
            if (canPaste) {
                Tooltip(Res.string.paste, TooltipPosition.Below) {
                    IconButton(onClick = onPaste, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_content_paste), contentDescription = stringResource(Res.string.paste))
                    }
                }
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
 * Right-anchored Material 3 Expressive [VerticalFloatingToolbar] displaying all 4 GTK tool groups
 * separated by [HorizontalDivider], with a pinned Done [VibrantFloatingActionButton] in the FAB
 * slot outside the scrollable tool column.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotateMainToolbar(
    tool: Tool,
    onTool: (Tool) -> Unit,
    settings: Settings,
    /** Null where handwritten signatures aren't available */
    onSign: (() -> Unit)?,
    onPicture: () -> Unit,
    onDone: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val groups = AnnotationToolGroups.groups(hasSignatures = onSign != null)
    val done: @Composable () -> Unit = {
        Tooltip(Res.string.done, TooltipPosition.Start) {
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
                    Tooltip(label, TooltipPosition.Start) {
                        VibrantToggleButton(
                            checked = tool == itemTool,
                            onCheckedChange = { checked ->
                                onTool(if (checked) itemTool else Tool.Select)
                            },
                            icon = icon,
                            contentDescription = label,
                        )
                    }
                } else if (item == AnnotToolbarItem.Image) {
                    Tooltip(Res.string.picture, TooltipPosition.Start) {
                        IconButton(onClick = onPicture, shapes = IconButtonDefaults.shapes()) {
                            Icon(
                                painterResource(Res.drawable.ic_add_photo_alternate),
                                contentDescription = stringResource(Res.string.picture),
                            )
                        }
                    }
                } else if (item == AnnotToolbarItem.Signature && onSign != null) {
                    Tooltip(Res.string.signature, TooltipPosition.Start) {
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

/** Callbacks for [AnnotateOptionsBar] */
internal class OptionsBarActions(
    val onMarkupKind: (Markup) -> Unit,
    val onMarkupColor: (Int) -> Unit,
    val onNoteColor: (Int) -> Unit,
    val onCaretColor: (Int) -> Unit,
    val onFreeTextFont: (TextFont) -> Unit,
    val onFreeTextSize: (Float) -> Unit,
    val onFreeTextColor: (Int) -> Unit,
    val onPenWidth: (Float) -> Unit,
    val onPenColor: (Int) -> Unit,
    val onShapeKind: (Shape) -> Unit,
    val onShapeWidth: (Float) -> Unit,
    val onShapeColor: (Int) -> Unit,
    val onPolygonUndoCorner: () -> Unit,
    val onPolygonClose: () -> Unit,
    val onPolygonCancel: () -> Unit,
    val onFieldKind: (FieldKind) -> Unit,
    val onFieldProperties: () -> Unit,
    val onRedactColor: (Int) -> Unit,
    val onEditOverlayText: () -> Unit,
    val onRedactRepeat: (Boolean) -> Unit,
    val onApplyRedactions: () -> Unit,
    val onChangeImage: () -> Unit,
    val onCommentSelected: () -> Unit,
    val onCopySelected: () -> Unit,
    val onCutSelected: () -> Unit,
    val onDeleteSelected: () -> Unit,
)

/**
 * Contextual Tool Options Bar rendered with Material 3 Expressive [HorizontalFloatingToolbar],
 * placed at TOP on tablets/desktop and BOTTOM on phones.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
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
    actions: OptionsBarActions,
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
        val tipPos = if (fromTop) TooltipPosition.Below else TooltipPosition.Above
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
                        val markKind = picked?.kind ?: settings.markKind
                        val markColor = picked?.color ?: settings.markColor
                        MarkupKindButtons(markKind, actions.onMarkupKind, tipPos)
                        OptionsDivider()
                        ColorChoices(AnnotColors, markColor, actions.onMarkupColor)
                        if (picked != null) {
                            OptionsDivider()
                            SelectedActionsRow(
                                includeComment = true,
                                readonly = picked.readonly,
                                tooltipPosition = tipPos,
                                onComment = actions.onCommentSelected,
                                onCopy = actions.onCopySelected,
                                onCut = actions.onCutSelected,
                                onDelete = actions.onDeleteSelected,
                            )
                        }
                    }

                    OptionsKind.Note -> {
                        val noteColor = picked?.color ?: settings.noteColor
                        ColorChoices(AnnotColors, noteColor, actions.onNoteColor)
                        if (picked != null) {
                            OptionsDivider()
                            SelectedActionsRow(
                                includeComment = true,
                                readonly = picked.readonly,
                                tooltipPosition = tipPos,
                                onComment = actions.onCommentSelected,
                                onCopy = actions.onCopySelected,
                                onCut = actions.onCutSelected,
                                onDelete = actions.onDeleteSelected,
                            )
                        }
                    }

                    OptionsKind.Caret -> {
                        val caretColor = picked?.color ?: settings.caretColor
                        ColorChoices(AnnotColors, caretColor, actions.onCaretColor)
                        if (picked != null) {
                            OptionsDivider()
                            SelectedActionsRow(
                                includeComment = true,
                                readonly = picked.readonly,
                                tooltipPosition = tipPos,
                                onComment = actions.onCommentSelected,
                                onCopy = actions.onCopySelected,
                                onCut = actions.onCutSelected,
                                onDelete = actions.onDeleteSelected,
                            )
                        }
                    }

                    OptionsKind.Text -> {
                        val font = picked?.font ?: settings.freeTextFont
                        val fontSize = picked?.fontSize ?: settings.freeTextSize
                        val color = picked?.color ?: settings.freeTextColor
                        FontFamilyButtons(font, actions.onFreeTextFont)
                        OptionsDivider()
                        FontSizeStepper(fontSize, actions.onFreeTextSize, tipPos)
                        OptionsDivider()
                        ColorChoices(PenColors, color, actions.onFreeTextColor)
                        if (picked != null) {
                            OptionsDivider()
                            SelectedActionsRow(
                                includeComment = false,
                                readonly = picked.readonly,
                                tooltipPosition = tipPos,
                                onComment = actions.onCommentSelected,
                                onCopy = actions.onCopySelected,
                                onCut = actions.onCutSelected,
                                onDelete = actions.onDeleteSelected,
                            )
                        }
                    }

                    OptionsKind.Pen -> {
                        val width = picked?.width ?: settings.penWidth
                        val color = picked?.color ?: settings.penColor
                        StrokeWidthButtons(width, actions.onPenWidth, tipPos)
                        OptionsDivider()
                        ColorChoices(PenColors, color, actions.onPenColor)
                        if (picked != null) {
                            OptionsDivider()
                            SelectedActionsRow(
                                includeComment = true,
                                readonly = picked.readonly,
                                tooltipPosition = tipPos,
                                onComment = actions.onCommentSelected,
                                onCopy = actions.onCopySelected,
                                onCut = actions.onCutSelected,
                                onDelete = actions.onDeleteSelected,
                            )
                        }
                    }

                    OptionsKind.Shape -> {
                        if (picked == null && tool == Tool.Shape) {
                            ShapeKindButtons(settings.shapeKind, actions.onShapeKind, tipPos)
                            OptionsDivider()
                        }
                        val width = picked?.width ?: settings.shapeWidth
                        val color = picked?.color ?: settings.shapeColor
                        StrokeWidthButtons(width, actions.onShapeWidth, tipPos)
                        OptionsDivider()
                        ColorChoices(PenColors, color, actions.onShapeColor)
                        if (picked != null) {
                            OptionsDivider()
                            SelectedActionsRow(
                                includeComment = true,
                                readonly = picked.readonly,
                                tooltipPosition = tipPos,
                                onComment = actions.onCommentSelected,
                                onCopy = actions.onCopySelected,
                                onCut = actions.onCutSelected,
                                onDelete = actions.onDeleteSelected,
                            )
                        }
                    }

                    OptionsKind.PolygonDraft -> {
                        OutlinedButton(
                            onClick = actions.onPolygonUndoCorner,
                            enabled = polygonCorners > 0,
                            shapes = ButtonDefaults.shapes(),
                            contentPadding = PaddingValues(horizontal = 12.dp),
                        ) {
                            Icon(painterResource(Res.drawable.ic_undo), contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.size(6.dp))
                            Text(stringResource(Res.string.undo_corner), maxLines = 1)
                        }
                        FilledTonalButton(
                            onClick = actions.onPolygonClose,
                            enabled = polygonCorners >= 3,
                            shapes = ButtonDefaults.shapes(),
                            contentPadding = PaddingValues(horizontal = 12.dp),
                        ) {
                            Icon(painterResource(Res.drawable.ic_check), contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.size(6.dp))
                            Text(stringResource(Res.string.close_polygon), maxLines = 1)
                        }
                        Tooltip(Res.string.cancel, tipPos) {
                            IconButton(onClick = actions.onPolygonCancel, shapes = IconButtonDefaults.shapes()) {
                                Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.cancel))
                            }
                        }
                    }

                    OptionsKind.FormField -> {
                        FieldKindButtons(settings.fieldKind, actions.onFieldKind, tipPos)
                        if (selectedField != null) {
                            OptionsDivider()
                            FilledTonalButton(
                                onClick = actions.onFieldProperties,
                                shapes = ButtonDefaults.shapes(),
                                contentPadding = PaddingValues(horizontal = 12.dp),
                            ) {
                                Icon(painterResource(Res.drawable.ic_tune), contentDescription = null, modifier = Modifier.size(18.dp))
                                Spacer(Modifier.size(6.dp))
                                Text(stringResource(Res.string.field_properties_action), maxLines = 1)
                            }
                            if (selectedField.annot.widget != Annot.WIDGET_SIGNED) {
                                Tooltip(Res.string.delete, tipPos) {
                                    IconButton(
                                        onClick = actions.onDeleteSelected,
                                        shapes = IconButtonDefaults.shapes(),
                                        colors = IconButtonDefaults.iconButtonColors(contentColor = MaterialTheme.colorScheme.error),
                                    ) {
                                        Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.delete))
                                    }
                                }
                            }
                        }
                    }

                    OptionsKind.Redact -> {
                        val color = picked?.color ?: settings.redactColor
                        val overlayText = picked?.overlayText ?: settings.redactOverlayText
                        val overlayRepeat = picked?.overlayRepeat ?: settings.redactOverlayRepeat
                        ColorChoices(PenColors, color, actions.onRedactColor)
                        OptionsDivider()
                        OutlinedButton(
                            onClick = actions.onEditOverlayText,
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
                                onCheckedChange = actions.onRedactRepeat,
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
                            onClick = actions.onApplyRedactions,
                            shapes = ButtonDefaults.shapes(),
                            colors = ButtonDefaults.filledTonalButtonColors(
                                containerColor = MaterialTheme.colorScheme.errorContainer,
                                contentColor = MaterialTheme.colorScheme.onErrorContainer,
                            ),
                            contentPadding = PaddingValues(horizontal = 14.dp),
                        ) {
                            Text(stringResource(Res.string.apply), maxLines = 1)
                        }
                        if (picked != null) {
                            OptionsDivider()
                            SelectedActionsRow(
                                includeComment = false,
                                readonly = picked.readonly,
                                tooltipPosition = tipPos,
                                onComment = actions.onCommentSelected,
                                onCopy = actions.onCopySelected,
                                onCut = actions.onCutSelected,
                                onDelete = actions.onDeleteSelected,
                            )
                        }
                    }

                    OptionsKind.Stamp -> {
                        FilledTonalButton(
                            onClick = actions.onChangeImage,
                            shapes = ButtonDefaults.shapes(),
                            contentPadding = PaddingValues(horizontal = 12.dp),
                        ) {
                            Icon(painterResource(Res.drawable.ic_add_photo_alternate), contentDescription = null, modifier = Modifier.size(18.dp))
                            Spacer(Modifier.size(6.dp))
                            Text(stringResource(Res.string.change_image), maxLines = 1)
                        }
                        OptionsDivider()
                        SelectedActionsRow(
                            includeComment = true,
                            readonly = picked?.readonly == true,
                            tooltipPosition = tipPos,
                            onComment = actions.onCommentSelected,
                            onCopy = actions.onCopySelected,
                            onCut = actions.onCutSelected,
                            onDelete = actions.onDeleteSelected,
                        )
                    }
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

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun FontSizeStepper(
    size: Float,
    onSize: (Float) -> Unit,
    tooltipPosition: TooltipPosition = TooltipPosition.Above,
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

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SelectedActionsRow(
    includeComment: Boolean,
    readonly: Boolean,
    tooltipPosition: TooltipPosition = TooltipPosition.Above,
    onComment: () -> Unit,
    onCopy: () -> Unit,
    onCut: () -> Unit,
    onDelete: () -> Unit,
) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        if (includeComment) {
            Tooltip(Res.string.comment, tooltipPosition) {
                IconButton(onClick = onComment, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_add_comment), contentDescription = stringResource(Res.string.comment))
                }
            }
        }
        Tooltip(Res.string.copy, tooltipPosition) {
            IconButton(onClick = onCopy, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_content_copy), contentDescription = stringResource(Res.string.copy))
            }
        }
        if (!readonly) {
            Tooltip(Res.string.cut, tooltipPosition) {
                IconButton(onClick = onCut, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_content_cut), contentDescription = stringResource(Res.string.cut))
                }
            }
            Tooltip(Res.string.delete, tooltipPosition) {
                IconButton(
                    onClick = onDelete,
                    shapes = IconButtonDefaults.shapes(),
                    colors = IconButtonDefaults.iconButtonColors(contentColor = MaterialTheme.colorScheme.error),
                ) {
                    Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.delete))
                }
            }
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
