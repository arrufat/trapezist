package io.arrufat.trapezist.reader.tools

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.ToggleButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.layout.padding
import io.arrufat.trapezist.core.CutOptions
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.NUpOptions
import io.arrufat.trapezist.core.PosterOptions
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.core.Size
import io.arrufat.trapezist.reader.Choice
import io.arrufat.trapezist.reader.ConnectedChoices
import io.arrufat.trapezist.reader.PointsPerMm
import io.arrufat.trapezist.reader.Section
import io.arrufat.trapezist.reader.SwitchRow
import io.arrufat.trapezist.reader.ToolId
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.reader.ToolRun
import io.arrufat.trapezist.reader.connectedChoiceShapes
import io.arrufat.trapezist.resources.*
import kotlin.math.ceil
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.stringResource

private val NUpCounts = listOf(2, 4, 6, 9, 16)

private enum class NUpSheet(val paper: PaperSize?) {
    Same(null),
    A4(PaperSize.A4),
    A3(PaperSize.A3),
    Letter(PaperSize.Letter),
    Legal(PaperSize.Legal),
}

private val NUpSheets = listOf(
    Choice(NUpSheet.Same, Res.string.tool_paper_same),
    Choice(NUpSheet.A4, Res.string.tool_paper_a4),
    Choice(NUpSheet.A3, Res.string.tool_paper_a3),
    Choice(NUpSheet.Letter, Res.string.tool_paper_letter),
    Choice(NUpSheet.Legal, Res.string.tool_paper_legal),
)

private val PosterPapers = listOf(
    Choice(PaperSize.A4, Res.string.tool_paper_a4),
    Choice(PaperSize.A3, Res.string.tool_paper_a3),
    Choice(PaperSize.Letter, Res.string.tool_paper_letter),
    Choice(PaperSize.Legal, Res.string.tool_paper_legal),
)

/** Pages per Sheet (N-up) tool matching GTK `tools/n_up.zig` */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun PagesPerSheetToolView(
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var perSheet by remember { mutableIntStateOf(4) }
    var sheet by remember { mutableStateOf(NUpSheet.Same) }
    var marginMm by remember { mutableFloatStateOf(5f) }
    var borders by remember { mutableStateOf(false) }

    Text(
        stringResource(Res.string.nup_hint),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    Section(Res.string.nup_per_sheet) {
        Row(
            Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween),
        ) {
            NUpCounts.forEachIndexed { index, count ->
                ToggleButton(
                    checked = perSheet == count,
                    onCheckedChange = { if (it && !running) perSheet = count },
                    enabled = !running,
                    shapes = connectedChoiceShapes(index, NUpCounts.lastIndex),
                    contentPadding = PaddingValues(horizontal = 8.dp, vertical = 8.dp),
                    modifier = Modifier.weight(1f),
                ) {
                    Text(count.toString(), maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
        }
    }

    Section(Res.string.tool_sheet_size) {
        ConnectedChoices(NUpSheets, sheet) { if (!running) sheet = it }
    }

    SliderRow(
        label = stringResource(Res.string.margin),
        detail = stringResource(Res.string.nup_margins_detail),
        valueText = stringResource(Res.string.size_mm_one, marginMm.roundToInt()),
        value = marginMm,
        valueRange = 0f..50f,
        onValueChange = { marginMm = it.roundToInt().toFloat() },
        enabled = !running,
    )

    SwitchRow(
        Res.string.nup_borders,
        Res.string.nup_borders_detail,
        checked = borders,
        onChange = { if (!running) borders = it },
    )

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_nup_action),
        enabled = !running,
        running = running,
        onBack = onBack,
        onAction = {
            val paper = sheet.paper
            onRun(
                ToolRun(
                    ToolId.PagesPerSheet,
                    Rewrite(
                        nUp = NUpOptions(
                            perSheet = perSheet,
                            sheetWidth = paper?.width ?: 0f,
                            sheetHeight = paper?.height ?: 0f,
                            margin = marginMm * PointsPerMm,
                            borders = borders,
                        ),
                    ),
                ),
            )
        },
    )
}

private enum class CutMode { Half, Grid }

private val CutModes = listOf(
    Choice(CutMode.Half, Res.string.cut_in_half),
    Choice(CutMode.Grid, Res.string.cut_grid),
)

/** Cut Pages tool matching GTK `tools/cut.zig` */
@Composable
internal fun CutPagesToolView(
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var mode by remember { mutableStateOf(CutMode.Half) }
    var cols by remember { mutableIntStateOf(2) }
    var rows by remember { mutableIntStateOf(2) }
    var overlapMm by remember { mutableFloatStateOf(0f) }
    var rtl by remember { mutableStateOf(false) }

    val valid = mode == CutMode.Half || cols > 1 || rows > 1

    Text(
        stringResource(Res.string.cut_hint),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    Section(Res.string.cut_mode) {
        ConnectedChoices(CutModes, mode) { if (!running) mode = it }
    }

    AnimatedVisibility(mode == CutMode.Grid, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            StepperRow(
                label = stringResource(Res.string.cut_columns),
                value = cols,
                range = 1..8,
                onValueChange = { cols = it },
                enabled = !running,
            )
            StepperRow(
                label = stringResource(Res.string.cut_rows),
                value = rows,
                range = 1..8,
                onValueChange = { rows = it },
                enabled = !running,
            )
        }
    }

    SliderRow(
        label = stringResource(Res.string.cut_overlap),
        detail = stringResource(Res.string.cut_overlap_detail),
        valueText = stringResource(Res.string.size_mm_one, overlapMm.roundToInt()),
        value = overlapMm,
        valueRange = 0f..50f,
        onValueChange = { overlapMm = it.roundToInt().toFloat() },
        enabled = !running,
    )

    SwitchRow(
        Res.string.right_to_left,
        Res.string.cut_rtl_detail,
        checked = rtl,
        onChange = { if (!running) rtl = it },
    )

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_cut_action),
        enabled = !running && valid,
        running = running,
        onBack = onBack,
        onAction = {
            onRun(
                ToolRun(
                    ToolId.CutPages,
                    Rewrite(
                        cut = CutOptions(
                            cols = if (mode == CutMode.Grid) cols else 0,
                            rows = if (mode == CutMode.Grid) rows else 0,
                            overlap = overlapMm * PointsPerMm,
                            rtl = rtl,
                        ),
                    ),
                ),
            )
        },
    )
}

private enum class PosterSizing(val fitAxis: Int) {
    Scale(0),
    Across(1),
    Down(2),
}

private val PosterSizings = listOf(
    Choice(PosterSizing.Scale, Res.string.poster_by_scale),
    Choice(PosterSizing.Across, Res.string.poster_by_across),
    Choice(PosterSizing.Down, Res.string.poster_by_down),
)

/** Computed poster tiling layout matching `src/core/Document/Write.zig` `Poster.layout` */
data class PosterLayoutSummary(
    val cols: Int,
    val rows: Int,
    val scale: Float,
    val posterWidthMm: Int,
    val posterHeightMm: Int,
) {
    val totalSheets: Int get() = cols * rows
}

/** Exact sheet layout calculation matching `Write.Poster.layout` */
fun computePosterLayout(options: PosterOptions, pageWidth: Float, pageHeight: Float): PosterLayoutSummary {
    val w = maxOf(1f, pageWidth)
    val h = maxOf(1f, pageHeight)

    fun sheetCount(len: Float, area: Float, overlap: Float): Int {
        if (len <= area + 0.01f) return 1
        val step = maxOf(1f, area - overlap)
        return 1 + ceil(((len - area) / step - 0.001f).toDouble()).toInt().coerceAtLeast(0)
    }

    fun layoutOn(sw: Float, sh: Float): PosterLayoutSummary {
        val margin = options.margin.coerceIn(0f, minOf(sw, sh) / 4f)
        val aw = maxOf(1f, sw - 2f * margin)
        val ah = maxOf(1f, sh - 2f * margin)
        val ov = options.overlap.coerceIn(0f, minOf(aw, ah) / 2f)
        val scale = when (options.fitAxis) {
            1 -> (maxOf(1, options.fitCount).toFloat() * (aw - ov) + ov) / w
            2 -> (maxOf(1, options.fitCount).toFloat() * (ah - ov) + ov) / h
            else -> maxOf(options.scale, 0.01f)
        }
        val pw = w * scale
        val ph = h * scale
        return PosterLayoutSummary(
            cols = sheetCount(pw, aw, ov),
            rows = sheetCount(ph, ah, ov),
            scale = scale,
            posterWidthMm = (pw / PointsPerMm).roundToInt(),
            posterHeightMm = (ph / PointsPerMm).roundToInt(),
        )
    }

    val portrait = layoutOn(options.sheetWidth, options.sheetHeight)
    val landscape = layoutOn(options.sheetHeight, options.sheetWidth)
    return if (landscape.totalSheets < portrait.totalSheets) landscape else portrait
}

/** Poster tiling tool matching GTK `tools/poster.zig` with live sheet count readout */
@Composable
internal fun PosterToolView(
    document: Document,
    currentPage: Int,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var paper by remember { mutableStateOf(PaperSize.A4) }
    var sizing by remember { mutableStateOf(PosterSizing.Scale) }
    var scalePercent by remember { mutableFloatStateOf(200f) }
    var fitCount by remember { mutableIntStateOf(3) }
    var marginMm by remember { mutableFloatStateOf(10f) }
    var overlapMm by remember { mutableFloatStateOf(10f) }
    var marks by remember { mutableStateOf(true) }

    val pageSize = document.pageSizes.getOrElse(currentPage) { Size(PaperSize.A4.width, PaperSize.A4.height) }
    val options = PosterOptions(
        sheetWidth = paper.width,
        sheetHeight = paper.height,
        scale = scalePercent / 100f,
        fitAxis = sizing.fitAxis,
        fitCount = if (sizing == PosterSizing.Scale) 0 else fitCount,
        margin = marginMm * PointsPerMm,
        overlap = overlapMm * PointsPerMm,
        marks = marks,
    )
    val layout = remember(options, pageSize) { computePosterLayout(options, pageSize.width, pageSize.height) }

    Text(
        stringResource(Res.string.poster_hint),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    // Live sheet count & poster size readout
    Surface(
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.secondaryContainer,
        contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
        modifier = Modifier.fillMaxWidth(),
    ) {
        val readout = if (sizing == PosterSizing.Scale) {
            stringResource(
                Res.string.poster_readout_scale,
                layout.cols,
                layout.rows,
                layout.posterWidthMm,
                layout.posterHeightMm,
            )
        } else {
            stringResource(
                Res.string.poster_readout_fit,
                (layout.scale * 100f).roundToInt(),
                layout.cols,
                layout.rows,
                layout.posterWidthMm,
                layout.posterHeightMm,
            )
        }
        Text(
            readout,
            style = MaterialTheme.typography.titleSmall,
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
        )
    }

    Section(Res.string.tool_sheet_size) {
        ConnectedChoices(PosterPapers, paper) { if (!running) paper = it }
    }

    Section(Res.string.poster_sizing) {
        ConnectedChoices(PosterSizings, sizing) { if (!running) sizing = it }
    }

    AnimatedVisibility(sizing == PosterSizing.Scale, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        SliderRow(
            label = stringResource(Res.string.poster_scale),
            valueText = stringResource(Res.string.tool_percent, scalePercent.roundToInt()),
            value = scalePercent,
            valueRange = 100f..500f,
            onValueChange = { scalePercent = ((it / 10f).roundToInt() * 10).toFloat().coerceIn(100f, 500f) },
            enabled = !running,
        )
    }

    AnimatedVisibility(sizing != PosterSizing.Scale, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        StepperRow(
            label = stringResource(if (sizing == PosterSizing.Across) Res.string.poster_by_across else Res.string.poster_by_down),
            value = fitCount,
            range = 1..20,
            onValueChange = { fitCount = it },
            enabled = !running,
        )
    }

    SliderRow(
        label = stringResource(Res.string.margin),
        detail = stringResource(Res.string.poster_margins_detail),
        valueText = stringResource(Res.string.size_mm_one, marginMm.roundToInt()),
        value = marginMm,
        valueRange = 0f..30f,
        onValueChange = { marginMm = it.roundToInt().toFloat() },
        enabled = !running,
    )

    SliderRow(
        label = stringResource(Res.string.cut_overlap),
        detail = stringResource(Res.string.poster_overlap_detail),
        valueText = stringResource(Res.string.size_mm_one, overlapMm.roundToInt()),
        value = overlapMm,
        valueRange = 0f..50f,
        onValueChange = { overlapMm = it.roundToInt().toFloat() },
        enabled = !running,
    )

    SwitchRow(
        Res.string.poster_marks,
        Res.string.poster_marks_detail,
        checked = marks,
        onChange = { if (!running) marks = it },
    )

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_poster_action),
        enabled = !running,
        running = running,
        onBack = onBack,
        onAction = { onRun(ToolRun(ToolId.Poster, Rewrite(poster = options))) },
    )
}
