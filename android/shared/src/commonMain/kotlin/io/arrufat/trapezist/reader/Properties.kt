package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material3.Button
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.TextButton
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import kotlinx.coroutines.launch
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.stringResource

/** As the desktop's properties: what the document says of itself, then its pages and file */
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

private const val PointsPerMm = 72f / 25.4f

/**
 * The document's own metadata, its format, pages and file, each value selectable; a PDF's text
 * fields can be edited, [onSave] getting those changed by their keys
 */
@Composable
internal fun PropertiesSheet(opened: Opened, onSave: (suspend (Map<String, String>) -> Unit)?, onDismiss: () -> Unit) {
    val document = opened.document
    val platform = LocalPlatform.current
    var version by remember { mutableIntStateOf(0) }
    val read by produceState<List<Pair<StringResource, String>>?>(null, document, version) {
        value = readProperties(document) { platform.formatDateTime(it) }
    }
    // Each text field as it is, empty ones too, while editing
    var editing by remember { mutableStateOf<Map<String, TextFieldState>?>(null) }
    var was by remember { mutableStateOf<Map<String, String>>(emptyMap()) }
    val scope = rememberCoroutineScope()
    ReaderSheet(stringResource(Res.string.properties), onDismiss, Modifier.verticalScroll(rememberScrollState())) {
        val fields = editing
        if (fields != null) {
            for ((label, key) in TextFields) {
                OutlinedTextField(fields.getValue(key), Modifier.fillMaxWidth(), label = { Text(stringResource(label)) }, lineLimits = TextFieldLineLimits.SingleLine)
            }
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.End)) {
                TextButton(onClick = { editing = null }) { Text(stringResource(Res.string.cancel)) }
                Button(onClick = {
                    val changed = fields.mapValues { it.value.text.toString().trim() }.filter { (key, value) -> value != was[key] }
                    editing = null
                    if (changed.isNotEmpty() && onSave != null) scope.launch {
                        onSave(changed)
                        version++
                    }
                }) { Text(stringResource(Res.string.save)) }
            }
            return@ReaderSheet
        }
        read.orEmpty().forEach { (label, value) -> Property(stringResource(label), value) }
        Property(stringResource(Res.string.pages), document.pageCount.toString())
        document.pageSizes.firstOrNull()?.takeUnless { document.isReflowable }?.let { size ->
            val width = (size.width / PointsPerMm).roundToInt()
            val height = (size.height / PointsPerMm).roundToInt()
            Property(stringResource(Res.string.page_size), stringResource(Res.string.size_mm, width, height))
        }
        Property(stringResource(Res.string.file_name), document.name)
        opened.stamp.size?.let { Property(stringResource(Res.string.file_size), byteSize(it)) }
        if (onSave != null) {
            Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                FilledTonalButton(onClick = {
                    scope.launch {
                        val now = TextFields.associate { (_, key) -> key to document.metadata(key)?.trim().orEmpty() }
                        was = now
                        editing = now.mapValues { TextFieldState(it.value) }
                    }
                }) { Text(stringResource(Res.string.edit)) }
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
        add(label to (pdfDate(raw)?.let(formatDate) ?: raw))
    }
    document.metadata("format")?.takeIf { it.isNotBlank() }?.let { add(Res.string.format to it) }
    document.metadata("encryption")?.takeIf { it.isNotBlank() && it != "None" }?.let { add(Res.string.encryption to it) }
}

/** A PDF date, "D:YYYYMMDDHHmmSS" then the zone as "+HH'mm'" or "Z", in seconds since 1970 */
internal fun pdfDate(text: String): Long? {
    val s = text.removePrefix("D:")
    fun part(from: Int, length: Int, default: Int): Int? =
        if (s.length < from + length) default else s.substring(from, from + length).toIntOrNull()
    val year = part(0, 4, -1)?.takeIf { it > 0 } ?: return null
    val month = part(4, 2, 1) ?: return null
    val day = part(6, 2, 1) ?: return null
    val hour = part(8, 2, 0) ?: return null
    val minute = part(10, 2, 0) ?: return null
    val second = part(12, 2, 0) ?: return null
    var offset = 0
    if (s.length > 14 && (s[14] == '+' || s[14] == '-')) {
        val zone = s.substring(15).replace("'", "")
        val hours = zone.take(2).toIntOrNull() ?: 0
        val minutes = zone.drop(2).take(2).toIntOrNull() ?: 0
        offset = (hours * 60 + minutes) * 60 * if (s[14] == '-') -1 else 1
    }
    return daysFromCivil(year, month, day) * 86_400L + hour * 3600L + minute * 60L + second - offset
}

/** Days since 1970-01-01 of a date in the proleptic Gregorian calendar, after Howard Hinnant */
private fun daysFromCivil(year: Int, month: Int, day: Int): Long {
    val y = if (month <= 2) year - 1 else year
    val era = (if (y >= 0) y else y - 399) / 400
    val yearOfEra = y - era * 400
    val dayOfYear = (153 * (month + (if (month > 2) -3 else 9)) + 2) / 5 + day - 1
    val dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
    return era * 146_097L + dayOfEra - 719_468L
}

/** In kB or MB, as file managers show sizes */
private fun byteSize(bytes: Long): String = when {
    bytes < 1000 -> "$bytes B"
    bytes < 1_000_000 -> "${(bytes / 100) / 10.0} kB"
    else -> "${(bytes / 100_000) / 10.0} MB"
}
