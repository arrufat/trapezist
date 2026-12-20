package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.core.Comparison
import io.arrufat.trapezist.core.Compression
import io.arrufat.trapezist.core.CustomCompress
import io.arrufat.trapezist.core.NumberStyle
import io.arrufat.trapezist.core.PasswordChange
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.reader.tools.AddBatesNumbersToolView
import io.arrufat.trapezist.reader.tools.AddWatermarkToolView
import io.arrufat.trapezist.reader.tools.CompareFilesToolView
import io.arrufat.trapezist.reader.tools.CompareRequest
import io.arrufat.trapezist.reader.tools.Compared
import io.arrufat.trapezist.reader.tools.CutPagesToolView
import io.arrufat.trapezist.reader.tools.ExportRequest
import io.arrufat.trapezist.reader.tools.ExportToolView
import io.arrufat.trapezist.reader.tools.MergePdfsToolView
import io.arrufat.trapezist.reader.tools.MergeRequest
import io.arrufat.trapezist.reader.tools.NumberPagesToolView
import io.arrufat.trapezist.reader.tools.PagesPerSheetToolView
import io.arrufat.trapezist.reader.tools.PosterToolView
import io.arrufat.trapezist.reader.tools.RecognizeTextToolView
import io.arrufat.trapezist.reader.tools.RemoveRecognizedTextToolView
import io.arrufat.trapezist.reader.tools.SignRequest
import io.arrufat.trapezist.reader.tools.SignWithCertificateToolView
import io.arrufat.trapezist.reader.tools.SliderRow
import io.arrufat.trapezist.reader.tools.SplitPdfToolView
import io.arrufat.trapezist.reader.tools.SplitRequest
import io.arrufat.trapezist.reader.tools.ToolActionRow
import io.arrufat.trapezist.reader.tools.ToolStatusBar
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import kotlinx.io.IOException
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/**
 * The 7 tool groups matching GTK `src/gtk/menus.zig` (`tool_sections`) in exact order.
 */
enum class ToolGroup(val title: StringResource) {
    Export(Res.string.tool_group_export),
    CombineAndCompare(Res.string.tool_group_combine_compare),
    PageLayout(Res.string.tool_group_page_layout),
    MarksAndNumbering(Res.string.tool_group_marks_numbering),
    TextRecognition(Res.string.tool_group_text_recognition),
    OptimizeAndRepair(Res.string.tool_group_optimize_repair),
    SecurityAndSigning(Res.string.tool_group_security_signing),
}

/**
 * All 19 tools matching GTK `src/gtk/menus.zig` (`tool_sections`) in exact order.
 */
enum class ToolId(
    val group: ToolGroup,
    val title: StringResource,
    val detail: StringResource,
    val action: StringResource,
    val icon: DrawableResource,
    val pdfOnly: Boolean = true,
    /** Suffix suggested for copy-writing tools; null for in-place tools */
    val suffix: String? = null,
    /** Whether unsaved changes must be saved before running */
    val savesFirst: Boolean = true,
) {
    // Group 1 — Export (1)
    Export(
        group = ToolGroup.Export,
        title = Res.string.tool_export_title,
        detail = Res.string.tool_export_detail,
        action = Res.string.tool_export_action,
        icon = Res.drawable.ic_file_export,
        pdfOnly = false,
        suffix = null,
        savesFirst = false,
    ),

    // Group 2 — Combine & Compare (3)
    MergePdfs(
        group = ToolGroup.CombineAndCompare,
        title = Res.string.tool_merge_title,
        detail = Res.string.tool_merge_detail,
        action = Res.string.tool_merge_action,
        icon = Res.drawable.ic_merge,
        suffix = "merged",
    ),
    SplitPdf(
        group = ToolGroup.CombineAndCompare,
        title = Res.string.tool_split_title,
        detail = Res.string.tool_split_detail,
        action = Res.string.tool_split_action,
        icon = Res.drawable.ic_split,
        suffix = "split",
    ),
    CompareFiles(
        group = ToolGroup.CombineAndCompare,
        title = Res.string.tool_compare_title,
        detail = Res.string.tool_compare_detail,
        action = Res.string.tool_compare_action,
        icon = Res.drawable.ic_compare,
        suffix = "comparison",
    ),

    // Group 3 — Page Layout (4)
    CropMargins(
        group = ToolGroup.PageLayout,
        title = Res.string.tool_crop_title,
        detail = Res.string.tool_crop_detail,
        action = Res.string.crop,
        icon = Res.drawable.ic_crop,
        suffix = null,
        savesFirst = false,
    ),
    PagesPerSheet(
        group = ToolGroup.PageLayout,
        title = Res.string.tool_nup_title,
        detail = Res.string.tool_nup_detail,
        action = Res.string.tool_nup_action,
        icon = Res.drawable.ic_grid_view,
        suffix = "nup",
    ),
    CutPages(
        group = ToolGroup.PageLayout,
        title = Res.string.tool_cut_title,
        detail = Res.string.tool_cut_detail,
        action = Res.string.tool_cut_action,
        icon = Res.drawable.ic_content_cut,
        suffix = "cut",
    ),
    Poster(
        group = ToolGroup.PageLayout,
        title = Res.string.tool_poster_title,
        detail = Res.string.tool_poster_detail,
        action = Res.string.tool_poster_action,
        icon = Res.drawable.ic_poster,
        suffix = "poster",
    ),

    // Group 4 — Marks & Numbering (3)
    NumberPages(
        group = ToolGroup.MarksAndNumbering,
        title = Res.string.tool_number_pages_title,
        detail = Res.string.tool_number_pages_detail,
        action = Res.string.tool_number_pages_action,
        icon = Res.drawable.ic_format_list_numbered,
        suffix = null,
        savesFirst = false,
    ),
    AddWatermark(
        group = ToolGroup.MarksAndNumbering,
        title = Res.string.tool_watermark_title,
        detail = Res.string.tool_watermark_detail,
        action = Res.string.tool_watermark_action,
        icon = Res.drawable.ic_branding_watermark,
        suffix = "watermarked",
    ),
    AddBatesNumbers(
        group = ToolGroup.MarksAndNumbering,
        title = Res.string.tool_bates_title,
        detail = Res.string.tool_bates_detail,
        action = Res.string.tool_bates_action,
        icon = Res.drawable.ic_tag,
        suffix = "bates",
    ),

    // Group 5 — Text Recognition (2)
    RecognizeText(
        group = ToolGroup.TextRecognition,
        title = Res.string.tool_recognize_title,
        detail = Res.string.tool_recognize_detail,
        action = Res.string.tool_recognize_action,
        icon = Res.drawable.ic_document_scanner,
        suffix = null,
        savesFirst = false,
    ),
    RemoveRecognizedText(
        group = ToolGroup.TextRecognition,
        title = Res.string.tool_remove_ocr_title,
        detail = Res.string.tool_remove_ocr_detail,
        action = Res.string.tool_remove_ocr_action,
        icon = Res.drawable.ic_scan_delete,
        suffix = null,
        savesFirst = false,
    ),

    // Group 6 — Optimize & Repair (3)
    Compress(
        group = ToolGroup.OptimizeAndRepair,
        title = Res.string.tool_compress_title,
        detail = Res.string.compress_detail,
        action = Res.string.compress,
        icon = Res.drawable.ic_compress,
        suffix = "compressed",
    ),
    Flatten(
        group = ToolGroup.OptimizeAndRepair,
        title = Res.string.tool_flatten_title,
        detail = Res.string.flatten_detail,
        action = Res.string.flatten,
        icon = Res.drawable.ic_layers,
        suffix = "flattened",
    ),
    Repair(
        group = ToolGroup.OptimizeAndRepair,
        title = Res.string.tool_repair_title,
        detail = Res.string.repair_detail,
        action = Res.string.repair,
        icon = Res.drawable.ic_healing,
        suffix = "repaired",
    ),

    // Group 7 — Security & Signing (3)
    ProtectWithPassword(
        group = ToolGroup.SecurityAndSigning,
        title = Res.string.tool_protect_title,
        detail = Res.string.protect_detail,
        action = Res.string.protect,
        icon = Res.drawable.ic_lock,
        suffix = "protected",
    ),
    RemovePassword(
        group = ToolGroup.SecurityAndSigning,
        title = Res.string.tool_remove_password_title,
        detail = Res.string.remove_password_detail,
        action = Res.string.remove,
        icon = Res.drawable.ic_lock_open,
        suffix = "unlocked",
    ),
    SignWithCertificate(
        group = ToolGroup.SecurityAndSigning,
        title = Res.string.tool_sign_title,
        detail = Res.string.tool_sign_detail,
        action = Res.string.tool_sign_action,
        icon = Res.drawable.ic_verified_user,
        suffix = "signed",
    ),
}

/** One section of the Tools menu */
data class ToolSection(val group: ToolGroup, val tools: List<ToolId>)

/**
 * Exact GTK `tool_sections` model (7 groups, 19 tools) plus capability/format filtering.
 */
object ToolSections {
    val all: List<ToolSection> = ToolGroup.entries.map { group ->
        ToolSection(group, ToolId.entries.filter { it.group == group })
    }

    /**
     * Returns the visible sections for the open document and native build capabilities:
     * - Non-PDFs (EPUB, CBZ, XPS) see Group 1 (Export)
     * - `RecognizeText` is hidden when `!ocrAvailable`
     * - `SignWithCertificate` is hidden when `!signingAvailable`
     * - `RemoveRecognizedText` and `RemovePassword` remain listed for PDFs (enabled conditionally)
     */
    fun visible(isPdf: Boolean, ocrAvailable: Boolean, signingAvailable: Boolean): List<ToolSection> =
        all.mapNotNull { section ->
            val filtered = section.tools.filter { tool ->
                if (tool.pdfOnly && !isPdf) return@filter false
                if (tool == ToolId.RecognizeText && !ocrAvailable) return@filter false
                if (tool == ToolId.SignWithCertificate && !signingAvailable) return@filter false
                true
            }
            if (filtered.isEmpty()) null else ToolSection(section.group, filtered)
        }
}

/** A rewrite tool run: [password] opens the PDF (owner password when removing restrictions) */
class ToolRun(val tool: ToolId, val rewrite: Rewrite, val password: String? = null)

/** What the sheet shows of an asynchronous copy-writing tool run */
sealed interface ToolProgress {
    data object Running : ToolProgress
    data class Failed(val message: String?) : ToolProgress
}

/** Callbacks provided by `App.kt` + `ReaderScreen.kt` to run all 19 tools end-to-end */
class ToolsHost(
    val onRewrite: (ToolRun) -> Unit,
    val onExport: (ExportRequest) -> Unit,
    val onMerge: (MergeRequest) -> Unit,
    val onSplit: (SplitRequest) -> Unit,
    /** What came of comparing, while the Compare tool is open */
    val compared: () -> Compared?,
    /** Whether comparing, or saving the document's changes to compare them */
    val comparing: () -> Boolean,
    val onCompare: (CompareRequest) -> Unit,
    /** Drops what came of comparing, as the Compare tool closes or its files change */
    val onCompareForget: () -> Unit,
    val onCompareReport: (Comparison) -> Unit,
    val onSign: (SignRequest) -> Unit,
)

/** Reader-local callbacks wired in `ReaderScreen.kt` for in-place tools and navigation */
internal class ReaderToolsCallbacks(
    val onCropMargins: () -> Unit,
    val onJump: (page: Int, y: Float) -> Unit,
    val onNumberPages: suspend (page: Int, style: NumberStyle, prefix: String, start: Int) -> Unit,
    val onRemoveNumbering: suspend (page: Int) -> Unit,
    val onRecognizeText: suspend (pages: IntArray, language: String, skipText: Boolean, onProgress: (done: Int) -> Unit) -> Int,
    val onRemoveRecognizedText: suspend (pages: IntArray) -> Int,
    val ocrLanguage: String,
)

/**
 * Full 7-group / 19-tool Material 3 Expressive Tools sheet matching GTK `src/gtk/menus.zig`.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ToolsSheet(
    opened: Opened,
    currentPage: Int,
    progress: ToolProgress?,
    host: ToolsHost,
    reader: ReaderToolsCallbacks,
    initialTool: ToolId? = null,
    onDismiss: () -> Unit,
) {
    val platform = LocalPlatform.current
    val documents = platform.documents
    val document = opened.document
    var chosen by remember(initialTool) { mutableStateOf(initialTool) }

    val encrypted by produceState(false, document) {
        value = if (!document.isPdf) {
            false
        } else {
            try {
                document.metadata("encryption")?.let { it.isNotBlank() && it != "None" } ?: false
            } catch (_: IOException) {
                false
            }
        }
    }
    val hasRecognizedText by produceState(false, document, opened.edits.changes) {
        value = if (!document.isPdf) {
            false
        } else {
            try {
                document.hasRecognizedText()
            } catch (_: IOException) {
                false
            }
        }
    }
    val sections = remember(document.isPdf, documents.ocrAvailable, documents.signingAvailable) {
        ToolSections.visible(
            isPdf = document.isPdf,
            ocrAvailable = documents.ocrAvailable,
            signingAvailable = documents.signingAvailable,
        )
    }

    val motion = MaterialTheme.motionScheme
    ReaderSheet(
        title = stringResource(chosen?.title ?: Res.string.tools),
        onDismiss = onDismiss,
        modifier = Modifier.verticalScroll(rememberScrollState()),
    ) {
        AnimatedContent(
            targetState = chosen,
            transitionSpec = { fadeIn(motion.defaultEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) },
            label = "toolsSheet",
        ) { tool ->
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (tool == null) {
                    ToolsMenuList(
                        sections = sections,
                        encrypted = encrypted,
                        hasRecognizedText = hasRecognizedText,
                        onSelect = { selected ->
                            if (selected == ToolId.CropMargins) {
                                onDismiss()
                                reader.onCropMargins()
                            } else {
                                chosen = selected
                            }
                        },
                    )
                } else {
                    if (tool.savesFirst && opened.edits.unsaved) {
                        Text(
                            stringResource(Res.string.unsaved_saved_first),
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                    when (tool) {
                        ToolId.Export -> ExportToolView(
                            document = document,
                            currentPage = currentPage,
                            progress = progress,
                            onBack = { chosen = null },
                            onExport = host.onExport,
                        )
                        ToolId.MergePdfs -> MergePdfsToolView(
                            document = document,
                            progress = progress,
                            onBack = { chosen = null },
                            onMerge = host.onMerge,
                        )
                        ToolId.SplitPdf -> SplitPdfToolView(
                            document = document,
                            progress = progress,
                            onBack = { chosen = null },
                            onSplit = host.onSplit,
                        )
                        ToolId.CompareFiles -> CompareFilesToolView(
                            document = document,
                            progress = progress,
                            compared = host.compared(),
                            comparing = host.comparing(),
                            onCompare = host.onCompare,
                            onForget = host.onCompareForget,
                            onSaveReport = host.onCompareReport,
                            onJump = { page, y ->
                                onDismiss()
                                reader.onJump(page, y)
                            },
                            onBack = {
                                host.onCompareForget()
                                chosen = null
                            },
                        )
                        ToolId.CropMargins -> {}
                        ToolId.PagesPerSheet -> PagesPerSheetToolView(
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.CutPages -> CutPagesToolView(
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.Poster -> PosterToolView(
                            document = document,
                            currentPage = currentPage,
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.NumberPages -> NumberPagesToolView(
                            document = document,
                            currentPage = currentPage,
                            onApply = reader.onNumberPages,
                            onRemove = reader.onRemoveNumbering,
                            onDone = onDismiss,
                            onBack = { chosen = null },
                        )
                        ToolId.AddWatermark -> AddWatermarkToolView(
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.AddBatesNumbers -> AddBatesNumbersToolView(
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.RecognizeText -> RecognizeTextToolView(
                            document = document,
                            currentPage = currentPage,
                            defaultLanguage = reader.ocrLanguage,
                            onRecognize = reader.onRecognizeText,
                            onDone = onDismiss,
                            onBack = { chosen = null },
                        )
                        ToolId.RemoveRecognizedText -> RemoveRecognizedTextToolView(
                            document = document,
                            currentPage = currentPage,
                            onRemove = reader.onRemoveRecognizedText,
                            onDone = onDismiss,
                            onBack = { chosen = null },
                        )
                        ToolId.Compress -> CompressToolView(
                            recolorAvailable = documents.recolorAvailable,
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.Flatten -> FlattenToolView(
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.Repair -> RepairToolView(
                            opened = opened,
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.ProtectWithPassword -> ProtectToolView(
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.RemovePassword -> RemovePasswordToolView(
                            opened = opened,
                            progress = progress,
                            onBack = { chosen = null },
                            onRun = host.onRewrite,
                        )
                        ToolId.SignWithCertificate -> SignWithCertificateToolView(
                            progress = progress,
                            onBack = { chosen = null },
                            onSign = host.onSign,
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun ToolsMenuList(
    sections: List<ToolSection>,
    encrypted: Boolean,
    hasRecognizedText: Boolean,
    onSelect: (ToolId) -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(16.dp)) {
        sections.forEach { section ->
            Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
                Text(
                    stringResource(section.group.title),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.padding(bottom = 4.dp),
                )
                section.tools.forEachIndexed { index, tool ->
                    val enabled = when (tool) {
                        ToolId.RemoveRecognizedText -> hasRecognizedText
                        ToolId.RemovePassword -> encrypted
                        else -> true
                    }
                    val detailRes = if (tool == ToolId.RemoveRecognizedText && !hasRecognizedText) {
                        Res.string.remove_ocr_none_available
                    } else {
                        tool.detail
                    }
                    SegmentedListItem(
                        onClick = { onSelect(tool) },
                        enabled = enabled,
                        shapes = ListItemDefaults.segmentedShapes(index = index, count = section.tools.size),
                        colors = ListItemDefaults.segmentedColors(),
                        leadingContent = {
                            Icon(painterResource(tool.icon), contentDescription = null)
                        },
                        supportingContent = {
                            Text(stringResource(detailRes))
                        },
                        trailingContent = {
                            Icon(painterResource(Res.drawable.ic_chevron_right), contentDescription = null)
                        },
                    ) {
                        Text(stringResource(tool.title))
                    }
                }
            }
        }
    }
}

private enum class CompressPreset(
    val label: StringResource,
    val detail: StringResource,
    val compression: Compression?,
) {
    Lossless(Res.string.lossless, Res.string.lossless_detail, Compression.Lossless),
    Balanced(Res.string.balanced, Res.string.balanced_detail, Compression.Balanced),
    Smallest(Res.string.smallest, Res.string.smallest_detail, Compression.Smallest),
    Custom(Res.string.compress_custom, Res.string.compress_custom_detail, null),
}

private val GarbageDescriptions = listOf(
    Res.string.compress_garbage_0,
    Res.string.compress_garbage_1,
    Res.string.compress_garbage_2,
    Res.string.compress_garbage_3,
    Res.string.compress_garbage_4,
)

private fun presetCustomDefaults(preset: CompressPreset): CustomCompress = when (preset) {
    CompressPreset.Lossless -> CustomCompress(garbage = 3, objectStreams = true)
    CompressPreset.Balanced -> CustomCompress(garbage = 3, objectStreams = true, cleanContent = true, imageDpi = 150, jpegQuality = 75)
    CompressPreset.Smallest -> CustomCompress(
        garbage = 4,
        objectStreams = true,
        maxEffort = true,
        cleanContent = true,
        sanitize = true,
        imageDpi = 100,
        jpegQuality = 50,
    )
    CompressPreset.Custom -> CustomCompress(garbage = 3, objectStreams = true, cleanContent = true, imageDpi = 150, jpegQuality = 75)
}

/** Compress tool with Lossless / Balanced / Smallest / Custom + capability-gated Grayscale */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun CompressToolView(
    recolorAvailable: Boolean,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var preset by remember { mutableStateOf(CompressPreset.Balanced) }
    var grayscale by remember { mutableStateOf(false) }

    // Custom compression controls (initialized from Balanced)
    var garbage by remember { mutableIntStateOf(3) }
    var objectStreams by remember { mutableStateOf(true) }
    var maxEffort by remember { mutableStateOf(false) }
    var cleanContent by remember { mutableStateOf(true) }
    var sanitize by remember { mutableStateOf(false) }
    var subsetFonts by remember { mutableStateOf(false) }
    var downsample by remember { mutableStateOf(true) }
    var imageDpi by remember { mutableFloatStateOf(150f) }
    var recompress by remember { mutableStateOf(true) }
    var jpegQuality by remember { mutableFloatStateOf(75f) }

    fun applyPresetToCustom(next: CompressPreset) {
        if (next != CompressPreset.Custom) {
            val d = presetCustomDefaults(next)
            garbage = d.garbage
            objectStreams = d.objectStreams
            maxEffort = d.maxEffort
            cleanContent = d.cleanContent
            sanitize = d.sanitize
            subsetFonts = d.subsetFonts
            downsample = d.imageDpi > 0
            if (d.imageDpi > 0) imageDpi = d.imageDpi.toFloat()
            recompress = d.jpegQuality > 0
            if (d.jpegQuality > 0) jpegQuality = d.jpegQuality.toFloat()
        }
        preset = next
    }

    Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
        CompressPreset.entries.forEachIndexed { index, entry ->
            SegmentedListItem(
                selected = preset == entry,
                onClick = { applyPresetToCustom(entry) },
                enabled = !running,
                shapes = ListItemDefaults.segmentedShapes(index = index, count = CompressPreset.entries.size),
                colors = ListItemDefaults.segmentedColors(),
                leadingContent = { RadioButton(selected = preset == entry, onClick = null) },
                supportingContent = { Text(stringResource(entry.detail)) },
            ) {
                Text(stringResource(entry.label))
            }
        }
    }

    if (recolorAvailable) {
        SwitchRow(
            Res.string.compress_grayscale,
            Res.string.compress_grayscale_detail,
            checked = grayscale,
            onChange = { if (!running) grayscale = it },
        )
    }

    AnimatedVisibility(preset == CompressPreset.Custom, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            SliderRow(
                label = stringResource(Res.string.compress_garbage),
                detail = stringResource(GarbageDescriptions[garbage.coerceIn(0, 4)]),
                valueText = garbage.toString(),
                value = garbage.toFloat(),
                valueRange = 0f..4f,
                steps = 3,
                onValueChange = { garbage = it.roundToInt().coerceIn(0, 4) },
                enabled = !running,
            )
            SwitchRow(Res.string.compress_object_streams, Res.string.compress_object_streams_detail, objectStreams) { if (!running) objectStreams = it }
            SwitchRow(Res.string.compress_max_effort, Res.string.compress_max_effort_detail, maxEffort) { if (!running) maxEffort = it }
            SwitchRow(Res.string.compress_clean_content, Res.string.compress_clean_content_detail, cleanContent) { if (!running) cleanContent = it }
            SwitchRow(Res.string.compress_sanitize, Res.string.compress_sanitize_detail, sanitize) { if (!running) sanitize = it }
            SwitchRow(Res.string.compress_subset_fonts, Res.string.compress_subset_fonts_detail, subsetFonts) { if (!running) subsetFonts = it }

            SwitchRow(Res.string.compress_downsample, Res.string.compress_downsample_detail, downsample) { if (!running) downsample = it }
            AnimatedVisibility(downsample, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
                SliderRow(
                    label = stringResource(Res.string.export_resolution),
                    valueText = stringResource(Res.string.tool_dpi_value, imageDpi.roundToInt()),
                    value = imageDpi,
                    valueRange = 36f..600f,
                    onValueChange = { imageDpi = ((it / 12f).roundToInt() * 12).toFloat().coerceIn(36f, 600f) },
                    enabled = !running,
                )
            }

            SwitchRow(Res.string.compress_recompress, Res.string.compress_recompress_detail, recompress) { if (!running) recompress = it }
            AnimatedVisibility(recompress, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
                SliderRow(
                    label = stringResource(Res.string.compress_quality),
                    valueText = jpegQuality.roundToInt().toString(),
                    value = jpegQuality,
                    valueRange = 1f..100f,
                    onValueChange = { jpegQuality = it.roundToInt().toFloat().coerceIn(1f, 100f) },
                    enabled = !running,
                )
            }
        }
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.Compress.action),
        enabled = !running,
        running = running,
        onBack = onBack,
        onAction = {
            val useGrayscale = recolorAvailable && grayscale
            val rewrite = if (preset == CompressPreset.Custom || useGrayscale) {
                val base = if (preset == CompressPreset.Custom) {
                    CustomCompress(
                        garbage = garbage,
                        objectStreams = objectStreams,
                        maxEffort = maxEffort,
                        cleanContent = cleanContent,
                        sanitize = sanitize,
                        subsetFonts = subsetFonts,
                        imageDpi = if (downsample) imageDpi.roundToInt() else 0,
                        jpegQuality = if (recompress) jpegQuality.roundToInt() else 0,
                        grayscale = useGrayscale,
                    )
                } else {
                    presetCustomDefaults(preset).copy(grayscale = useGrayscale)
                }
                Rewrite(customCompress = base)
            } else {
                Rewrite(compression = preset.compression ?: Compression.Balanced)
            }
            onRun(ToolRun(ToolId.Compress, rewrite))
        },
    )
}

/** Flatten tool: bake annotations and/or form fields into page content */
@Composable
private fun FlattenToolView(
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var annots by remember { mutableStateOf(true) }
    var fields by remember { mutableStateOf(true) }

    Text(
        stringResource(Res.string.flatten_note),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    SwitchRow(Res.string.flatten_annotations, Res.string.flatten_annotations_detail, annots) { if (!running) annots = it }
    SwitchRow(Res.string.form_fields, Res.string.flatten_fields_detail, fields) { if (!running) fields = it }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.Flatten.action),
        enabled = !running && (annots || fields),
        running = running,
        onBack = onBack,
        onAction = { onRun(ToolRun(ToolId.Flatten, Rewrite(flattenAnnots = annots, flattenFields = fields))) },
    )
}

/** Repair tool with `needsRepair` diagnostic status matching GTK `tools/repair.zig` */
@Composable
private fun RepairToolView(
    opened: Opened,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var redraw by remember { mutableStateOf(false) }
    val damaged by produceState<Boolean?>(null, opened.document) {
        value = try {
            opened.document.needsRepair()
        } catch (_: IOException) {
            null
        }
    }

    damaged?.let { isDamaged ->
        Surface(
            shape = MaterialTheme.shapes.large,
            color = if (isDamaged) MaterialTheme.colorScheme.errorContainer else MaterialTheme.colorScheme.secondaryContainer,
            contentColor = if (isDamaged) MaterialTheme.colorScheme.onErrorContainer else MaterialTheme.colorScheme.onSecondaryContainer,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Row(
                Modifier.padding(horizontal = 16.dp, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                Icon(
                    painterResource(if (isDamaged) Res.drawable.ic_healing else Res.drawable.ic_check),
                    contentDescription = null,
                )
                Column {
                    Text(
                        stringResource(if (isDamaged) Res.string.repair_status_damaged else Res.string.repair_status_intact),
                        style = MaterialTheme.typography.titleSmall,
                    )
                    Text(
                        stringResource(if (isDamaged) Res.string.repair_status_damaged_detail else Res.string.repair_status_intact_detail),
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
            }
        }
    }

    SwitchRow(Res.string.redraw_fields, Res.string.redraw_fields_detail, redraw) { if (!running) redraw = it }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.Repair.action),
        enabled = !running && ((damaged != false) || redraw),
        running = running,
        onBack = onBack,
        onAction = { onRun(ToolRun(ToolId.Repair, Rewrite(redrawFields = redraw))) },
    )
}

/** Protect with Password tool matching GTK `tools/password.zig` */
@Composable
private fun ProtectToolView(
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var require by remember { mutableStateOf(true) }
    var restrict by remember { mutableStateOf(false) }
    var print by remember { mutableStateOf(true) }
    var copy by remember { mutableStateOf(true) }
    var edit by remember { mutableStateOf(false) }
    val password = remember { TextFieldState() }
    val confirm = remember { TextFieldState() }
    val owner = remember { TextFieldState() }

    val mismatch = require && confirm.text.isNotEmpty() && password.text.toString() != confirm.text.toString()
    val sameAsOpening = require && owner.text.isNotEmpty() && owner.text.toString() == password.text.toString()
    val ready = !running && (require || restrict) &&
        (!require || (password.text.isNotEmpty() && password.text.toString() == confirm.text.toString())) &&
        (!restrict || (owner.text.isNotEmpty() && !sameAsOpening))

    SwitchRow(Res.string.require_password, Res.string.require_password_detail, require) { if (!running) require = it }
    AnimatedVisibility(require, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            OutlinedSecureTextField(password, Modifier.fillMaxWidth(), enabled = !running, label = { Text(stringResource(Res.string.password)) })
            OutlinedSecureTextField(
                confirm,
                Modifier.fillMaxWidth(),
                enabled = !running,
                label = { Text(stringResource(Res.string.confirm_password)) },
                isError = mismatch,
                supportingText = if (mismatch) ({ Text(stringResource(Res.string.passwords_differ)) }) else null,
            )
        }
    }

    SwitchRow(Res.string.restrict_permissions, Res.string.restrict_permissions_detail, restrict) { if (!running) restrict = it }
    AnimatedVisibility(restrict, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            SwitchRow(Res.string.allow_printing, checked = print) { if (!running) print = it }
            SwitchRow(Res.string.allow_copying, Res.string.allow_copying_detail, copy) { if (!running) copy = it }
            SwitchRow(Res.string.allow_editing, Res.string.allow_editing_detail, edit) { if (!running) edit = it }
            OutlinedSecureTextField(
                owner,
                Modifier.fillMaxWidth(),
                enabled = !running,
                label = { Text(stringResource(Res.string.permissions_password)) },
                isError = sameAsOpening,
                supportingText = {
                    Text(stringResource(if (sameAsOpening) Res.string.permissions_password_same else Res.string.permissions_password_detail))
                },
            )
        }
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.ProtectWithPassword.action),
        enabled = ready,
        running = running,
        onBack = onBack,
        onAction = {
            val ownerText = owner.text.toString().ifEmpty { null }
            onRun(
                ToolRun(
                    ToolId.ProtectWithPassword,
                    Rewrite(
                        password = PasswordChange.Set,
                        userPassword = if (require) password.text.toString() else null,
                        ownerPassword = if (restrict) ownerText else null,
                        denyPrint = restrict && !print,
                        denyCopy = restrict && !copy,
                        denyEdit = restrict && !edit,
                    ),
                ),
            )
        },
    )
}

/** Remove Password tool: prompts for owner password only when `!isUnrestricted()` */
@Composable
private fun RemovePasswordToolView(
    opened: Opened,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onRun: (ToolRun) -> Unit,
) {
    val running = progress == ToolProgress.Running
    val owner = remember { TextFieldState() }
    val unrestricted by produceState<Boolean?>(null, opened.document) {
        value = try {
            opened.document.isUnrestricted()
        } catch (_: IOException) {
            false
        }
    }

    if (unrestricted == true) {
        Text(
            stringResource(Res.string.remove_password_unrestricted),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    } else {
        OutlinedSecureTextField(
            owner,
            Modifier.fillMaxWidth(),
            enabled = !running,
            label = { Text(stringResource(Res.string.owner_password)) },
            supportingText = { Text(stringResource(Res.string.owner_password_detail)) },
        )
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(ToolId.RemovePassword.action),
        enabled = !running && (unrestricted == true || owner.text.isNotEmpty() || unrestricted == null),
        running = running,
        onBack = onBack,
        onAction = {
            val ownerText = if (unrestricted == true) null else owner.text.toString().ifEmpty { null }
            onRun(ToolRun(ToolId.RemovePassword, Rewrite(password = PasswordChange.Remove), ownerText))
        },
    )
}
