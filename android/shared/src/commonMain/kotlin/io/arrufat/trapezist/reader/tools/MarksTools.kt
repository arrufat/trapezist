package io.arrufat.trapezist.reader.tools

import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.MarkPlacement
import io.arrufat.trapezist.core.NumberStyle
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.core.TextMark
import io.arrufat.trapezist.data.AnnotColors
import io.arrufat.trapezist.reader.ColorChoices
import io.arrufat.trapezist.reader.PointsPerMm
import io.arrufat.trapezist.reader.Section
import io.arrufat.trapezist.reader.ToolId
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.reader.ToolRun
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import kotlinx.coroutines.launch
import kotlinx.io.IOException
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.stringResource

/** Watermark / Bates swatch palette: neutral gray first, then black + markup colors */
private val MarkColors = listOf(0xFF808080.toInt()) + AnnotColors

private val NumberStyles = listOf(
    NumberStyle.Decimal to Res.string.numbering_style_decimal,
    NumberStyle.RomanLower to Res.string.numbering_style_roman_lower,
    NumberStyle.RomanUpper to Res.string.numbering_style_roman_upper,
    NumberStyle.LettersLower to Res.string.numbering_style_letters_lower,
    NumberStyle.LettersUpper to Res.string.numbering_style_letters_upper,
    NumberStyle.None to Res.string.numbering_style_none,
)

private val WatermarkPlacements = listOf(
    MarkPlacement.Diagonal to Res.string.mark_pos_diagonal,
    MarkPlacement.Center to Res.string.mark_pos_center,
    MarkPlacement.TopLeft to Res.string.mark_pos_top_left,
    MarkPlacement.TopCenter to Res.string.mark_pos_top_center,
    MarkPlacement.TopRight to Res.string.mark_pos_top_right,
    MarkPlacement.BottomLeft to Res.string.mark_pos_bottom_left,
    MarkPlacement.BottomCenter to Res.string.mark_pos_bottom_center,
    MarkPlacement.BottomRight to Res.string.mark_pos_bottom_right,
)

/** Bates numbers go in page margins (matching GTK `watermarks.zig` `margin_places = 2`) */
private val BatesPlacements = WatermarkPlacements.drop(2)

/** Formats a sample page label for live preview in Number Pages */
fun formatPageNumberSample(style: NumberStyle, prefix: String, start: Int): String {
    fun one(n: Int): String = when (style) {
        NumberStyle.Decimal -> "$prefix$n"
        NumberStyle.RomanUpper -> "$prefix${toRoman(n)}"
        NumberStyle.RomanLower -> "$prefix${toRoman(n).lowercase()}"
        NumberStyle.LettersUpper -> "$prefix${toLetters(n)}"
        NumberStyle.LettersLower -> "$prefix${toLetters(n).lowercase()}"
        NumberStyle.None -> prefix.ifEmpty { "—" }
    }
    return if (style == NumberStyle.None) one(start) else "${one(start)}, ${one(start + 1)}, ${one(start + 2)}"
}

private fun toRoman(n: Int): String {
    if (n <= 0) return ""
    var rem = n.coerceAtMost(3999)
    val table = listOf(
        1000 to "M", 900 to "CM", 500 to "D", 400 to "CD",
        100 to "C", 90 to "XC", 50 to "L", 40 to "XL",
        10 to "X", 9 to "IX", 5 to "V", 4 to "IV", 1 to "I",
    )
    val sb = StringBuilder()
    for ((v, sym) in table) {
        while (rem >= v) {
            sb.append(sym)
            rem -= v
        }
    }
    return sb.toString()
}

private fun toLetters(n: Int): String {
    if (n <= 0) return ""
    val letter = ('A' + ((n - 1) % 26))
    val count = ((n - 1) / 26) + 1
    return letter.toString().repeat(count.coerceAtMost(8))
}

/** Formats a live Bates number sample (e.g. `EX-000001`) */
fun formatBatesSample(prefix: String, start: Long, digits: Int): String {
    val safeStart = start.coerceAtLeast(0L)
    val padded = safeStart.toString().padStart(digits.coerceIn(1, 12), '0')
    return "$prefix$padded"
}

/** Number Pages tool matching GTK `numbering.zig` (in-place edit with one undo step) */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun NumberPagesToolView(
    document: Document,
    currentPage: Int,
    onApply: suspend (page: Int, style: NumberStyle, prefix: String, start: Int) -> Unit,
    onRemove: suspend (page: Int) -> Unit,
    onDone: () -> Unit,
    onBack: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val pageCount = maxOf(1, document.pageCount)
    var targetPage by remember(document) { mutableIntStateOf(currentPage.coerceIn(0, pageCount - 1)) }
    var style by remember { mutableStateOf(NumberStyle.Decimal) }
    var prefix by remember { mutableStateOf("") }
    var startText by remember { mutableStateOf((targetPage + 1).toString()) }
    var startsHere by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(document, targetPage) {
        try {
            val current = document.pageNumbering(targetPage)
            if (current != null) {
                startsHere = current.firstPage == targetPage
                style = current.style
                prefix = current.prefix
                val computed = (current.start + (targetPage - current.firstPage)).coerceAtLeast(1)
                startText = computed.toString()
            } else {
                startsHere = false
                style = NumberStyle.Decimal
                prefix = ""
                startText = (targetPage + 1).toString()
            }
        } catch (_: IOException) {
            startsHere = false
        }
    }

    val parsedStart = startText.trim().toIntOrNull()?.takeIf { it in 1..99999 }
    val valid = !busy && (style == NumberStyle.None || parsedStart != null)

    Text(
        stringResource(Res.string.numbering_hint),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    if (pageCount > 1) {
        StepperRow(
            label = stringResource(Res.string.numbering_from_page),
            value = targetPage + 1,
            range = 1..pageCount,
            onValueChange = { targetPage = it - 1 },
            enabled = !busy,
        )
    }

    Surface(
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.secondaryContainer,
        contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
        modifier = Modifier.fillMaxWidth(),
    ) {
        val sample = formatPageNumberSample(style, prefix, parsedStart ?: 1)
        Text(
            stringResource(Res.string.numbering_preview, sample),
            style = MaterialTheme.typography.titleSmall,
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
        )
    }

    Section(Res.string.numbering_style) {
        Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
            NumberStyles.forEachIndexed { index, (s, labelRes) ->
                SegmentedListItem(
                    selected = style == s,
                    onClick = { style = s },
                    enabled = !busy,
                    shapes = ListItemDefaults.segmentedShapes(index = index, count = NumberStyles.size),
                    colors = ListItemDefaults.segmentedColors(),
                    leadingContent = { RadioButton(selected = style == s, onClick = null) },
                ) {
                    Text(stringResource(labelRes))
                }
            }
        }
    }

    OutlinedTextField(
        value = prefix,
        onValueChange = { prefix = it },
        enabled = !busy,
        singleLine = true,
        label = { Text(stringResource(Res.string.numbering_prefix)) },
        modifier = Modifier.fillMaxWidth(),
    )

    if (style != NumberStyle.None) {
        OutlinedTextField(
            value = startText,
            onValueChange = { text -> startText = text.filter { it.isDigit() }.take(5) },
            enabled = !busy,
            singleLine = true,
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
            label = { Text(stringResource(Res.string.numbering_start_at)) },
            isError = parsedStart == null,
            modifier = Modifier.fillMaxWidth(),
        )
    }

    if (busy) LinearWavyProgressIndicator(Modifier.fillMaxWidth())
    error?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.error) }

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_number_pages_action),
        enabled = valid,
        running = busy,
        onBack = onBack,
        onAction = {
            busy = true
            error = null
            scope.launch {
                try {
                    onApply(targetPage, style, prefix, parsedStart ?: 1)
                    onDone()
                } catch (e: IOException) {
                    error = e.message ?: "Couldn't number pages"
                } finally {
                    busy = false
                }
            }
        },
        extra = if (startsHere) {
            {
                FilledTonalButton(
                    onClick = {
                        busy = true
                        error = null
                        scope.launch {
                            try {
                                onRemove(targetPage)
                                onDone()
                            } catch (e: IOException) {
                                error = e.message ?: "Couldn't remove numbering"
                            } finally {
                                busy = false
                            }
                        }
                    },
                    enabled = !busy,
                    shapes = ButtonDefaults.shapes(),
                    colors = ButtonDefaults.filledTonalButtonColors(
                        containerColor = MaterialTheme.colorScheme.errorContainer,
                        contentColor = MaterialTheme.colorScheme.onErrorContainer,
                    ),
                ) {
                    Text(stringResource(Res.string.numbering_remove))
                }
            }
        } else {
            null
        },
    )
}

/** Add Watermark tool matching GTK `watermarks.zig` */
@Composable
internal fun AddWatermarkToolView(
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    val defaultText = stringResource(Res.string.watermark_default_text)
    var text by remember { mutableStateOf(defaultText) }
    var placement by remember { mutableStateOf(MarkPlacement.Diagonal) }
    var fontSize by remember { mutableFloatStateOf(72f) }
    var opacity by remember { mutableFloatStateOf(30f) }
    var color by remember { mutableIntStateOf(MarkColors[0]) }
    var marginMm by remember { mutableFloatStateOf(12f) }

    OutlinedTextField(
        value = text,
        onValueChange = { text = it },
        enabled = !running,
        singleLine = true,
        label = { Text(stringResource(Res.string.watermark_text)) },
        modifier = Modifier.fillMaxWidth(),
    )

    PlacementPicker(
        placements = WatermarkPlacements,
        selected = placement,
        onSelect = { placement = it },
        enabled = !running,
    )

    SliderRow(
        label = stringResource(Res.string.mark_font_size),
        valueText = stringResource(Res.string.points, fontSize.roundToInt()),
        value = fontSize,
        valueRange = 8f..200f,
        onValueChange = { fontSize = it.roundToInt().toFloat() },
        enabled = !running,
    )

    SliderRow(
        label = stringResource(Res.string.mark_opacity),
        valueText = stringResource(Res.string.tool_percent, opacity.roundToInt()),
        value = opacity,
        valueRange = 5f..100f,
        onValueChange = { opacity = it.roundToInt().toFloat() },
        enabled = !running,
    )

    Section(Res.string.mark_color) {
        Box(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())) {
            ColorChoices(MarkColors, color) { if (!running) color = it }
        }
    }

    if (placement != MarkPlacement.Diagonal && placement != MarkPlacement.Center) {
        SliderRow(
            label = stringResource(Res.string.margin),
            valueText = stringResource(Res.string.size_mm_one, marginMm.roundToInt()),
            value = marginMm,
            valueRange = 0f..50f,
            onValueChange = { marginMm = it.roundToInt().toFloat() },
            enabled = !running,
        )
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_watermark_action),
        enabled = !running && text.isNotBlank(),
        running = running,
        onBack = onBack,
        onAction = {
            onRun(
                ToolRun(
                    ToolId.AddWatermark,
                    Rewrite(
                        marks = TextMark(
                            text = text.trim(),
                            size = fontSize,
                            color = color,
                            opacity = opacity / 100f,
                            placement = placement,
                            margin = marginMm * PointsPerMm,
                            batesStart = null,
                        ),
                    ),
                ),
            )
        },
    )
}

/** Add Bates Numbers tool matching GTK `watermarks.zig` with live sample preview */
@Composable
internal fun AddBatesNumbersToolView(
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var prefix by remember { mutableStateOf("") }
    var startText by remember { mutableStateOf("1") }
    var digits by remember { mutableIntStateOf(6) }
    var placement by remember { mutableStateOf(MarkPlacement.BottomRight) }
    var fontSize by remember { mutableFloatStateOf(12f) }
    var opacity by remember { mutableFloatStateOf(100f) }
    var color by remember { mutableIntStateOf(AnnotColors[0]) }
    var marginMm by remember { mutableFloatStateOf(12f) }

    val startNumber = startText.trim().toLongOrNull()?.takeIf { it in 0L..999_999_999L }

    Surface(
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.secondaryContainer,
        contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Text(
            stringResource(Res.string.bates_preview, formatBatesSample(prefix, startNumber ?: 1L, digits)),
            style = MaterialTheme.typography.titleSmall,
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
        )
    }

    OutlinedTextField(
        value = prefix,
        onValueChange = { prefix = it },
        enabled = !running,
        singleLine = true,
        label = { Text(stringResource(Res.string.bates_prefix)) },
        modifier = Modifier.fillMaxWidth(),
    )

    OutlinedTextField(
        value = startText,
        onValueChange = { text -> startText = text.filter { it.isDigit() }.take(9) },
        enabled = !running,
        singleLine = true,
        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
        label = { Text(stringResource(Res.string.bates_start)) },
        isError = startNumber == null,
        modifier = Modifier.fillMaxWidth(),
    )

    StepperRow(
        label = stringResource(Res.string.bates_digits),
        detail = stringResource(Res.string.bates_digits_detail),
        value = digits,
        range = 1..12,
        onValueChange = { digits = it },
        enabled = !running,
    )

    PlacementPicker(
        placements = BatesPlacements,
        selected = placement,
        onSelect = { placement = it },
        enabled = !running,
    )

    SliderRow(
        label = stringResource(Res.string.mark_font_size),
        valueText = stringResource(Res.string.points, fontSize.roundToInt()),
        value = fontSize,
        valueRange = 6f..48f,
        onValueChange = { fontSize = it.roundToInt().toFloat() },
        enabled = !running,
    )

    SliderRow(
        label = stringResource(Res.string.mark_opacity),
        valueText = stringResource(Res.string.tool_percent, opacity.roundToInt()),
        value = opacity,
        valueRange = 10f..100f,
        onValueChange = { opacity = it.roundToInt().toFloat() },
        enabled = !running,
    )

    Section(Res.string.mark_color) {
        Box(Modifier.fillMaxWidth().horizontalScroll(rememberScrollState())) {
            ColorChoices(MarkColors, color) { if (!running) color = it }
        }
    }

    SliderRow(
        label = stringResource(Res.string.margin),
        valueText = stringResource(Res.string.size_mm_one, marginMm.roundToInt()),
        value = marginMm,
        valueRange = 0f..50f,
        onValueChange = { marginMm = it.roundToInt().toFloat() },
        enabled = !running,
    )

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_bates_action),
        enabled = !running && startNumber != null,
        running = running,
        onBack = onBack,
        onAction = {
            val start = startNumber ?: return@ToolActionRow
            onRun(
                ToolRun(
                    ToolId.AddBatesNumbers,
                    Rewrite(
                        marks = TextMark(
                            text = prefix,
                            size = fontSize,
                            color = color,
                            opacity = opacity / 100f,
                            placement = placement,
                            margin = marginMm * PointsPerMm,
                            batesStart = start,
                            batesDigits = digits,
                        ),
                    ),
                ),
            )
        },
    )
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun PlacementPicker(
    placements: List<Pair<MarkPlacement, StringResource>>,
    selected: MarkPlacement,
    onSelect: (MarkPlacement) -> Unit,
    enabled: Boolean,
) {
    Section(Res.string.mark_position) {
        FlowRow(
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            placements.forEach { (place, labelRes) ->
                FilterChip(
                    selected = selected == place,
                    onClick = { if (enabled) onSelect(place) },
                    enabled = enabled,
                    label = { Text(stringResource(labelRes)) },
                )
            }
        }
    }
}
