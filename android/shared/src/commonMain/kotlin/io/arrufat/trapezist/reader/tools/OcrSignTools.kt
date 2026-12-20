package io.arrufat.trapezist.reader.tools

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilterChip
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.PickedFile
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.reader.Section
import io.arrufat.trapezist.reader.SwitchRow
import io.arrufat.trapezist.reader.ToolProgress
import io.arrufat.trapezist.rememberPickFile
import io.arrufat.trapezist.resources.*
import kotlinx.coroutines.launch
import kotlinx.io.IOException
import org.jetbrains.compose.resources.stringResource

/** Certificate signing request passed to ViewerModel */
class SignRequest(
    val certBytes: ByteArray,
    val certPassword: String,
    val reason: String?,
    val location: String?,
)

/** Known Tesseract language display names matching GTK `src/gtk/recognize.zig` */
private val OcrLanguageNames = mapOf(
    "ara" to "Arabic",
    "ben" to "Bengali",
    "bul" to "Bulgarian",
    "cat" to "Catalan",
    "ces" to "Czech",
    "chi_sim" to "Chinese (Simplified)",
    "chi_tra" to "Chinese (Traditional)",
    "dan" to "Danish",
    "deu" to "German",
    "ell" to "Greek",
    "eng" to "English",
    "est" to "Estonian",
    "eus" to "Basque",
    "fas" to "Persian",
    "fin" to "Finnish",
    "fra" to "French",
    "glg" to "Galician",
    "heb" to "Hebrew",
    "hin" to "Hindi",
    "hrv" to "Croatian",
    "hun" to "Hungarian",
    "ind" to "Indonesian",
    "isl" to "Icelandic",
    "ita" to "Italian",
    "jpn" to "Japanese",
    "kor" to "Korean",
    "lat" to "Latin",
    "lav" to "Latvian",
    "lit" to "Lithuanian",
    "nld" to "Dutch",
    "nor" to "Norwegian",
    "pol" to "Polish",
    "por" to "Portuguese",
    "ron" to "Romanian",
    "rus" to "Russian",
    "slk" to "Slovak",
    "slv" to "Slovenian",
    "spa" to "Spanish",
    "srp" to "Serbian",
    "swe" to "Swedish",
    "tha" to "Thai",
    "tur" to "Turkish",
    "ukr" to "Ukrainian",
    "vie" to "Vietnamese",
)

fun ocrLanguageDisplayName(code: String): String = OcrLanguageNames[code] ?: code

/** Recognize Text (OCR) tool matching GTK `recognize.zig` (in-place edit with undo) */
@OptIn(ExperimentalMaterial3ExpressiveApi::class, ExperimentalLayoutApi::class)
@Composable
internal fun RecognizeTextToolView(
    document: Document,
    currentPage: Int,
    defaultLanguage: String,
    onRecognize: suspend (pages: IntArray, language: String, skipText: Boolean) -> Int,
    onDone: () -> Unit,
    onBack: () -> Unit,
) {
    val platform = LocalPlatform.current
    val scope = rememberCoroutineScope()
    val languages by produceState<List<String>?>(null, platform) {
        value = try {
            platform.documents.ocrLanguages()
        } catch (_: IOException) {
            emptyList()
        }
    }
    var language by remember { mutableStateOf(defaultLanguage.ifBlank { "eng" }) }
    LaunchedEffect(languages) {
        val list = languages ?: return@LaunchedEffect
        if (list.isNotEmpty() && language !in list) {
            language = when {
                defaultLanguage in list -> defaultLanguage
                "eng" in list -> "eng"
                else -> list.first()
            }
        }
    }

    var pageScope by remember { mutableStateOf(PageScope.All) }
    var rangeText by remember { mutableStateOf(if (document.pageCount > 1) "1-${document.pageCount}" else "1") }
    var skipText by remember { mutableStateOf(true) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    val (pagesValid, resolvedPages) = resolvePageScope(pageScope, rangeText, currentPage, document.pageCount, nullForAll = false)
    val installed = languages.orEmpty()

    Text(
        stringResource(Res.string.ocr_hint),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    Section(Res.string.ocr_language) {
        when {
            languages == null -> LinearWavyProgressIndicator(Modifier.fillMaxWidth())
            installed.isEmpty() -> Text(
                stringResource(Res.string.ocr_no_languages),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.error,
            )
            else -> FlowRow(
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                installed.forEach { code ->
                    FilterChip(
                        selected = language == code,
                        onClick = { if (!busy) language = code },
                        enabled = !busy,
                        label = { Text(ocrLanguageDisplayName(code)) },
                    )
                }
            }
        }
    }

    if (document.pageCount > 1) {
        PageScopePicker(
            scope = pageScope,
            onScope = { pageScope = it },
            rangeText = rangeText,
            onRangeText = { rangeText = it },
            pageCount = document.pageCount,
            valid = pagesValid,
            enabled = !busy,
        )
    }

    SwitchRow(
        Res.string.ocr_skip_text,
        Res.string.ocr_skip_text_detail,
        checked = skipText,
        onChange = { if (!busy) skipText = it },
    )

    if (busy) LinearWavyProgressIndicator(Modifier.fillMaxWidth())
    error?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.error) }

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_recognize_action),
        enabled = !busy && installed.isNotEmpty() && pagesValid && resolvedPages != null,
        running = busy,
        onBack = onBack,
        onAction = {
            val pages = resolvedPages ?: return@ToolActionRow
            busy = true
            error = null
            scope.launch {
                try {
                    val _ = onRecognize(pages, language, skipText)
                    onDone()
                } catch (e: IOException) {
                    error = e.message ?: "Text recognition failed"
                } finally {
                    busy = false
                }
            }
        },
    )
}

/** Remove Recognized Text tool — works on ALL platforms (Android, Desktop, Web) without Tesseract */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun RemoveRecognizedTextToolView(
    document: Document,
    currentPage: Int,
    onRemove: suspend (pages: IntArray) -> Int,
    onDone: () -> Unit,
    onBack: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    var pageScope by remember { mutableStateOf(PageScope.All) }
    var rangeText by remember { mutableStateOf(if (document.pageCount > 1) "1-${document.pageCount}" else "1") }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }

    val (pagesValid, resolvedPages) = resolvePageScope(pageScope, rangeText, currentPage, document.pageCount, nullForAll = false)

    Text(
        stringResource(Res.string.remove_ocr_hint),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    if (document.pageCount > 1) {
        PageScopePicker(
            scope = pageScope,
            onScope = { pageScope = it },
            rangeText = rangeText,
            onRangeText = { rangeText = it },
            pageCount = document.pageCount,
            valid = pagesValid,
            enabled = !busy,
        )
    }

    if (busy) LinearWavyProgressIndicator(Modifier.fillMaxWidth())
    error?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.error) }

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_remove_ocr_action),
        enabled = !busy && pagesValid && resolvedPages != null,
        running = busy,
        onBack = onBack,
        onAction = {
            val pages = resolvedPages ?: return@ToolActionRow
            busy = true
            error = null
            scope.launch {
                try {
                    val _ = onRemove(pages)
                    onDone()
                } catch (e: IOException) {
                    error = e.message ?: "Couldn't remove recognized text"
                } finally {
                    busy = false
                }
            }
        },
    )
}

/** Sign with Certificate tool matching GTK `SignWithCertificate.zig` (shown when `signingAvailable`) */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun SignWithCertificateToolView(
    progress: ToolProgress?,
    onBack: () -> Unit,
    onSign: (SignRequest) -> Unit,
) {
    val running = progress == ToolProgress.Running
    var cert by remember { mutableStateOf<PickedFile?>(null) }
    val certPassword = remember { TextFieldState() }
    var reason by remember { mutableStateOf("") }
    var location by remember { mutableStateOf("") }

    val pickCert = rememberPickFile(listOf("application/x-pkcs12", "application/pkcs12", ".p12", ".pfx")) { picked ->
        if (picked != null) cert = picked
    }

    Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
        SegmentedListItem(
            onClick = pickCert,
            enabled = !running,
            shapes = ListItemDefaults.segmentedShapes(index = 0, count = 1),
            colors = ListItemDefaults.segmentedColors(),
            supportingContent = {
                Text(
                    cert?.name ?: stringResource(Res.string.sign_cert_none),
                    maxLines = 1,
                    overflow = TextOverflow.MiddleEllipsis,
                )
            },
            trailingContent = {
                Text(stringResource(Res.string.sign_cert_choose), color = MaterialTheme.colorScheme.primary)
            },
        ) {
            Text(stringResource(Res.string.sign_cert_file))
        }
    }

    OutlinedSecureTextField(
        certPassword,
        Modifier.fillMaxWidth(),
        enabled = !running,
        label = { Text(stringResource(Res.string.sign_cert_password)) },
    )

    OutlinedTextField(
        value = reason,
        onValueChange = { reason = it },
        enabled = !running,
        singleLine = true,
        label = { Text(stringResource(Res.string.sign_reason)) },
        modifier = Modifier.fillMaxWidth(),
    )

    OutlinedTextField(
        value = location,
        onValueChange = { location = it },
        enabled = !running,
        singleLine = true,
        label = { Text(stringResource(Res.string.sign_location)) },
        modifier = Modifier.fillMaxWidth(),
    )

    ToolStatusBar(progress)

    ToolActionRow(
        actionLabel = stringResource(Res.string.tool_sign_action),
        enabled = !running && cert != null,
        running = running,
        onBack = onBack,
        onAction = {
            val file = cert ?: return@ToolActionRow
            onSign(
                SignRequest(
                    certBytes = file.bytes,
                    certPassword = certPassword.text.toString(),
                    reason = reason.trim().ifEmpty { null },
                    location = location.trim().ifEmpty { null },
                ),
            )
        },
    )
}
