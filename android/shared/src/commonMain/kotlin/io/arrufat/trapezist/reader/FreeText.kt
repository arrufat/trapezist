package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberSliderState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.data.PenColors
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.stringResource

/** Sizes text can be written in, in points (matching GTK 6–300 pt) */
internal const val MinFreeTextSize = 6f
internal const val MaxFreeTextSize = 300f
internal val FreeTextSizes = MinFreeTextSize..72f

/** Bigger steps at bigger sizes, matching GTK `Bar.zig:updateFontSizeStep` */
internal fun stepFontSize(current: Float, direction: Int): Float {
    val step = when {
        current < 24f -> 1f
        current < 48f -> 2f
        current < 96f -> 4f
        else -> 12f
    }
    return (current + direction * step).roundToInt().toFloat().coerceIn(MinFreeTextSize, MaxFreeTextSize)
}

/**
 * Text written on a page, or to write: [id] 0 for new text, its box's corner at ([x], [y]) in
 * points
 */
internal class Writing(
    val page: Int,
    val id: Int,
    val x: Float,
    val y: Float,
    val text: String,
    val font: TextFont,
    val size: Float,
    val color: Int,
    val editable: Boolean = true,
)

internal fun Annot.writing(page: Int) = Writing(
    page, id, x0, y0, contents.orEmpty(), textFont,
    fontSize.takeIf { it > 0 } ?: 12f, color ?: PenColors[0], editable = !readonly,
)

internal val TextFont.label: StringResource
    get() = when (this) {
        TextFont.Sans -> Res.string.font_sans
        TextFont.Serif -> Res.string.font_serif
        TextFont.Mono -> Res.string.font_mono
    }

internal val TextFontChoices = listOf(
    Choice(TextFont.Sans, Res.string.font_sans, Res.string.font_sans),
    Choice(TextFont.Serif, Res.string.font_serif, Res.string.font_serif),
    Choice(TextFont.Mono, Res.string.font_mono, Res.string.font_mono),
)

internal fun TextFont.family() = when (this) {
    TextFont.Sans -> FontFamily.SansSerif
    TextFont.Serif -> FontFamily.Serif
    TextFont.Mono -> FontFamily.Monospace
}

/**
 * Writing text on the page, or changing it: in the font, size and color it'll show in.
 * [onSave] gets the text and its style; blank text written before deletes it.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun TextSheet(
    writing: Writing,
    onSave: (text: String, font: TextFont, size: Float, color: Int) -> Unit,
    onDelete: () -> Unit,
    onDismiss: () -> Unit,
) {
    val key = "${writing.page}:${writing.id}"
    var text by rememberSaveable(key) { mutableStateOf(writing.text) }
    var font by rememberSaveable(key) { mutableStateOf(writing.font) }
    var size by rememberSaveable(key) { mutableFloatStateOf(writing.size.coerceIn(MinFreeTextSize, MaxFreeTextSize)) }
    var color by rememberSaveable(key) { mutableIntStateOf(writing.color) }
    val focus = remember { FocusRequester() }
    val title = stringResource(if (writing.id == 0) Res.string.new_text else Res.string.text_box)
    ReaderSheet(title, onDismiss, Modifier.imePadding().verticalScroll(rememberScrollState())) { close ->
        OutlinedTextField(
            value = text,
            onValueChange = { text = it },
            readOnly = !writing.editable,
            textStyle = MaterialTheme.typography.bodyLarge.copy(fontFamily = font.family(), color = Color(color)),
            minLines = 2,
            maxLines = 8,
            modifier = Modifier.fillMaxWidth().focusRequester(focus),
        )
        if (writing.editable) {
            ConnectedChoices(TextFontChoices, font) { font = it }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(16.dp)) {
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
                        size = rounded
                    },
                    modifier = Modifier.weight(1f),
                )
            }
            ColorChoices(PenColors, color) { color = it }
        }
        val changed = text != writing.text || font != writing.font || size != writing.size || color != writing.color
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (writing.id != 0 && writing.editable) {
                TextButton(
                    onClick = { close(onDelete) },
                    shapes = ButtonDefaults.shapes(),
                    colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                ) { Text(stringResource(Res.string.delete)) }
            }
            Spacer(Modifier.weight(1f))
            TextButton(onClick = { close(onDismiss) }, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(if (writing.editable) Res.string.cancel else Res.string.close))
            }
            if (writing.editable) {
                Button(
                    onClick = { close { onSave(text.trimEnd(), font, size, color) } },
                    enabled = changed && (text.isNotBlank() || writing.id != 0),
                    shapes = ButtonDefaults.shapes(),
                ) { Text(stringResource(Res.string.save)) }
            }
        }
    }
    LaunchedEffect(Unit) { if (writing.editable && writing.text.isEmpty()) focus.requestFocus() }
}
