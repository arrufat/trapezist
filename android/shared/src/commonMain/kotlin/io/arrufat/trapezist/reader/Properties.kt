package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.PrimaryTabRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Tab
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.core.AttachmentInfo
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.FontInfo
import io.arrufat.trapezist.rememberPickFile
import io.arrufat.trapezist.resources.*
import kotlin.math.abs
import kotlin.math.roundToInt
import kotlin.time.Instant
import kotlinx.coroutines.launch
import kotlinx.io.IOException
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

private val TextFields = listOf(
    Res.string.title to "info:Title",
    Res.string.subject to "info:Subject",
    Res.string.author to "info:Author",
    Res.string.keywords to "info:Keywords",
    Res.string.producer to "info:Producer",
    Res.string.creator to "info:Creator",
)

private val DateFields = listOf(
    Res.string.created to "info:CreationDate",
    Res.string.modified to "info:ModDate",
)

private enum class PropertiesTab(val label: StringResource) {
    Details(Res.string.prop_tab_details),
    Fonts(Res.string.prop_tab_fonts),
    Attachments(Res.string.prop_tab_attachments),
}

private val MinIsoDateEpoch = Instant.parse("0000-01-01T00:00:00Z").epochSeconds
private val MaxIsoDateEpoch = Instant.parse("9999-12-31T23:59:59Z").epochSeconds

/** Returns standard paper size name for `widthPt x heightPt` within 2.5 pt tolerance, or `null`. */
internal fun paperSizeName(widthPt: Float, heightPt: Float): String? {
    val sizes = listOf(
        Triple("A3", 842f, 1191f),
        Triple("A4", 595f, 842f),
        Triple("A5", 420f, 595f),
        Triple("B5", 499f, 709f),
        Triple("Executive", 522f, 756f),
        Triple("Letter", 612f, 792f),
        Triple("Legal", 612f, 1008f),
        Triple("Tabloid", 792f, 1224f),
    )
    val short = minOf(widthPt, heightPt)
    val long = maxOf(widthPt, heightPt)
    return sizes.firstOrNull { (_, s, l) -> abs(short - s) <= 2.5f && abs(long - l) <= 2.5f }?.first
}

/** Formats UTC Unix [epochSeconds] as ISO `YYYY-MM-DD`, or `""` for years outside `0000..9999`. */
internal fun epochSecondsToIsoDate(epochSeconds: Long): String {
    if (epochSeconds !in MinIsoDateEpoch..MaxIsoDateEpoch) return ""
    return Instant.fromEpochSeconds(epochSeconds).toString().substring(0, 10)
}

/** Parses `YYYY-MM-DD` (years `1970..9999`) to UTC midnight Unix epoch seconds, or `null` if invalid. */
internal fun parseIsoDateToEpochSeconds(input: String): Long? {
    val trimmed = input.trim()
    if (trimmed.length != 10 || trimmed[0] !in '0'..'9') return null
    val instant = Instant.parseOrNull("${trimmed}T00:00:00Z") ?: return null
    return instant.epochSeconds.takeIf { it >= 0L }
}

/**
 * Document Properties sheet: Details (metadata and page size), Fonts, and Attachments (shown only
 * when the PDF contains attached files).
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun PropertiesSheet(
    editor: DocumentEditor,
    onSave: (suspend (textChanged: Map<String, String>, dateChanged: Map<String, Long?>) -> Unit)?,
    onDismiss: () -> Unit,
) {
    val opened = editor.opened
    val document = opened.document
    var tab by remember { mutableStateOf(PropertiesTab.Details) }
    val attachments by produceState<List<AttachmentInfo>?>(null, document, opened.edits.changes) {
        value = if (!document.isPdf) {
            emptyList()
        } else {
            try {
                document.attachments()
            } catch (_: IOException) {
                emptyList()
            }
        }
    }
    val hasAttachments = !attachments.isNullOrEmpty()
    val tabs = remember(document.isPdf, hasAttachments) {
        when {
            !document.isPdf -> listOf(PropertiesTab.Details)
            hasAttachments -> PropertiesTab.entries
            else -> listOf(PropertiesTab.Details, PropertiesTab.Fonts)
        }
    }
    LaunchedEffect(tabs) {
        if (tab !in tabs) tab = PropertiesTab.Details
    }
    val activeTab = if (tab in tabs) tab else PropertiesTab.Details
    val pickAttachment = rememberPickFile(listOf("*/*")) { picked ->
        if (picked != null) {
            editor.addAttachment(picked.name, picked.bytes)
            tab = PropertiesTab.Attachments
        }
    }

    ReaderSheet(stringResource(Res.string.properties), onDismiss) {
        if (tabs.size > 1) {
            PrimaryTabRow(
                selectedTabIndex = tabs.indexOf(activeTab).coerceAtLeast(0),
                containerColor = Color.Transparent,
            ) {
                for (each in tabs) {
                    Tab(
                        selected = activeTab == each,
                        onClick = { tab = each },
                        text = { Text(stringResource(each.label), maxLines = 1, overflow = TextOverflow.Ellipsis) },
                    )
                }
            }
        }
        Column(
            Modifier
                .fillMaxWidth()
                .weight(1f, fill = false)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            when (activeTab) {
                PropertiesTab.Details -> DetailsTab(
                    opened = opened,
                    onSave = onSave,
                    onAttachFile = if (document.isPdf && !hasAttachments) pickAttachment else null,
                )
                PropertiesTab.Fonts -> FontsTab(document)
                PropertiesTab.Attachments -> AttachmentsTab(editor, attachments, pickAttachment)
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun DetailsTab(
    opened: Opened,
    onSave: (suspend (textChanged: Map<String, String>, dateChanged: Map<String, Long?>) -> Unit)?,
    onAttachFile: (() -> Unit)? = null,
) {
    val document = opened.document
    val platform = LocalPlatform.current
    var version by remember { mutableIntStateOf(0) }
    val read by produceState<List<Pair<StringResource, String>>?>(null, document, version) {
        value = readProperties(document) { platform.formatDateTime(it) }
    }
    var editingText by remember { mutableStateOf<Map<String, TextFieldState>?>(null) }
    var editingDates by remember { mutableStateOf<Map<String, TextFieldState>?>(null) }
    var wasText by remember { mutableStateOf<Map<String, String>>(emptyMap()) }
    var wasDates by remember { mutableStateOf<Map<String, String>>(emptyMap()) }
    var invalidDateKeys by remember { mutableStateOf<Set<String>>(emptySet()) }
    val scope = rememberCoroutineScope()

    val textFields = editingText
    val dateFields = editingDates
    if (textFields != null && dateFields != null) {
        for ((label, key) in TextFields) {
            OutlinedTextField(
                textFields.getValue(key),
                Modifier.fillMaxWidth(),
                label = { Text(stringResource(label)) },
                lineLimits = TextFieldLineLimits.SingleLine,
            )
        }
        for ((label, key) in DateFields) {
            val isInvalid = key in invalidDateKeys
            OutlinedTextField(
                dateFields.getValue(key),
                Modifier.fillMaxWidth(),
                label = { Text(stringResource(label)) },
                placeholder = { Text(stringResource(Res.string.date_hint)) },
                supportingText = {
                    Text(stringResource(if (isInvalid) Res.string.date_invalid else Res.string.date_hint))
                },
                isError = isInvalid,
                lineLimits = TextFieldLineLimits.SingleLine,
            )
        }
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
            TextButton(
                onClick = {
                    editingText = null
                    editingDates = null
                    invalidDateKeys = emptySet()
                },
                shapes = ButtonDefaults.shapes(),
            ) {
                Text(stringResource(Res.string.cancel))
            }
            Button(
                onClick = {
                    val invalid = mutableSetOf<String>()
                    val parsedDates = mutableMapOf<String, Long?>()
                    for ((_, key) in DateFields) {
                        val raw = dateFields.getValue(key).text.toString().trim()
                        if (raw != wasDates[key]) {
                            if (raw.isEmpty()) {
                                parsedDates[key] = null
                            } else {
                                val epoch = parseIsoDateToEpochSeconds(raw)
                                if (epoch == null) invalid += key else parsedDates[key] = epoch
                            }
                        }
                    }
                    if (invalid.isNotEmpty()) {
                        invalidDateKeys = invalid
                        return@Button
                    }
                    val changedText = textFields
                        .mapValues { it.value.text.toString().trim() }
                        .filter { (key, value) -> value != wasText[key] }
                    editingText = null
                    editingDates = null
                    invalidDateKeys = emptySet()
                    if ((changedText.isNotEmpty() || parsedDates.isNotEmpty()) && onSave != null) {
                        scope.launch {
                            onSave(changedText, parsedDates)
                            version++
                        }
                    }
                },
                shapes = ButtonDefaults.shapes(),
            ) {
                Text(stringResource(Res.string.save))
            }
        }
        return
    }

    read.orEmpty().forEach { (label, value) -> Property(stringResource(label), value) }
    Property(stringResource(Res.string.pages), document.pageCount.toString())
    document.pageSizes.firstOrNull()?.takeUnless { document.isReflowable }?.let { size ->
        val width = (size.width / PointsPerMm).roundToInt()
        val height = (size.height / PointsPerMm).roundToInt()
        val orientation = stringResource(
            when {
                abs(size.width - size.height) <= 2f -> Res.string.orientation_square
                size.width > size.height -> Res.string.orientation_landscape
                else -> Res.string.orientation_portrait
            },
        )
        val paper = paperSizeName(size.width, size.height)
        val formatted = if (paper != null) {
            stringResource(Res.string.size_mm_named, width, height, paper, orientation)
        } else {
            stringResource(Res.string.size_mm_oriented, width, height, orientation)
        }
        Property(stringResource(Res.string.page_size), formatted)
    }
    Property(stringResource(Res.string.file_name), document.name)
    opened.stamp.size?.let { Property(stringResource(Res.string.file_size), byteSize(it)) }
    if (onSave != null || onAttachFile != null) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            if (onAttachFile != null) {
                TextButton(onClick = onAttachFile, shapes = ButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_attach_file), contentDescription = null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.size(6.dp))
                    Text(stringResource(Res.string.attach_file))
                }
            }
            Spacer(Modifier.weight(1f))
            if (onSave != null) {
                FilledTonalButton(
                    onClick = {
                        scope.launch {
                            val nowText = TextFields.associate { (_, key) -> key to document.metadata(key)?.trim().orEmpty() }
                            val nowDates = DateFields.associate { (_, key) ->
                                val epoch = document.metadataDate(key)
                                key to (epoch?.let(::epochSecondsToIsoDate) ?: "")
                            }
                            wasText = nowText
                            wasDates = nowDates
                            invalidDateKeys = emptySet()
                            editingText = nowText.mapValues { TextFieldState(it.value) }
                            editingDates = nowDates.mapValues { TextFieldState(it.value) }
                        }
                    },
                    shapes = ButtonDefaults.shapes(),
                ) {
                    Text(stringResource(Res.string.edit))
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun FontsTab(document: Document) {
    val fonts by produceState<List<FontInfo>?>(null, document) {
        value = try {
            document.fonts()
        } catch (_: IOException) {
            emptyList()
        }
    }
    val list = fonts
    if (list == null) {
        Box(Modifier.fillMaxWidth().padding(vertical = 32.dp), contentAlignment = Alignment.Center) {
            LoadingIndicator()
        }
        return
    }
    if (list.isEmpty()) {
        Column(
            Modifier.fillMaxWidth().padding(vertical = 32.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Icon(
                painterResource(Res.drawable.ic_font_download),
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(32.dp),
            )
            Text(
                stringResource(Res.string.no_fonts),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        return
    }
    val colors = MaterialTheme.colorScheme
    list.forEachIndexed { index, font ->
        if (index > 0) HorizontalDivider()
        Row(
            Modifier.fillMaxWidth().padding(vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Icon(
                painterResource(Res.drawable.ic_font_download),
                contentDescription = null,
                tint = colors.onSurfaceVariant,
            )
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(font.name, style = MaterialTheme.typography.bodyLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val status = buildString {
                    if (font.type.isNotBlank()) append(font.type)
                    val embedLabel = when {
                        font.embedded && font.subset -> "${stringResource(Res.string.font_embedded)}, ${stringResource(Res.string.font_subset)}"
                        font.embedded -> stringResource(Res.string.font_embedded)
                        else -> stringResource(Res.string.font_not_embedded)
                    }
                    if (isNotEmpty()) append(" · ")
                    append(embedLabel)
                }
                Text(status, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
            }
            if (font.embedded) {
                Surface(
                    shape = MaterialTheme.shapes.small,
                    color = colors.secondaryContainer,
                ) {
                    Text(
                        stringResource(if (font.subset) Res.string.font_subset else Res.string.font_embedded),
                        style = MaterialTheme.typography.labelSmall,
                        color = colors.onSecondaryContainer,
                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp),
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun AttachmentsTab(
    editor: DocumentEditor,
    attachments: List<AttachmentInfo>?,
    onAttachFile: () -> Unit,
) {
    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
        FilledTonalButton(onClick = onAttachFile, shapes = ButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_attach_file), contentDescription = null, modifier = Modifier.size(18.dp))
            Spacer(Modifier.size(8.dp))
            Text(stringResource(Res.string.attach_file))
        }
    }

    val list = attachments
    if (list == null) {
        Box(Modifier.fillMaxWidth().padding(vertical = 24.dp), contentAlignment = Alignment.Center) {
            LoadingIndicator()
        }
        return
    }
    if (list.isEmpty()) {
        Column(
            Modifier.fillMaxWidth().padding(vertical = 24.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Icon(
                painterResource(Res.drawable.ic_attach_file),
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(32.dp),
            )
            Text(
                stringResource(Res.string.no_attachments),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        return
    }

    val colors = MaterialTheme.colorScheme
    list.forEachIndexed { index, attachment ->
        if (index > 0) HorizontalDivider()
        Row(
            Modifier.fillMaxWidth().padding(vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Icon(
                painterResource(Res.drawable.ic_attach_file),
                contentDescription = null,
                tint = colors.onSurfaceVariant,
            )
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    attachment.name.ifBlank { stringResource(Res.string.attachment) },
                    style = MaterialTheme.typography.bodyLarge,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                val origin = if (attachment.page < 0) {
                    stringResource(Res.string.attachment_document)
                } else {
                    stringResource(Res.string.attachment_page, attachment.page + 1)
                }
                val detail = buildString {
                    append(origin)
                    if (attachment.size > 0) append(" · ${byteSize(attachment.size)}")
                }
                Text(detail, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
            Tooltip(Res.string.save_attachment) {
                IconButton(
                    onClick = { editor.saveAttachment(attachment) },
                    shapes = IconButtonDefaults.shapes(),
                ) {
                    Icon(painterResource(Res.drawable.ic_download), contentDescription = stringResource(Res.string.save_attachment))
                }
            }
            Tooltip(Res.string.remove_attachment) {
                IconButton(
                    onClick = { editor.removeAttachment(attachment) },
                    shapes = IconButtonDefaults.shapes(),
                ) {
                    Icon(
                        painterResource(Res.drawable.ic_delete),
                        contentDescription = stringResource(Res.string.remove_attachment),
                        tint = colors.error,
                    )
                }
            }
        }
    }
    Spacer(Modifier.height(4.dp))
}

/** Page-level file attachment annotation selected on [page]. */
internal class PageAttachmentViewing(val page: Int, val annotId: Int, val info: AttachmentInfo)

/** Bottom sheet to export or delete a page-level file attachment annotation. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun PageAttachmentSheet(
    viewing: PageAttachmentViewing,
    onSave: () -> Unit,
    onDelete: () -> Unit,
    onDismiss: () -> Unit,
) {
    val info = viewing.info
    ReaderSheet(stringResource(Res.string.attachment), onDismiss) { close ->
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Icon(painterResource(Res.drawable.ic_attach_file), contentDescription = null, tint = MaterialTheme.colorScheme.primary)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(info.name.ifBlank { stringResource(Res.string.attachment) }, style = MaterialTheme.typography.titleMedium)
                if (info.size > 0L) {
                    Text(byteSize(info.size), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
        Row(
            Modifier.fillMaxWidth().padding(top = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            TextButton(
                onClick = { close(onDelete) },
                shapes = ButtonDefaults.shapes(),
                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
            ) { Text(stringResource(Res.string.delete)) }
            Spacer(Modifier.weight(1f))
            DismissButton({ close(onDismiss) }, Res.string.close)
            Button(onClick = { close(onSave) }, shapes = ButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_download), contentDescription = null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.size(6.dp))
                Text(stringResource(Res.string.save_attachment))
            }
        }
    }
}

@Composable
private fun Property(label: String, value: String) {
    Column(Modifier.fillMaxWidth().padding(vertical = 4.dp)) {
        Text(label, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        SelectionContainer { Text(value, style = MaterialTheme.typography.bodyLarge) }
    }
}

private suspend fun readProperties(document: Document, formatDate: (Long) -> String): List<Pair<StringResource, String>> = buildList {
    for ((label, key) in TextFields) {
        document.metadata(key)?.trim()?.takeIf { it.isNotEmpty() }?.let { add(label to it) }
    }
    for ((label, key) in DateFields) {
        val raw = document.metadata(key)?.trim()?.takeIf { it.isNotEmpty() } ?: continue
        add(label to (document.metadataDate(key)?.let(formatDate) ?: raw))
    }
    document.metadata("format")?.takeIf { it.isNotBlank() }?.let { add(Res.string.format to it) }
    document.metadata("encryption")?.takeIf { it.isNotBlank() && it != "None" }?.let { add(Res.string.encryption to it) }
}

/** Formats [bytes] in SI B, kB, or MB units. */
internal fun byteSize(bytes: Long): String = when {
    bytes < 1000 -> "$bytes B"
    bytes < 1_000_000 -> "${(bytes / 100) / 10.0} kB"
    else -> "${(bytes / 100_000) / 10.0} MB"
}
