package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.core.Comparison
import io.arrufat.trapezist.core.NumberStyle
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.reader.tools.AddBatesNumbersToolView
import io.arrufat.trapezist.reader.tools.AddWatermarkToolView
import io.arrufat.trapezist.reader.tools.CompareFilesToolView
import io.arrufat.trapezist.reader.tools.CompareRequest
import io.arrufat.trapezist.reader.tools.Compared
import io.arrufat.trapezist.reader.tools.CompressToolView
import io.arrufat.trapezist.reader.tools.CutPagesToolView
import io.arrufat.trapezist.reader.tools.ExportRequest
import io.arrufat.trapezist.reader.tools.ExportToolView
import io.arrufat.trapezist.reader.tools.FlattenToolView
import io.arrufat.trapezist.reader.tools.MergePdfsToolView
import io.arrufat.trapezist.reader.tools.MergeRequest
import io.arrufat.trapezist.reader.tools.NumberPagesToolView
import io.arrufat.trapezist.reader.tools.PagesPerSheetToolView
import io.arrufat.trapezist.reader.tools.PosterToolView
import io.arrufat.trapezist.reader.tools.ProtectToolView
import io.arrufat.trapezist.reader.tools.RecognizeTextToolView
import io.arrufat.trapezist.reader.tools.RemovePasswordToolView
import io.arrufat.trapezist.reader.tools.RemoveRecognizedTextToolView
import io.arrufat.trapezist.reader.tools.RepairToolView
import io.arrufat.trapezist.reader.tools.SignRequest
import io.arrufat.trapezist.reader.tools.SignWithCertificateToolView
import io.arrufat.trapezist.reader.tools.SplitPdfToolView
import io.arrufat.trapezist.reader.tools.SplitRequest
import io.arrufat.trapezist.resources.*
import kotlinx.io.IOException
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Logical groups of the Tools menu in display order. */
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
 * Document tool descriptors. [suffix] is suggested for copy-writing tools (`null` for in-place
 * tools); [savesFirst] indicates whether unsaved edits must be saved before execution.
 */
enum class ToolId(
    val group: ToolGroup,
    val title: StringResource,
    val detail: StringResource,
    val action: StringResource,
    val icon: DrawableResource,
    val pdfOnly: Boolean = true,
    val suffix: String? = null,
    val savesFirst: Boolean = true,
) {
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

/** One grouped section of the Tools menu. */
data class ToolSection(val group: ToolGroup, val tools: List<ToolId>)

/** Catalog of all tool sections with format and capability visibility filtering. */
object ToolSections {
    val all: List<ToolSection> = ToolGroup.entries.map { group ->
        ToolSection(group, ToolId.entries.filter { it.group == group })
    }

    /** Filters sections by document format and platform OCR/signing capabilities. */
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

/** Rewrite tool invocation with optional [password] (owner password when removing restrictions). */
class ToolRun(val tool: ToolId, val rewrite: Rewrite, val password: String? = null)

/** Progress state for an asynchronous copy-writing tool run. */
sealed interface ToolProgress {
    data object Running : ToolProgress
    data class Failed(val message: String?) : ToolProgress
}

/** Host callbacks executing copy-writing, comparison, and certificate-signing tools. */
class ToolsHost(
    val onRewrite: (ToolRun) -> Unit,
    val onExport: (ExportRequest) -> Unit,
    val onMerge: (MergeRequest) -> Unit,
    val onSplit: (SplitRequest) -> Unit,
    val compared: () -> Compared?,
    val comparing: () -> Boolean,
    val onCompare: (CompareRequest) -> Unit,
    val onCompareForget: () -> Unit,
    val onCompareReport: (Comparison) -> Unit,
    val onSign: (SignRequest) -> Unit,
)

/** Reader-local callbacks for in-place tools and comparison jump navigation. */
internal class ReaderToolsCallbacks(
    val onCropMargins: () -> Unit,
    val onJump: (page: Int, y: Float) -> Unit,
    val onNumberPages: suspend (page: Int, style: NumberStyle, prefix: String, start: Int) -> Unit,
    val onRemoveNumbering: suspend (page: Int) -> Unit,
    val onRecognizeText: suspend (pages: IntArray, language: String, skipText: Boolean, onProgress: (done: Int) -> Unit) -> Int,
    val onRemoveRecognizedText: suspend (pages: IntArray) -> Int,
    val ocrLanguage: String,
)

/** Bottom sheet listing document tools and routing to each tool's configuration view. */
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
                        leadingContent = { Icon(painterResource(tool.icon), contentDescription = null) },
                        supportingContent = { Text(stringResource(detailRes)) },
                        trailingContent = { Icon(painterResource(Res.drawable.ic_chevron_right), contentDescription = null) },
                    ) {
                        Text(stringResource(tool.title))
                    }
                }
            }
        }
    }
}
