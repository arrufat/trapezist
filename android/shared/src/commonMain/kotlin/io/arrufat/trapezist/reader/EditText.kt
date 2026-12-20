package io.arrufat.trapezist.reader

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberSliderState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.ParagraphStyle
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextMeasurer
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.OffsetMapping
import androidx.compose.ui.text.rememberTextMeasurer
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.text.input.TransformedText
import androidx.compose.ui.text.input.VisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextIndent
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.layout.IntrinsicMeasurable
import androidx.compose.ui.layout.IntrinsicMeasureScope
import androidx.compose.ui.layout.Measurable
import androidx.compose.ui.layout.MeasureResult
import androidx.compose.ui.layout.MeasureScope
import androidx.compose.ui.node.LayoutModifierNode
import androidx.compose.ui.node.ModifierNodeElement
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.em
import androidx.compose.ui.unit.sp
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.core.InstalledFont
import io.arrufat.trapezist.core.DocumentFamily
import io.arrufat.trapezist.core.ListKind
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextBlock
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.core.TextWrap
import io.arrufat.trapezist.core.WholeFont
import io.arrufat.trapezist.data.MarkupColors
import io.arrufat.trapezist.data.PenColors
import io.arrufat.trapezist.resources.*
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.TimeMark
import kotlin.time.TimeSource
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** State for editing existing PDF page text via `Document.replaceText` */
internal class EditingText(val page: Int, val block: TextBlock)

/** A retype of [editing]'s text, waiting to add [font] whole if not null */
internal data class PendingRetype(
    val editing: EditingText,
    val text: String,
    val styles: List<StyleRun>?,
    val alignment: TextWrap.Alignment?,
    val spacing: Float?,
    val font: WholeFont? = null,
)

/** Asks before retyped text adds [font] to the document whole, as it can't be reduced to the letters used */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AddWholeFontDialog(font: WholeFont, onAdd: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(Res.string.add_whole_font_title)) },
        text = { Text(stringResource(Res.string.add_whole_font_body, font.family, byteSize(font.bytes))) },
        confirmButton = { Button(onClick = onAdd, shapes = ButtonDefaults.shapes()) { Text(stringResource(Res.string.add_font)) } },
        dismissButton = { TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) { Text(stringResource(Res.string.cancel)) } },
    )
}

/** Line spacings offered, in ems, besides the text's own */
internal val LineSpacings = listOf(1f, 1.15f, 1.5f, 2f)

/** [spacing] as "1.0", "1.15" */
internal fun spacingLabel(spacing: Float): String {
    val hundredths = (spacing * 100).roundToInt()
    val frac = hundredths % 100
    val decimals = when {
        frac % 10 == 0 -> "${frac / 10}"
        else -> frac.toString().padStart(2, '0')
    }
    return "${hundredths / 100}.$decimals"
}

/** Installed families read so far, by path: null where they couldn't be */
private val loadedFonts = mutableMapOf<String, FontFamily?>()

/**
 * Sheet editing an existing line or paragraph of PDF page text (Tool.EditText): the selected
 * words, or the text typed next, restyled; family, size and colour for all when nothing is
 * selected; the paragraphs aligned, spaced and listed. [onSave] gets the text, its style runs
 * (null unless restyled), and the alignment and spacing if changed.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class, ExperimentalLayoutApi::class)
@Composable
internal fun EditTextSheet(
    editing: EditingText,
    fonts: List<InstalledFont>,
    documentFaces: DocumentFaces?,
    onSave: (text: String, styles: List<StyleRun>?, alignment: TextWrap.Alignment?, spacing: Float?) -> Unit,
    onDismiss: () -> Unit,
) {
    val block = editing.block
    val key = "${editing.page}:${block.x0}:${block.y0}"
    val initial = remember(key) { RichText(block.text, block.looks()) }
    val fallback = remember(key) { Look(block.family, null, block.fontSize, block.color, block.bold, block.italic) }
    var rich by remember(key) { mutableStateOf(initial) }
    var field by remember(key) { mutableStateOf(TextFieldValue(block.text, TextRange(block.text.length))) }
    // How text typed next looks, when set with nothing selected
    var typing by remember(key) { mutableStateOf<Look?>(null) }
    var touched by remember(key) { mutableStateOf(false) }
    val initialAlignment = block.wrap?.alignment ?: TextWrap.Alignment.Left
    var alignment by remember(key) { mutableStateOf(initialAlignment) }
    var spacing by remember(key) { mutableFloatStateOf(block.spacing) }
    val focus = remember { FocusRequester() }
    val styled = !block.recognized

    // The field drops its selection as a button or menu takes the focus: what it was just before
    val dropped = remember(key) { DroppedSelection() }
    fun keepSelection() {
        dropped.take()?.let { kept ->
            rich = kept.rich
            typing = kept.typing
            field = field.copy(selection = TextRange(kept.rich.start, kept.rich.end))
        }
    }

    fun onField(value: TextFieldValue) {
        if (value.text == rich.text && value.selection.collapsed && !rich.collapsed) dropped.drop(rich, typing)
        val next = rich.edited(value.text, value.selection.min, value.selection.max, typing)
        if (value.text != rich.text && typing != null) touched = true
        if (value.text != rich.text || value.selection != field.selection) typing = null
        rich = next
        field = if (next.text == value.text && next.start == value.selection.min && next.end == value.selection.max) {
            value
        } else {
            TextFieldValue(next.text, TextRange(next.start, next.end))
        }
    }

    // Back to typing, the selection kept, after a button took the focus
    fun refocus() = runCatching { focus.requestFocus() }

    fun showing(next: RichText) {
        rich = next
        field = TextFieldValue(next.text, TextRange(next.start, next.end))
        refocus()
    }

    val shown = remember(rich, typing) { ShownStyle(rich, typing, fallback) }

    fun decorate(change: (Look) -> Look) {
        touched = true
        if (rich.collapsed) typing = change(shown.caret) else rich = rich.restyled(change)
        refocus()
    }

    // Family, size and colour: the selection's, or all text's
    fun restyle(refocusing: Boolean = true, change: (Look) -> Look) {
        touched = true
        rich = rich.restyled(change)
        typing = typing?.let(change)
        if (refocusing) refocus()
    }

    val toggleBold = { decorate { it.copy(bold = !shown.bold) } }
    val toggleItalic = { decorate { it.copy(italic = !shown.italic) } }
    val toggleUnderline = { decorate { it.copy(underline = !shown.underline) } }
    val toggleStrikethrough = { decorate { it.copy(strikethrough = !shown.strikethrough) } }

    // The document's families, and the faces the text shows in: the document's own programs,
    // else installed ones, read off the main thread
    LaunchedEffect(documentFaces) { documentFaces?.load() }
    val docFamilies = documentFaces?.families.orEmpty()
    val installed = remember(fonts) { fonts.associateBy { it.name.lowercase() } }
    var faces by remember { mutableStateOf(mapOf<String, FontFamily>()) }
    val names = remember(rich.looks) { rich.looks.mapNotNullTo(mutableSetOf()) { it.familyName } }
    LaunchedEffect(names, installed, docFamilies) {
        for (name in names) {
            if (name in faces) continue
            if (docFamilies.any { it.name == name }) documentFaces?.face(name)?.let {
                faces = faces + (name to it)
                continue
            }
            val path = installed[name.lowercase()]?.path ?: continue
            val face = if (path in loadedFonts) loadedFonts[path] else withContext(Dispatchers.Default) { fontFamilyFromFile(path) }
            loadedFonts[path] = face
            if (face != null) faces = faces + (name to face)
        }
    }

    val base = MaterialTheme.typography.bodyLarge
    val measurer = rememberTextMeasurer()
    val density = LocalDensity.current
    val transformation = if (!styled) VisualTransformation.None else remember(rich, alignment, spacing, faces, base, measurer, density) {
        RichPreview(rich, alignment, spacing, block.fontSize.takeIf { it > 0f } ?: 12f, base, faces, measurer, density)
    }

    ReaderSheet(stringResource(Res.string.edit_text_title), onDismiss, Modifier.imePadding().verticalScroll(rememberScrollState())) { close ->
        if (block.recognized) {
            Text(
                stringResource(Res.string.edit_text_recognized_hint),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        OutlinedTextField(
            value = field,
            onValueChange = ::onField,
            textStyle = base.copy(
                fontFamily = if (block.recognized) base.fontFamily else block.family.family(),
                color = if (block.recognized) MaterialTheme.colorScheme.onSurface else Color(block.color),
            ),
            visualTransformation = transformation,
            // The text shows in its page colour, so it sits on paper white, not the sheet's surface
            colors = if (block.recognized) OutlinedTextFieldDefaults.colors() else OutlinedTextFieldDefaults.colors(
                focusedContainerColor = Color.White,
                unfocusedContainerColor = Color.White,
                cursorColor = Color.Black,
            ),
            minLines = 2,
            maxLines = 8,
            modifier = Modifier
                .fillMaxWidth()
                .focusRequester(focus)
                .onFocusChanged { if (!it.isFocused) keepSelection() }
                .onPreviewKeyEvent { e ->
                    if (!styled || e.type != KeyEventType.KeyDown || !(e.isCtrlPressed || e.isMetaPressed)) return@onPreviewKeyEvent false
                    when {
                        e.key == Key.B && !e.isShiftPressed -> toggleBold()
                        e.key == Key.I && !e.isShiftPressed -> toggleItalic()
                        e.key == Key.U && !e.isShiftPressed -> toggleUnderline()
                        e.key == Key.X && e.isShiftPressed -> toggleStrikethrough()
                        else -> return@onPreviewKeyEvent false
                    }
                    true
                },
        )
        if (styled) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                ToggleGroup(
                    listOf(
                        Toggle(Res.string.bold, Res.drawable.ic_format_bold, shown.bold, toggleBold),
                        Toggle(Res.string.italic, Res.drawable.ic_format_italic, shown.italic, toggleItalic),
                        Toggle(Res.string.underline, Res.drawable.ic_format_underlined, shown.underline, toggleUnderline),
                        Toggle(Res.string.strikethrough, Res.drawable.ic_format_strikethrough, shown.strikethrough, toggleStrikethrough),
                    ),
                )
                HighlightButton(shown.highlight) { color -> decorate { it.copy(highlight = color) } }
                ToggleGroup(
                    listOf(
                        Toggle(Res.string.bulleted_list, Res.drawable.ic_format_list_bulleted, shown.bulleted) {
                            showing(rich.toggledList(ListKind.Bulleted))
                        },
                        Toggle(Res.string.numbered_list, Res.drawable.ic_format_list_numbered, shown.numbered) {
                            showing(rich.toggledList(ListKind.Numbered))
                        },
                    ),
                )
                ToggleGroup(
                    TextWrap.Alignment.entries.map { a ->
                        Toggle(a.label, a.icon, a == alignment) {
                            alignment = a
                            refocus()
                        }
                    },
                )
                SpacingButton(spacing, block.spacing) {
                    spacing = it
                    refocus()
                }
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FontFamilyButtons(shown.standardFamily) { f ->
                    restyle { it.withFamily(f) }
                }
                // The text's own families the document's don't name: fonts it can't set text in
                val own = remember(key, docFamilies) {
                    val known = docFamilies.mapTo(mutableSetOf()) { it.name.lowercase() }
                    initial.looks.mapNotNull { l -> l.familyName?.let { it to l.family } }
                        .distinctBy { it.first }
                        .filter { it.first.lowercase() !in known }
                }
                val label = shown.familyName ?: shown.family?.let { stringResource(it.label) } ?: stringResource(Res.string.font)
                FontMenu(
                    label,
                    docFamilies,
                    own,
                    fonts,
                    Modifier.weight(1f),
                    onDocumentFamily = { f -> restyle { it.withDocumentFamily(f) } },
                ) { name, family -> restyle { it.withFamilyName(name, family) } }
            }
            val size = shown.size
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(
                    stringResource(Res.string.points, size.roundToInt()),
                    style = MaterialTheme.typography.labelLarge,
                    modifier = Modifier.fillMaxWidth(0.18f),
                )
                val sizeSlider = rememberSliderState(size.coerceIn(FreeTextSizes), 0, FreeTextSizes)
                LaunchedEffect(size) {
                    val clamped = size.coerceIn(FreeTextSizes)
                    if (sizeSlider.value != clamped) sizeSlider.value = clamped
                }
                Slider(
                    state = sizeSlider,
                    onValueChange = {
                        val rounded = it.roundToInt().toFloat()
                        sizeSlider.value = rounded
                        restyle(refocusing = false) { look -> look.withSize(rounded) }
                    },
                    modifier = Modifier.weight(1f),
                )
            }
            ColorChoices(PenColors, shown.color ?: 0) { c -> restyle { it.withColor(c) } }
        }
        val restyled = styled && touched
        val looksChanged = remember(rich.looks) { rich.looks != initial.looks }
        val newAlignment = alignment.takeIf { styled && it != initialAlignment }
        val newSpacing = spacing.takeIf { styled && it != block.spacing }
        val changed = rich.text != block.text || (restyled && looksChanged) || newAlignment != null || newSpacing != null
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Spacer(Modifier.weight(1f))
            TextButton(onClick = { close(onDismiss) }, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
            Button(
                enabled = changed,
                shapes = ButtonDefaults.shapes(),
                onClick = {
                    close {
                        onSave(rich.text, if (restyled) rich.runs() else null, newAlignment, newSpacing)
                    }
                },
            ) { Text(stringResource(Res.string.apply)) }
        }
    }
    LaunchedEffect(Unit) { focus.requestFocus() }
}

/**
 * What the sheet's buttons show for [rich] and the [typing] look: weight, slant, decoration and
 * highlight the selection's, else the caret's for typing on; family, size and colour the
 * selection's, else all text's; lists the touched paragraphs'
 */
private class ShownStyle(rich: RichText, typing: Look?, fallback: Look) {
    val caret = typing ?: rich.selectedLooks().firstOrNull() ?: fallback
    private val selected = if (rich.collapsed) listOf(caret) else rich.selectedLooks()
    private val targets = rich.targetLooks().ifEmpty { listOf(typing ?: fallback) }

    val bold = selected.all { it.bold }
    val italic = selected.all { it.italic }
    val underline = selected.all { it.underline }
    val strikethrough = selected.all { it.strikethrough }
    val highlight = common(selected) { it.highlight }
    val bulleted = rich.isList(ListKind.Bulleted)
    val numbered = rich.isList(ListKind.Numbered)

    /** The standard family, unless a named one was chosen */
    val standardFamily = common(targets) { l -> l.family.takeIf { l.familyName == null || !l.familyChanged } }
    val familyName = common(targets) { it.familyName }
    val family = common(targets) { it.family }
    val size = targets.first().size
    val color = common(targets) { it.color }

    /** What all [looks] have in common by [of], null if they differ */
    private inline fun <T> common(looks: List<Look>, of: (Look) -> T): T? {
        val first = of(looks.first())
        return first.takeIf { looks.all { of(it) == first } }
    }
}

/**
 * A selection the field collapsed: kept for a moment, as the field collapses it right before it
 * reports losing the focus, to be taken back then
 */
private class DroppedSelection {
    class Kept(val rich: RichText, val typing: Look?, val at: TimeMark)

    private var kept: Kept? = null

    fun drop(rich: RichText, typing: Look?) {
        kept = Kept(rich, typing, TimeSource.Monotonic.markNow())
    }

    fun take(): Kept? = kept?.takeIf { it.at.elapsedNow() < 500.milliseconds }.also { kept = null }
}

/**
 * The edited text as it will look: each character's family, weight, slant, decoration, colour,
 * highlight and size (from the field's [style] at the text's [refSize]), and its paragraphs'
 * alignment, spacing and list items' hanging indent: where the item's text starts after its
 * marker, measured by [measurer] as the core places it
 */
private class RichPreview(
    val rich: RichText,
    val alignment: TextWrap.Alignment,
    val spacing: Float,
    val refSize: Float,
    val style: TextStyle,
    val faces: Map<String, FontFamily>,
    val measurer: TextMeasurer,
    val density: Density,
) : VisualTransformation {
    override fun filter(text: AnnotatedString): TransformedText {
        if (text.text != rich.text) return TransformedText(text, OffsetMapping.Identity)
        val spans = AnnotatedString.Builder(text.text)
        val looks = rich.looks
        var i = 0
        while (i < looks.size) {
            val look = looks[i]
            var j = i
            while (j < looks.size && looks[j] == look) j++
            spans.addStyle(spanStyle(look), i, j)
            i = j
        }
        val spanned = spans.toAnnotatedString()
        val styled = AnnotatedString.Builder(spanned)
        if (text.isNotEmpty()) {
            for (p in paragraphs(text.text)) {
                val marker = listMarker(text.text, p.first, p.last + 1)?.length ?: 0
                styled.addStyle(
                    ParagraphStyle(
                        textAlign = alignment.textAlign,
                        lineHeight = spacing.em,
                        textIndent = if (marker > 0) TextIndent(0.sp, markerWidth(spanned, p.first, marker)) else null,
                    ),
                    p.first,
                    minOf(p.last + 2, text.length),
                )
            }
        }
        return TransformedText(styled.toAnnotatedString(), OffsetMapping.Identity)
    }

    /** How far the text after the [length] long marker starting at [start] of [text] starts */
    private fun markerWidth(text: AnnotatedString, start: Int, length: Int): TextUnit {
        val layout = measurer.measure(text.subSequence(start, start + length), style, softWrap = false, density = density)
        return with(density) { layout.getHorizontalPosition(length, usePrimaryDirection = true).toSp() }
    }

    private fun spanStyle(look: Look) = SpanStyle(
        color = Color(look.color),
        fontSize = (style.fontSize.value * look.size / refSize).coerceIn(8f, 48f).sp,
        fontWeight = if (look.bold) FontWeight.Bold else FontWeight.Normal,
        fontStyle = if (look.italic) FontStyle.Italic else FontStyle.Normal,
        fontFamily = look.familyName?.let(faces::get) ?: (look.family ?: TextFont.Sans).family(),
        textDecoration = TextDecoration.combine(
            listOfNotNull(
                TextDecoration.Underline.takeIf { look.underline },
                TextDecoration.LineThrough.takeIf { look.strikethrough },
            ),
        ),
        background = look.highlight?.let(::Color) ?: Color.Unspecified,
    )

    override fun equals(other: Any?) = other is RichPreview && other.rich == rich && other.alignment == alignment &&
        other.spacing == spacing && other.refSize == refSize && other.style == style && other.faces == faces &&
        other.measurer == measurer && other.density == density

    override fun hashCode() = rich.hashCode()
}

private val TextWrap.Alignment.textAlign
    get() = when (this) {
        TextWrap.Alignment.Left -> TextAlign.Left
        TextWrap.Alignment.Center -> TextAlign.Center
        TextWrap.Alignment.Right -> TextAlign.Right
        TextWrap.Alignment.Justify -> TextAlign.Justify
    }

private val TextWrap.Alignment.label
    get() = when (this) {
        TextWrap.Alignment.Left -> Res.string.align_left
        TextWrap.Alignment.Center -> Res.string.align_center
        TextWrap.Alignment.Right -> Res.string.align_right
        TextWrap.Alignment.Justify -> Res.string.justify
    }

private val TextWrap.Alignment.icon
    get() = when (this) {
        TextWrap.Alignment.Left -> Res.drawable.ic_format_align_left
        TextWrap.Alignment.Center -> Res.drawable.ic_format_align_center
        TextWrap.Alignment.Right -> Res.drawable.ic_format_align_right
        TextWrap.Alignment.Justify -> Res.drawable.ic_format_align_justify
    }

/** The highlight colour, [color] null for none, its swatch under the button; [onColor] gets a new one */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun HighlightButton(color: Int?, onColor: (Int?) -> Unit) {
    var open by remember { mutableStateOf(false) }
    Box {
        Tooltip(Res.string.highlight, enabled = !open) {
            IconButton(onClick = { open = true }, shapes = IconButtonDefaults.shapes()) {
                Box(contentAlignment = Alignment.BottomCenter) {
                    Icon(painterResource(Res.drawable.ic_ink_highlighter), contentDescription = stringResource(Res.string.highlight))
                    if (color != null) {
                        Box(Modifier.offset(y = 4.dp).size(20.dp, 4.dp).background(Color(color), RoundedCornerShape(2.dp)))
                    }
                }
            }
        }
        DropdownMenu(open, onDismissRequest = { open = false }) {
            Box(Modifier.padding(horizontal = 8.dp)) {
                ColorChoices(MarkupColors, color ?: 0) {
                    open = false
                    onColor(it)
                }
            }
            DropdownMenuItem(
                text = { Text(stringResource(Res.string.no_highlight)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_format_color_reset), contentDescription = null) },
                onClick = {
                    open = false
                    onColor(null)
                },
            )
        }
    }
}

/** Line spacing in ems: the presets and the text's [own], [spacing] checked */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SpacingButton(spacing: Float, own: Float, onSpacing: (Float) -> Unit) {
    var open by remember { mutableStateOf(false) }
    val choices = (LineSpacings + own).distinctBy { spacingLabel(it) }.sorted()
    Box {
        Tooltip(Res.string.line_spacing, enabled = !open) {
            TextButton(onClick = { open = true }, shapes = ButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_format_line_spacing), contentDescription = stringResource(Res.string.line_spacing))
                Spacer(Modifier.size(6.dp))
                Text(spacingLabel(spacing))
            }
        }
        DropdownMenu(open, onDismissRequest = { open = false }) {
            for (choice in choices) {
                DropdownMenuItem(
                    text = { Text(spacingLabel(choice)) },
                    trailingIcon = if (abs(choice - spacing) < 0.005f) {
                        { Icon(painterResource(Res.drawable.ic_check), contentDescription = null) }
                    } else {
                        null
                    },
                    onClick = {
                        open = false
                        onSpacing(choice)
                    },
                )
            }
        }
    }
}

/**
 * A family by name, [label] the chosen one's: the text's [own] families (with their closest
 * standard one) first, then the [installed] ones, searched by name
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class, ExperimentalFoundationApi::class)
@Composable
private fun FontMenu(
    label: String,
    document: List<DocumentFamily>,
    own: List<Pair<String, TextFont?>>,
    installed: List<InstalledFont>,
    modifier: Modifier = Modifier,
    onDocumentFamily: (DocumentFamily) -> Unit,
    onFamily: (name: String, family: TextFont?) -> Unit,
) {
    var open by remember { mutableStateOf(false) }
    var query by remember { mutableStateOf("") }
    Box(modifier) {
        Tooltip(Res.string.font, enabled = !open) {
            OutlinedButton(
                onClick = { open = true },
                shapes = ButtonDefaults.shapes(),
                contentPadding = PaddingValues(start = 16.dp, end = 8.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(label, maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f))
                Icon(painterResource(Res.drawable.ic_arrow_drop_down), contentDescription = null)
            }
        }
        DropdownMenu(
            open,
            onDismissRequest = {
                open = false
                query = ""
            },
            modifier = Modifier.heightIn(max = 420.dp),
        ) {
            OutlinedTextField(
                value = query,
                onValueChange = { query = it },
                placeholder = { Text(stringResource(Res.string.search_fonts)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_search), contentDescription = null) },
                singleLine = true,
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp).fillMaxWidth(),
            )
            val q = query.trim()
            val documentShown = remember(q, document) { document.filter { it.name.contains(q, ignoreCase = true) } }
            val ownShown = remember(q, own) { own.filter { it.first.contains(q, ignoreCase = true) } }
            val installedShown = remember(q, document, own, installed) {
                val shown = (document.map { it.name } + own.map { it.first }).mapTo(mutableSetOf()) { it.lowercase() }
                installed.filter { it.name.lowercase() !in shown && it.name.contains(q, ignoreCase = true) }
            }
            fun close() {
                open = false
                query = ""
            }
            fun pick(name: String, family: TextFont?) {
                close()
                onFamily(name, family)
            }
            // Lazy, as there may be thousands installed
            LazyColumn(Modifier.lazyInMenu(280.dp, 340.dp).fillMaxWidth().heightIn(max = 340.dp)) {
                if (documentShown.isNotEmpty()) {
                    item { MenuHeader(Res.string.fonts_in_document) }
                    items(documentShown) { f ->
                        DropdownMenuItem(
                            text = { Text(f.name) },
                            onClick = {
                                close()
                                onDocumentFamily(f)
                            },
                        )
                    }
                }
                if (ownShown.isNotEmpty()) {
                    item { MenuHeader(Res.string.fonts_in_text) }
                    items(ownShown) { (name, family) -> DropdownMenuItem(text = { Text(name) }, onClick = { pick(name, family) }) }
                }
                if (installedShown.isNotEmpty()) {
                    item { MenuHeader(Res.string.fonts_installed) }
                    items(installedShown) { font -> DropdownMenuItem(text = { Text(font.name) }, onClick = { pick(font.name, null) }) }
                }
            }
        }
    }
}

/**
 * Answers a menu, which asks its items' intrinsic sizes to take the widest's width, for a lazy
 * list, which can't: [width] wide (DropdownMenuItem's widest), [height] tall
 */
private fun Modifier.lazyInMenu(width: Dp, height: Dp) = this then LazyInMenuElement(width, height)

private data class LazyInMenuElement(val width: Dp, val height: Dp) : ModifierNodeElement<LazyInMenuNode>() {
    override fun create() = LazyInMenuNode(width, height)

    override fun update(node: LazyInMenuNode) {
        node.width = width
        node.height = height
    }
}

private class LazyInMenuNode(var width: Dp, var height: Dp) : Modifier.Node(), LayoutModifierNode {
    override fun MeasureScope.measure(measurable: Measurable, constraints: Constraints): MeasureResult {
        val placeable = measurable.measure(constraints)
        return layout(placeable.width, placeable.height) { placeable.place(0, 0) }
    }

    override fun IntrinsicMeasureScope.minIntrinsicWidth(measurable: IntrinsicMeasurable, height: Int) = width.roundToPx()
    override fun IntrinsicMeasureScope.maxIntrinsicWidth(measurable: IntrinsicMeasurable, height: Int) = width.roundToPx()
    override fun IntrinsicMeasureScope.minIntrinsicHeight(measurable: IntrinsicMeasurable, width: Int) = height.roundToPx()
    override fun IntrinsicMeasureScope.maxIntrinsicHeight(measurable: IntrinsicMeasurable, width: Int) = height.roundToPx()
}

@Composable
private fun MenuHeader(text: StringResource) {
    Text(
        stringResource(text),
        style = MaterialTheme.typography.labelMedium,
        color = MaterialTheme.colorScheme.primary,
        modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
    )
}
