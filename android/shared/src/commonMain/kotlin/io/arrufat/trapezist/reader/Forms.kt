package io.arrufat.trapezist.reader

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import io.arrufat.trapezist.Tooltip
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.ChoiceOption
import io.arrufat.trapezist.core.FieldKind
import io.arrufat.trapezist.core.FieldProps
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

internal val FieldKind.icon: DrawableResource
    get() = when (this) {
        FieldKind.Text -> Res.drawable.ic_text_fields
        FieldKind.Checkbox -> Res.drawable.ic_check_box
        FieldKind.Radio -> Res.drawable.ic_radio_button_checked
        FieldKind.Dropdown -> Res.drawable.ic_arrow_drop_down_circle
        FieldKind.Signature -> Res.drawable.ic_signature
    }

internal val FieldKind.label: StringResource
    get() = when (this) {
        FieldKind.Text -> Res.string.field_kind_text
        FieldKind.Checkbox -> Res.string.field_kind_checkbox
        FieldKind.Radio -> Res.string.field_kind_radio
        FieldKind.Dropdown -> Res.string.field_kind_dropdown
        FieldKind.Signature -> Res.string.field_kind_signature
    }

/**
 * A form field at [point]: in reading mode, only fillable non-readonly widgets (text, checkbox,
 * radio, drop-down); with [includeAll] (in FormField tool), any widget on the page.
 */
internal fun fieldAt(annots: List<Annot>, point: PagePoint, includeAll: Boolean = false): Listed? {
    val annot = annots.lastOrNull {
        it.type == Annot.WIDGET &&
            (includeAll || (!it.readonly && it.widget in Fillable)) &&
            it.contains(point.x, point.y)
    } ?: return null
    return Listed(point.page, annot)
}

private val Fillable = setOf(Annot.WIDGET_TEXT, Annot.WIDGET_CHECKBOX, Annot.WIDGET_RADIO, Annot.WIDGET_CHOICE)
private val FieldDarkBackground = Color(0xFF2A2A30)
private val FieldLightBackground = Color(0xFFEFF4FF)

/** Taller than this, in points, a text field takes lines */
private const val OneLine = 30f

/**
 * Over a text [field]: its value to change, then [onDone] when the keyboard's done or it loses
 * focus
 */
@Composable
internal fun BoxScope.FieldEditor(field: Listed, placement: Placement, dark: Boolean, onDone: (String) -> Unit) {
    val annot = field.annot
    val density = LocalDensity.current
    val textState = rememberSaveable(field.page, annot.id, saver = TextFieldState.Saver) {
        val text = annot.contents.orEmpty()
        TextFieldState(text, TextRange(text.length))
    }
    val focus = remember { FocusRequester() }
    var focused by remember { mutableStateOf(false) }
    // On screen, turned with the page
    val area = placement.rect(annot.x0, annot.y0, annot.x1, annot.y1)
    val multiline = annot.y1 - annot.y0 > OneLine
    // The field's own size, else most of its height
    val fontPoints = if (annot.fontSize > 0) annot.fontSize else minOf(annot.y1 - annot.y0, OneLine) * 0.65f
    val color = if (dark) DarkInk else Color.Black
    with(density) {
        BasicTextField(
            state = textState,
            lineLimits = if (multiline) TextFieldLineLimits.MultiLine() else TextFieldLineLimits.SingleLine,
            textStyle = TextStyle(color = color, fontSize = (fontPoints * placement.scale).toSp()),
            cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
            keyboardOptions = KeyboardOptions(imeAction = if (multiline) ImeAction.Default else ImeAction.Done),
            onKeyboardAction = { onDone(textState.text.toString()) },
            modifier = Modifier
                .offset { IntOffset(area.left.roundToInt(), area.top.roundToInt()) }
                .size(area.width.toDp(), area.height.toDp())
                .background(if (dark) FieldDarkBackground else FieldLightBackground)
                .border(2.dp, MaterialTheme.colorScheme.primary)
                .padding(horizontal = 4.dp)
                .focusRequester(focus)
                .onFocusChanged {
                    if (focused && !it.isFocused) onDone(textState.text.toString())
                    focused = it.isFocused
                },
            decorator = { innerTextField ->
                Box(contentAlignment = if (multiline) Alignment.TopStart else Alignment.CenterStart) { innerTextField() }
            },
        )
    }
    LaunchedEffect(Unit) { focus.requestFocus() }
}

/** Scrolls [field] up to the top quarter of the screen if it's well below, where the keyboard won't cover it */
internal suspend fun revealField(list: LazyListState, rows: Rows, zoom: ZoomState, field: Listed) {
    if (zoom.paged) {
        panTo(zoom, rows, field.page, field.annot.x0, field.annot.x1, field.annot.y0)
        return
    }
    val placement = placementOf(rows, list, zoom, field.page) ?: return
    val top = placement.rect(field.annot.x0, field.annot.y0, field.annot.x1, field.annot.y1).top
    val target = list.layoutInfo.viewportSize.height / 4f
    if (top > target * 1.5f) list.animateScrollBy(top - target)
}

/** State for filling a Drop-Down (`WIDGET_CHOICE`) form field in Reading mode */
internal class ChoiceFilling(val field: Listed, val props: FieldProps)

/** Sheet letting the reader pick an option for a PDF Drop-Down form field */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ChoicePickerSheet(
    filling: ChoiceFilling,
    onSelect: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    val title = filling.props.tooltip.ifBlank { filling.props.name.ifBlank { stringResource(Res.string.field_choose_option) } }
    val options = filling.props.options
    val current = filling.props.value.ifBlank { filling.field.annot.contents.orEmpty() }
    ReaderSheet(title, onDismiss, Modifier.verticalScroll(rememberScrollState())) { close ->
        if (options.isEmpty()) {
            Text(
                stringResource(Res.string.field_no_options),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        } else {
            Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
                options.forEachIndexed { index, option ->
                    val chosen = option.exportValue == current || option.label == current
                    SegmentedListItem(
                        selected = chosen,
                        onClick = { close { onSelect(option.exportValue.ifEmpty { option.label }) } },
                        shapes = ListItemDefaults.segmentedShapes(index, options.size),
                        colors = ListItemDefaults.segmentedColors(),
                        content = { Text(option.label.ifEmpty { option.exportValue }) },
                        trailingContent = if (chosen) {
                            { Icon(painterResource(Res.drawable.ic_check), contentDescription = null) }
                        } else {
                            null
                        },
                    )
                }
            }
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            TextButton(onClick = { close(onDismiss) }, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
        }
    }
}

/** State for editing a form field's properties via [FieldPropertiesSheet] */
internal class FieldPropsEditing(val field: Listed, val props: FieldProps)

private class EditableChoiceEntry(label: String, val originalExport: String?) {
    var label by mutableStateOf(label)
}

/** Sheet editing a PDF form field's name, tooltip, flags, radio value, or drop-down entries */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun FieldPropertiesSheet(
    editing: FieldPropsEditing,
    onSave: (FieldProps) -> Unit,
    onDelete: () -> Unit,
    onDismiss: () -> Unit,
) {
    val widget = editing.field.annot.widget
    val isRadio = widget == Annot.WIDGET_RADIO
    val isText = widget == Annot.WIDGET_TEXT
    val isChoice = widget == Annot.WIDGET_CHOICE
    val isSigned = widget == Annot.WIDGET_SIGNED
    val key = "${editing.field.page}:${editing.field.annot.id}"

    var name by rememberSaveable(key) { mutableStateOf(editing.props.name) }
    var tooltip by rememberSaveable(key) { mutableStateOf(editing.props.tooltip) }
    var required by rememberSaveable(key) { mutableStateOf(editing.props.required) }
    var readOnly by rememberSaveable(key) { mutableStateOf(editing.props.readOnly) }
    var multiline by rememberSaveable(key) { mutableStateOf(editing.props.multiline) }
    var radioValue by rememberSaveable(key) { mutableStateOf(editing.props.value) }
    val entries = remember(key) {
        mutableStateListOf<EditableChoiceEntry>().apply {
            for (opt in editing.props.options) {
                add(EditableChoiceEntry(opt.label, opt.exportValue.takeIf { it != opt.label }))
            }
        }
    }

    val canApply = name.trim().isNotEmpty() && (!isRadio || radioValue.trim().isNotEmpty())
    ReaderSheet(stringResource(Res.string.field_properties), onDismiss, Modifier.imePadding().verticalScroll(rememberScrollState())) { close ->
        OutlinedTextField(
            value = name,
            onValueChange = { name = it },
            label = { Text(stringResource(if (isRadio) Res.string.field_group_name else Res.string.field_name)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = tooltip,
            onValueChange = { tooltip = it },
            label = { Text(stringResource(Res.string.field_tooltip)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        if (isRadio) {
            OutlinedTextField(
                value = radioValue,
                onValueChange = { radioValue = it },
                label = { Text(stringResource(Res.string.field_radio_value)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        }
        FieldSwitchRow(
            title = stringResource(Res.string.field_required),
            detail = stringResource(Res.string.field_required_detail),
            checked = required,
            onCheckedChange = { required = it },
        )
        FieldSwitchRow(
            title = stringResource(Res.string.field_read_only),
            detail = stringResource(Res.string.field_read_only_detail),
            checked = readOnly,
            onCheckedChange = { readOnly = it },
        )
        if (isText) {
            FieldSwitchRow(
                title = stringResource(Res.string.field_multiline),
                detail = stringResource(Res.string.field_multiline_detail),
                checked = multiline,
                onCheckedChange = { multiline = it },
            )
        }
        if (isChoice) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Text(
                    stringResource(Res.string.field_entries),
                    style = MaterialTheme.typography.titleSmall,
                    color = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.weight(1f),
                )
                Tooltip(Res.string.field_add_entry) {
                    FilledTonalIconButton(
                        onClick = { entries.add(EditableChoiceEntry("", null)) },
                        shapes = IconButtonDefaults.shapes(),
                    ) {
                        Icon(painterResource(Res.drawable.ic_add), contentDescription = stringResource(Res.string.field_add_entry))
                    }
                }
            }
            entries.forEachIndexed { index, entry ->
                Row(
                    Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    OutlinedTextField(
                        value = entry.label,
                        onValueChange = { entry.label = it },
                        placeholder = { Text(stringResource(Res.string.field_entry)) },
                        singleLine = true,
                        modifier = Modifier.weight(1f),
                    )
                    Tooltip(Res.string.field_remove_entry) {
                        IconButton(
                            onClick = { entries.removeAt(index) },
                            shapes = IconButtonDefaults.shapes(),
                            colors = IconButtonDefaults.iconButtonColors(contentColor = MaterialTheme.colorScheme.error),
                        ) {
                            Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.field_remove_entry))
                        }
                    }
                }
            }
        }
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (!isSigned) {
                TextButton(
                    onClick = { close(onDelete) },
                    shapes = ButtonDefaults.shapes(),
                    colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                ) { Text(stringResource(Res.string.delete)) }
            }
            Spacer(Modifier.weight(1f))
            TextButton(onClick = { close(onDismiss) }, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
            Button(
                enabled = canApply,
                shapes = ButtonDefaults.shapes(),
                onClick = {
                    val options = if (isChoice) {
                        entries.mapNotNull { e ->
                            val lbl = e.label.trim()
                            if (lbl.isEmpty()) null else ChoiceOption(lbl, e.originalExport ?: lbl)
                        }
                    } else {
                        emptyList()
                    }
                    close {
                        onSave(
                            FieldProps(
                                name = name.trim(),
                                tooltip = tooltip.trim(),
                                readOnly = readOnly,
                                required = required,
                                multiline = if (isText) multiline else false,
                                value = if (isRadio) radioValue.trim() else editing.props.value,
                                options = options,
                            ),
                        )
                    }
                },
            ) { Text(stringResource(Res.string.apply)) }
        }
    }
}

@Composable
private fun FieldSwitchRow(title: String, detail: String, checked: Boolean, onCheckedChange: (Boolean) -> Unit) {
    Row(
        Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyLarge)
            Text(detail, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
}
