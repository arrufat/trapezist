package io.arrufat.trapezist.reader.tools

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.AssistChip
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Text
import io.arrufat.trapezist.Tooltip
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.core.CompareChange
import io.arrufat.trapezist.core.CompareResult
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.reader.Choice
import io.arrufat.trapezist.reader.ConnectedChoices
import io.arrufat.trapezist.reader.Section
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.rememberOpenDocument
import io.arrufat.trapezist.rememberOpenDocuments
import io.arrufat.trapezist.resources.*
import kotlinx.coroutines.launch
import kotlinx.io.IOException
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** A document entry in the Merge PDFs list */
sealed interface MergeSource {
    /** The currently open PDF */
    data class OpenDocument(val label: String) : MergeSource

    /** Another PDF picked from the platform */
    data class External(val place: Place, val label: String) : MergeSource
}

/** Ordered list of PDFs to merge */
class MergeRequest(val sources: List<MergeSource>) {
    val usesOpenDocument: Boolean get() = sources.any { it is MergeSource.OpenDocument }
}

/** Split PDF parameters */
class SplitRequest(val mode: SplitMode)

/** One side of a PDF comparison */
sealed interface CompareSide {
    data class OpenDocument(val label: String) : CompareSide
    data class External(val place: Place, val label: String) : CompareSide
}

/** Two PDF versions to compare */
class CompareRequest(
    val old: CompareSide,
    val new: CompareSide,
    val oldPassword: String? = null,
    val newPassword: String? = null,
) {
    val usesOpenDocument: Boolean get() = old is CompareSide.OpenDocument || new is CompareSide.OpenDocument
}

/** Readable file label from a platform [Place] */
internal fun placeDisplayName(place: Place): String {
    val key = place.key
    val stripped = if (key.startsWith("picked:")) {
        val secondColon = key.indexOf(':', startIndex = "picked:".length)
        if (secondColon >= 0) key.substring(secondColon + 1) else key
    } else {
        key
    }
    val afterSlash = stripped.substringAfterLast('/')
    val decoded = afterSlash.replace("%20", " ").replace("%2F", "/").replace("%3A", ":")
    return decoded.substringAfterLast('/').substringAfterLast(':').ifBlank { key }
}

/** Merge PDFs tool: starts with open document, add more PDFs, reorder, remove, merge */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun MergePdfsToolView(
    document: Document,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onMerge: (MergeRequest) -> Unit,
) {
    val running = progress == ToolProgress.Running
    val openLabel = "${document.name}.pdf"
    val items = remember(document) { mutableStateListOf<MergeSource>(MergeSource.OpenDocument(openLabel)) }
    val addPdfs = rememberOpenDocuments { places ->
        places.forEach { place ->
            items += MergeSource.External(place, placeDisplayName(place))
        }
    }

    Text(
        stringResource(Res.string.merge_order_hint),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
        items.forEachIndexed { index, item ->
            val title = when (item) {
                is MergeSource.OpenDocument -> item.label
                is MergeSource.External -> item.label
            }
            val supporting = if (item is MergeSource.OpenDocument) stringResource(Res.string.merge_current_doc) else null
            SegmentedListItem(
                onClick = {},
                enabled = !running,
                shapes = ListItemDefaults.segmentedShapes(index = index, count = items.size),
                colors = ListItemDefaults.segmentedColors(),
                leadingContent = {
                    Icon(painterResource(Res.drawable.ic_description), contentDescription = null)
                },
                supportingContent = supporting?.let { s -> { Text(s) } },
                trailingContent = {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Tooltip(Res.string.move_up) {
                            IconButton(
                                onClick = {
                                    val moved = items.removeAt(index)
                                    items.add(index - 1, moved)
                                },
                                enabled = !running && index > 0,
                                shapes = IconButtonDefaults.shapes(),
                            ) {
                                Icon(painterResource(Res.drawable.ic_keyboard_arrow_up), contentDescription = stringResource(Res.string.move_up))
                            }
                        }
                        Tooltip(Res.string.move_down) {
                            IconButton(
                                onClick = {
                                    val moved = items.removeAt(index)
                                    items.add(index + 1, moved)
                                },
                                enabled = !running && index < items.lastIndex,
                                shapes = IconButtonDefaults.shapes(),
                            ) {
                                Icon(painterResource(Res.drawable.ic_keyboard_arrow_down), contentDescription = stringResource(Res.string.move_down))
                            }
                        }
                        Tooltip(Res.string.merge_remove_file) {
                            IconButton(
                                onClick = { items.removeAt(index) },
                                enabled = !running && items.size > 1,
                                shapes = IconButtonDefaults.shapes(),
                            ) {
                                Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.merge_remove_file))
                            }
                        }
                    }
                },
            ) {
                Text(title, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
            }
        }
    }

    OutlinedButton(
        onClick = addPdfs,
        enabled = !running,
        shapes = ButtonDefaults.shapes(),
        modifier = Modifier.fillMaxWidth(),
    ) {
        Icon(painterResource(Res.drawable.ic_add), contentDescription = null, modifier = Modifier.size(18.dp))
        Spacer(Modifier.size(8.dp))
        Text(stringResource(Res.string.merge_add_pdfs))
    }

    if (items.size < 2) {
        Text(
            stringResource(Res.string.merge_need_two),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_merge_action),
        enabled = !running && items.size >= 2,
        running = running,
        onBack = onBack,
        onAction = { onMerge(MergeRequest(items.toList())) },
    )
}

private enum class SplitChoice { Range, EveryN, EachPage }

private val SplitChoices = listOf(
    Choice(SplitChoice.Range, Res.string.split_range),
    Choice(SplitChoice.EveryN, Res.string.split_every_n),
    Choice(SplitChoice.EachPage, Res.string.split_each_page),
)

/** Split PDF tool: page range, every N pages, or one PDF per page */
@Composable
internal fun SplitPdfToolView(
    document: Document,
    progress: ToolProgress?,
    onBack: () -> Unit,
    onSplit: (SplitRequest) -> Unit,
) {
    val running = progress == ToolProgress.Running
    val pageCount = maxOf(1, document.pageCount)
    var choice by remember { mutableStateOf(SplitChoice.Range) }
    var rangeText by remember { mutableStateOf(if (pageCount > 1) "1-$pageCount" else "1") }
    var everyN by remember { mutableIntStateOf(minOf(2, pageCount)) }

    val parsedRange = remember(rangeText, pageCount) { parsePageRange(rangeText, pageCount) }
    val valid = when (choice) {
        SplitChoice.Range -> parsedRange != null
        SplitChoice.EveryN -> everyN in 1..pageCount
        SplitChoice.EachPage -> pageCount >= 1
    }

    Section(Res.string.split_method) {
        ConnectedChoices(SplitChoices, choice) { if (!running) choice = it }
    }

    AnimatedVisibility(choice == SplitChoice.Range, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        OutlinedTextField(
            value = rangeText,
            onValueChange = { rangeText = it },
            enabled = !running,
            singleLine = true,
            label = { Text(stringResource(Res.string.tool_range_label)) },
            isError = parsedRange == null && rangeText.isNotBlank(),
            supportingText = if (parsedRange == null && rangeText.isNotBlank()) {
                { Text(stringResource(Res.string.tool_range_invalid, pageCount)) }
            } else {
                null
            },
            modifier = Modifier.fillMaxWidth(),
        )
    }

    AnimatedVisibility(choice == SplitChoice.EveryN, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            StepperRow(
                label = stringResource(Res.string.split_pages_per_file),
                value = everyN,
                range = 1..pageCount,
                onValueChange = { everyN = it },
                enabled = !running,
            )
            val parts = (pageCount + everyN - 1) / everyN
            Text(
                stringResource(Res.string.split_multi_note, parts),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }

    AnimatedVisibility(choice == SplitChoice.EachPage, enter = expandVertically() + fadeIn(), exit = shrinkVertically() + fadeOut()) {
        Text(
            stringResource(Res.string.split_multi_note, pageCount),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_split_action),
        enabled = !running && valid,
        running = running,
        onBack = onBack,
        onAction = {
            val mode = when (choice) {
                SplitChoice.Range -> SplitMode.Range(parsedRange ?: return@ToolActionRow)
                SplitChoice.EveryN -> SplitMode.EveryN(everyN)
                SplitChoice.EachPage -> SplitMode.EachPage
            }
            onSplit(SplitRequest(mode))
        },
    )
}

/** Compare Files tool: choose Old/New, swap, analyze inline with tap-to-jump diff list, and save PDF report */
@OptIn(ExperimentalMaterial3ExpressiveApi::class, ExperimentalLayoutApi::class)
@Composable
internal fun CompareFilesToolView(
    document: Document,
    progress: ToolProgress?,
    onAnalyze: suspend (CompareRequest) -> CompareResult,
    onSaveReport: (CompareRequest) -> Unit,
    onJump: (page: Int, y: Float) -> Unit,
    onBack: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    val openSide = remember(document) { CompareSide.OpenDocument("${document.name}.pdf") }
    var oldSide by remember(document) { mutableStateOf<CompareSide?>(null) }
    var newSide by remember(document) { mutableStateOf<CompareSide?>(openSide) }
    val oldPassword = remember { TextFieldState() }
    val newPassword = remember { TextFieldState() }
    var showPasswords by remember { mutableStateOf(false) }

    var analyzing by remember { mutableStateOf(false) }
    var analysisError by remember { mutableStateOf<String?>(null) }
    var result by remember { mutableStateOf<CompareResult?>(null) }

    val running = analyzing || progress == ToolProgress.Running

    val pickOld = rememberOpenDocument { place ->
        oldSide = CompareSide.External(place, placeDisplayName(place))
        result = null
        analysisError = null
    }
    val pickNew = rememberOpenDocument { place ->
        newSide = CompareSide.External(place, placeDisplayName(place))
        result = null
        analysisError = null
    }

    fun currentRequest(): CompareRequest? {
        val old = oldSide ?: return null
        val new = newSide ?: return null
        return CompareRequest(
            old = old,
            new = new,
            oldPassword = oldPassword.text.toString().ifEmpty { null },
            newPassword = newPassword.text.toString().ifEmpty { null },
        )
    }

    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(
            stringResource(Res.string.compare_hint),
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.weight(1f),
        )
        Tooltip(Res.string.compare_swap) {
            IconButton(
                onClick = {
                    val tmp = oldSide
                    oldSide = newSide
                    newSide = tmp
                    result = null
                    analysisError = null
                },
                enabled = !running && (oldSide != null || newSide != null),
                shapes = IconButtonDefaults.shapes(),
            ) {
                Icon(painterResource(Res.drawable.ic_swap_horiz), contentDescription = stringResource(Res.string.compare_swap))
            }
        }
    }

    Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
        val sides = listOf(
            Triple(Res.string.compare_old_version, oldSide, pickOld),
            Triple(Res.string.compare_new_version, newSide, pickNew),
        )
        sides.forEachIndexed { index, (labelRes, side, pick) ->
            val fileText = when (side) {
                is CompareSide.OpenDocument -> "${side.label} (${stringResource(Res.string.merge_current_doc)})"
                is CompareSide.External -> side.label
                null -> stringResource(Res.string.compare_no_file)
            }
            SegmentedListItem(
                onClick = pick,
                enabled = !running,
                shapes = ListItemDefaults.segmentedShapes(index = index, count = sides.size),
                colors = ListItemDefaults.segmentedColors(),
                supportingContent = { Text(fileText, maxLines = 1, overflow = TextOverflow.MiddleEllipsis) },
                trailingContent = { Text(stringResource(Res.string.compare_choose), color = MaterialTheme.colorScheme.primary) },
            ) {
                Text(stringResource(labelRes))
            }
        }
    }

    if (showPasswords) {
        if (oldSide is CompareSide.External) {
            OutlinedSecureTextField(
                oldPassword,
                Modifier.fillMaxWidth(),
                label = { Text(stringResource(Res.string.compare_old_password)) },
            )
        }
        if (newSide is CompareSide.External) {
            OutlinedSecureTextField(
                newPassword,
                Modifier.fillMaxWidth(),
                label = { Text(stringResource(Res.string.compare_new_password)) },
            )
        }
    }

    if (analyzing) LinearWavyProgressIndicator(Modifier.fillMaxWidth())
    analysisError?.let { msg ->
        Text(msg, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.error)
    }
    ToolStatusBar(progress)

    // Interactive diff results
    result?.let { res ->
        CompareResultSection(
            result = res,
            openIsOld = oldSide is CompareSide.OpenDocument,
            openIsNew = newSide is CompareSide.OpenDocument,
            pageCount = document.pageCount,
            running = running,
            onJump = onJump,
            onSaveReport = { currentRequest()?.let(onSaveReport) },
        )
    }

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_compare_action),
        enabled = !running && oldSide != null && newSide != null,
        running = running,
        onBack = onBack,
        onAction = {
            val req = currentRequest() ?: return@ToolActionRow
            analyzing = true
            analysisError = null
            scope.launch {
                try {
                    result = onAnalyze(req)
                } catch (e: IOException) {
                    if (e.message?.contains("password", ignoreCase = true) == true) showPasswords = true
                    analysisError = e.message ?: "Comparison failed"
                } catch (e: IllegalArgumentException) {
                    analysisError = e.message ?: "Comparison failed"
                } finally {
                    analyzing = false
                }
            }
        },
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class, ExperimentalLayoutApi::class)
@Composable
private fun CompareResultSection(
    result: CompareResult,
    openIsOld: Boolean,
    openIsNew: Boolean,
    pageCount: Int,
    running: Boolean,
    onJump: (page: Int, y: Float) -> Unit,
    onSaveReport: () -> Unit,
) {
    val summary = result.summary
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        if (summary.identical) {
            Text(
                stringResource(Res.string.compare_identical),
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.primary,
            )
        } else {
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                if (summary.inserted > 0) {
                    AssistChip(onClick = {}, label = { Text(stringResource(Res.string.compare_summary_inserted, summary.inserted)) })
                }
                if (summary.deleted > 0) {
                    AssistChip(onClick = {}, label = { Text(stringResource(Res.string.compare_summary_deleted, summary.deleted)) })
                }
                if (summary.replaced > 0) {
                    AssistChip(onClick = {}, label = { Text(stringResource(Res.string.compare_summary_replaced, summary.replaced)) })
                }
                if (summary.pagesAdded > 0) {
                    AssistChip(onClick = {}, label = { Text(stringResource(Res.string.compare_summary_pages_added, summary.pagesAdded)) })
                }
                if (summary.pagesRemoved > 0) {
                    AssistChip(onClick = {}, label = { Text(stringResource(Res.string.compare_summary_pages_removed, summary.pagesRemoved)) })
                }
            }
        }

        FilledTonalButton(
            onClick = onSaveReport,
            enabled = !running && !summary.identical,
            shapes = ButtonDefaults.shapes(),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Icon(painterResource(Res.drawable.ic_download), contentDescription = null, modifier = Modifier.size(18.dp))
            Spacer(Modifier.size(8.dp))
            Text(stringResource(Res.string.compare_save_report))
        }

        if (result.changes.isNotEmpty()) {
            val canJump = openIsOld || openIsNew
            if (canJump) {
                Text(
                    stringResource(Res.string.compare_tap_to_jump),
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            val shown = result.changes.take(100)
            Column(
                modifier = Modifier.fillMaxWidth(),
                verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap),
            ) {
                shown.forEachIndexed { index, change ->
                    val kindLabel = when (change.kind) {
                        CompareChange.KIND_INSERT -> stringResource(Res.string.compare_kind_insert)
                        CompareChange.KIND_DELETE -> stringResource(Res.string.compare_kind_delete)
                        else -> stringResource(Res.string.compare_kind_replace)
                    }
                    val targetPage = when {
                        openIsNew && change.newPage in 0 until pageCount -> change.newPage
                        openIsOld && change.oldPage in 0 until pageCount -> change.oldPage
                        openIsNew && change.oldPage in 0 until pageCount -> change.oldPage
                        openIsOld && change.newPage in 0 until pageCount -> change.newPage
                        else -> -1
                    }
                    val displayPage = when {
                        change.newPage >= 0 -> change.newPage + 1
                        change.oldPage >= 0 -> change.oldPage + 1
                        else -> 1
                    }
                    SegmentedListItem(
                        onClick = { if (targetPage >= 0) onJump(targetPage, change.y.coerceAtLeast(0f)) },
                        enabled = !running && targetPage >= 0,
                        shapes = ListItemDefaults.segmentedShapes(index = index, count = shown.size),
                        colors = ListItemDefaults.segmentedColors(),
                        overlineContent = { Text("$kindLabel · ${stringResource(Res.string.page_n, displayPage)}") },
                    ) {
                        Text(change.label.ifBlank { kindLabel }, maxLines = 2, overflow = TextOverflow.Ellipsis)
                    }
                }
            }
        }
    }
}
