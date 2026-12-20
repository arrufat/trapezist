package io.arrufat.trapezist.reader.tools

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberSliderState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.ExportFormat
import io.arrufat.trapezist.reader.Choice
import io.arrufat.trapezist.reader.ConnectedChoices
import io.arrufat.trapezist.reader.Section
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Parameters chosen in the Export tool */
class ExportRequest(
    val format: ExportFormat,
    /** 0-based page indices, or null for all pages */
    val pages: IntArray?,
    val dpi: Int,
) {
    /** Whether the exported output will be packaged into a `.zip` archive */
    fun isZip(totalPages: Int): Boolean {
        val count = pages?.size ?: totalPages
        return format.perPage && count > 1
    }

    fun outputExtension(totalPages: Int): String = if (isZip(totalPages)) "zip" else format.extension

    fun outputMimeType(totalPages: Int): String = if (isZip(totalPages)) "application/zip" else format.mimeType
}

/** Page selection scope shared across Export, OCR, and Remove Recognized Text */
enum class PageScope { All, Current, Range }

private val PageScopes = listOf(
    Choice(PageScope.All, Res.string.tool_scope_all),
    Choice(PageScope.Current, Res.string.tool_scope_current),
    Choice(PageScope.Range, Res.string.tool_scope_range),
)

/**
 * Parses a 1-based page range specification like `"1-3, 5, 7-9"` into 0-based indices
 * within `0 until pageCount`. Returns null if the specification is empty or invalid.
 */
fun parsePageRange(spec: String, pageCount: Int): IntArray? {
    if (pageCount <= 0) return null
    val trimmed = spec.trim()
    if (trimmed.isEmpty()) return null
    val result = mutableListOf<Int>()
    for (part in trimmed.split(',')) {
        val token = part.trim()
        if (token.isEmpty()) return null
        val dash = token.indexOf('-')
        if (dash < 0) {
            val page = token.toIntOrNull() ?: return null
            if (page !in 1..pageCount) return null
            result += page - 1
        } else {
            val startStr = token.substring(0, dash).trim()
            val endStr = token.substring(dash + 1).trim()
            if (endStr.contains('-')) return null
            val start = startStr.toIntOrNull() ?: return null
            val end = endStr.toIntOrNull() ?: return null
            if (start !in 1..pageCount || end !in 1..pageCount) return null
            if (start <= end) {
                for (p in start..end) result += p - 1
            } else {
                for (p in start downTo end) result += p - 1
            }
        }
    }
    return result.takeIf { it.isNotEmpty() }?.toIntArray()
}

/** Resolves a [PageScope] and range string to 0-based indices (null for all pages when [nullForAll] is true), or empty on invalid range */
internal fun resolvePageScope(
    scope: PageScope,
    rangeText: String,
    currentPage: Int,
    pageCount: Int,
    nullForAll: Boolean = false,
): Pair<Boolean, IntArray?> = when (scope) {
    PageScope.All -> true to (if (nullForAll) null else IntArray(pageCount) { it })
    PageScope.Current -> true to intArrayOf(currentPage.coerceIn(0, maxOf(0, pageCount - 1)))
    PageScope.Range -> {
        val parsed = parsePageRange(rangeText, pageCount)
        (parsed != null) to parsed
    }
}

/** Which of [pageCount] pages a tool works on: all, the current one, or a typed range */
@Stable
internal class PageScopeState(val pageCount: Int) {
    var scope by mutableStateOf(PageScope.All)
    var rangeText by mutableStateOf(wholeRange(pageCount))

    /** Whether the pages chosen are valid, and which, 0-based; null for all when [nullForAll] */
    fun resolve(currentPage: Int, nullForAll: Boolean) = resolvePageScope(scope, rangeText, currentPage, pageCount, nullForAll)
}

@Composable
internal fun rememberPageScope(pageCount: Int) = remember { PageScopeState(pageCount) }

/** Every page of [pageCount], as a range to type over */
internal fun wholeRange(pageCount: Int) = if (pageCount > 1) "1-$pageCount" else "1"

/** Paper sizes matching GTK `tools.zig` (`papers`), portrait width/height in points */
enum class PaperSize(val label: StringResource, val width: Float, val height: Float) {
    A4(Res.string.tool_paper_a4, 595.28f, 841.89f),
    A3(Res.string.tool_paper_a3, 841.89f, 1190.55f),
    Letter(Res.string.tool_paper_letter, 612f, 792f),
    Legal(Res.string.tool_paper_legal, 612f, 1008f),
}

private val ExportFormats = listOf(
    Triple(ExportFormat.Pdf, Res.string.export_format_pdf, Res.string.export_format_pdf_detail),
    Triple(ExportFormat.Png, Res.string.export_format_png, Res.string.export_format_png_detail),
    Triple(ExportFormat.Svg, Res.string.export_format_svg, Res.string.export_format_svg_detail),
    Triple(ExportFormat.Cbz, Res.string.export_format_cbz, Res.string.export_format_cbz_detail),
    Triple(ExportFormat.Text, Res.string.export_format_text, Res.string.export_format_text_detail),
    Triple(ExportFormat.Html, Res.string.export_format_html, Res.string.export_format_html_detail),
    Triple(ExportFormat.Docx, Res.string.export_format_docx, Res.string.export_format_docx_detail),
    Triple(ExportFormat.Odt, Res.string.export_format_odt, Res.string.export_format_odt_detail),
)

/** Export tool available for all document formats (PDF, EPUB, XPS, CBZ) */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ExportToolView(
    document: Document,
    currentPage: Int,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onExport: (ExportRequest) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var format by remember { mutableStateOf(if (document.isPdf) ExportFormat.Png else ExportFormat.Pdf) }
    val pages = rememberPageScope(document.pageCount)
    var dpi by remember { mutableFloatStateOf(150f) }

    val (pagesValid, resolvedPages) = pages.resolve(currentPage, nullForAll = true)

    Section(Res.string.format) {
        Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
            ExportFormats.forEachIndexed { index, (fmt, title, defaultDetail) ->
                val detail = if (fmt == ExportFormat.Pdf && document.isPdf) Res.string.export_format_pdf_own_detail else defaultDetail
                SegmentedListItem(
                    selected = format == fmt,
                    onClick = { format = fmt },
                    enabled = !running,
                    shapes = ListItemDefaults.segmentedShapes(index = index, count = ExportFormats.size),
                    colors = ListItemDefaults.segmentedColors(),
                    leadingContent = { RadioButton(selected = format == fmt, onClick = null) },
                    supportingContent = { Text(stringResource(detail)) },
                ) {
                    Text(stringResource(title))
                }
            }
        }
    }

    AnimatedVisibility(format.drawn, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        SliderRow(
            label = stringResource(Res.string.export_resolution),
            detail = stringResource(Res.string.export_resolution_detail),
            valueText = stringResource(Res.string.tool_dpi_value, dpi.roundToInt()),
            value = dpi,
            valueRange = 72f..600f,
            onValueChange = { dpi = ((it / 12f).roundToInt() * 12).toFloat().coerceIn(72f, 600f) },
            enabled = !running,
        )
    }

    if (document.pageCount > 1) {
        PageScopePicker(pages, valid = pagesValid, enabled = !running)
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_export_action),
        enabled = !running && pagesValid,
        running = running,
        onBack = onBack,
        onAction = { onExport(ExportRequest(format, resolvedPages, dpi.roundToInt())) },
    )
}

@Composable
internal fun PageScopePicker(pages: PageScopeState, valid: Boolean, enabled: Boolean = true) {
    Section(Res.string.tool_pages_scope) {
        ConnectedChoices(PageScopes, pages.scope) { if (enabled) pages.scope = it }
        AnimatedVisibility(pages.scope == PageScope.Range, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
            PageRangeField(
                pages.rangeText,
                onRangeText = { pages.rangeText = it },
                pageCount = pages.pageCount,
                valid = valid,
                enabled = enabled,
                modifier = Modifier.padding(top = 4.dp),
            )
        }
    }
}

/** Pages typed as ranges, as `1-3, 5`, saying so when they're not of [pageCount] */
@Composable
internal fun PageRangeField(
    rangeText: String,
    onRangeText: (String) -> Unit,
    pageCount: Int,
    valid: Boolean,
    enabled: Boolean,
    modifier: Modifier = Modifier,
) {
    OutlinedTextField(
        value = rangeText,
        onValueChange = onRangeText,
        enabled = enabled,
        singleLine = true,
        label = { Text(stringResource(Res.string.tool_range_label)) },
        isError = !valid && rangeText.isNotBlank(),
        supportingText = if (!valid && rangeText.isNotBlank()) {
            { Text(stringResource(Res.string.tool_range_invalid, pageCount)) }
        } else {
            null
        },
        modifier = modifier.fillMaxWidth(),
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SliderRow(
    label: String,
    detail: String? = null,
    valueText: String,
    value: Float,
    valueRange: ClosedFloatingPointRange<Float>,
    onValueChange: (Float) -> Unit,
    enabled: Boolean = true,
    steps: Int = 0,
) {
    val sliderState = rememberSliderState(value, steps, valueRange)
    LaunchedEffect(value) {
        if (sliderState.value != value) sliderState.value = value
    }
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(label, style = MaterialTheme.typography.bodyLarge)
                if (detail != null) {
                    Text(detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            Text(valueText, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
        }
        Slider(
            state = sliderState,
            onValueChange = {
                sliderState.value = it
                onValueChange(it)
            },
            enabled = enabled,
        )
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun StepperRow(
    label: String,
    detail: String? = null,
    value: Int,
    range: IntRange,
    onValueChange: (Int) -> Unit,
    enabled: Boolean = true,
) {
    Row(
        Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Column(Modifier.weight(1f)) {
            Text(label, style = MaterialTheme.typography.bodyLarge)
            if (detail != null) {
                Text(detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        Tooltip(Res.string.tool_decrease) {
            FilledTonalIconButton(
                onClick = { onValueChange((value - 1).coerceIn(range)) },
                enabled = enabled && value > range.first,
                shapes = IconButtonDefaults.shapes(),
            ) {
                Icon(painterResource(Res.drawable.ic_keyboard_arrow_down), contentDescription = stringResource(Res.string.tool_decrease))
            }
        }
        Text(value.toString(), style = MaterialTheme.typography.titleMedium)
        Tooltip(Res.string.tool_increase) {
            FilledTonalIconButton(
                onClick = { onValueChange((value + 1).coerceIn(range)) },
                enabled = enabled && value < range.last,
                shapes = IconButtonDefaults.shapes(),
            ) {
                Icon(painterResource(Res.drawable.ic_keyboard_arrow_up), contentDescription = stringResource(Res.string.tool_increase))
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ToolStatusBar(progress: ToolProgress?) {
    when (progress) {
        ToolProgress.Running -> LinearWavyProgressIndicator(Modifier.fillMaxWidth())
        is ToolProgress.Failed -> Text(
            progress.message ?: stringResource(Res.string.tool_failed),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.error,
        )
        null -> {}
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ToolActionRow(
    actionLabel: String,
    enabled: Boolean,
    running: Boolean,
    onBack: () -> Unit,
    onAction: () -> Unit,
    extra: (@Composable () -> Unit)? = null,
    /** If set, Back gives way to Cancel, calling it, while running */
    onCancel: (() -> Unit)? = null,
) {
    Row(
        Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        extra?.invoke()
        if (running && onCancel != null) {
            TextButton(onClick = onCancel, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
        } else {
            TextButton(onClick = onBack, enabled = !running, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.back))
            }
        }
        Button(onClick = onAction, enabled = enabled, shapes = ButtonDefaults.shapes()) {
            Text(actionLabel)
        }
    }
}
