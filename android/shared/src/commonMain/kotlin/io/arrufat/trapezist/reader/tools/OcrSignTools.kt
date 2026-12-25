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
import androidx.compose.runtime.mutableIntStateOf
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
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlinx.io.IOException
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.getString
import org.jetbrains.compose.resources.stringResource

/** Certificate signing request containing PKCS#12 credentials and optional metadata. */
class SignRequest(
    val certBytes: ByteArray,
    val certPassword: String,
    val reason: String?,
    val location: String?,
)

/** Tesseract ISO 639-2 language code to display name resource table. */
private val OcrLanguageNames = mapOf(
    "ara" to Res.string.ocr_lang_ara,
    "ben" to Res.string.ocr_lang_ben,
    "bul" to Res.string.ocr_lang_bul,
    "cat" to Res.string.ocr_lang_cat,
    "ces" to Res.string.ocr_lang_ces,
    "chi_sim" to Res.string.ocr_lang_chi_sim,
    "chi_tra" to Res.string.ocr_lang_chi_tra,
    "dan" to Res.string.ocr_lang_dan,
    "deu" to Res.string.ocr_lang_deu,
    "ell" to Res.string.ocr_lang_ell,
    "eng" to Res.string.ocr_lang_eng,
    "est" to Res.string.ocr_lang_est,
    "eus" to Res.string.ocr_lang_eus,
    "fas" to Res.string.ocr_lang_fas,
    "fin" to Res.string.ocr_lang_fin,
    "fra" to Res.string.ocr_lang_fra,
    "glg" to Res.string.ocr_lang_glg,
    "heb" to Res.string.ocr_lang_heb,
    "hin" to Res.string.ocr_lang_hin,
    "hrv" to Res.string.ocr_lang_hrv,
    "hun" to Res.string.ocr_lang_hun,
    "ind" to Res.string.ocr_lang_ind,
    "isl" to Res.string.ocr_lang_isl,
    "ita" to Res.string.ocr_lang_ita,
    "jpn" to Res.string.ocr_lang_jpn,
    "kor" to Res.string.ocr_lang_kor,
    "lat" to Res.string.ocr_lang_lat,
    "lav" to Res.string.ocr_lang_lav,
    "lit" to Res.string.ocr_lang_lit,
    "nld" to Res.string.ocr_lang_nld,
    "nor" to Res.string.ocr_lang_nor,
    "pol" to Res.string.ocr_lang_pol,
    "por" to Res.string.ocr_lang_por,
    "ron" to Res.string.ocr_lang_ron,
    "rus" to Res.string.ocr_lang_rus,
    "slk" to Res.string.ocr_lang_slk,
    "slv" to Res.string.ocr_lang_slv,
    "spa" to Res.string.ocr_lang_spa,
    "srp" to Res.string.ocr_lang_srp,
    "swe" to Res.string.ocr_lang_swe,
    "tha" to Res.string.ocr_lang_tha,
    "tur" to Res.string.ocr_lang_tur,
    "ukr" to Res.string.ocr_lang_ukr,
    "vie" to Res.string.ocr_lang_vie,
)

@Composable
fun ocrLanguageDisplayName(code: String): String = OcrLanguageNames[code]?.let { stringResource(it) } ?: code

/** In-place OCR text recognition tool view. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class, ExperimentalLayoutApi::class)
@Composable
internal fun RecognizeTextToolView(
    document: Document,
    currentPage: Int,
    defaultLanguage: String,
    onRecognize: suspend (pages: IntArray, language: String, skipText: Boolean, onProgress: (done: Int) -> Unit) -> Int,
    onDone: () -> Unit,
    onBack: () -> Unit,
) {
    val platform = LocalPlatform.current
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

    var skipText by remember { mutableStateOf(true) }
    val installed = languages.orEmpty()

    PagesInPlaceTool(
        document = document,
        currentPage = currentPage,
        hint = Res.string.ocr_hint,
        actionLabel = Res.string.tool_recognize_action,
        failed = Res.string.ocr_failed,
        ready = installed.isNotEmpty(),
        onDone = onDone,
        onBack = onBack,
        progressLabel = Res.string.ocr_progress,
        run = { pages, onProgress -> val _ = onRecognize(pages, language, skipText, onProgress) },
        beforePages = { busy ->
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
        },
        afterPages = { busy ->
            SwitchRow(
                Res.string.ocr_skip_text,
                Res.string.ocr_skip_text_detail,
                checked = skipText,
                onChange = { if (!busy) skipText = it },
            )
        },
    )
}

/** In-place tool view removing invisible OCR text layers. */
@Composable
internal fun RemoveRecognizedTextToolView(
    document: Document,
    currentPage: Int,
    onRemove: suspend (pages: IntArray) -> Int,
    onDone: () -> Unit,
    onBack: () -> Unit,
) = PagesInPlaceTool(
    document = document,
    currentPage = currentPage,
    hint = Res.string.remove_ocr_hint,
    actionLabel = Res.string.tool_remove_ocr_action,
    failed = Res.string.remove_ocr_failed,
    onDone = onDone,
    onBack = onBack,
    run = { pages, _ -> val _ = onRemove(pages) },
)

/** Shared layout for in-place page-scoped tools with optional cancellable progress. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun PagesInPlaceTool(
    document: Document,
    currentPage: Int,
    hint: StringResource,
    actionLabel: StringResource,
    failed: StringResource,
    onDone: () -> Unit,
    onBack: () -> Unit,
    run: suspend (pages: IntArray, onProgress: (done: Int) -> Unit) -> Unit,
    ready: Boolean = true,
    progressLabel: StringResource? = null,
    beforePages: @Composable (busy: Boolean) -> Unit = {},
    afterPages: @Composable (busy: Boolean) -> Unit = {},
) {
    val scope = rememberCoroutineScope()
    val pageScope = rememberPageScope(document.pageCount)
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    var job by remember { mutableStateOf<Job?>(null) }
    /** Pages done of how many, while busy */
    var done by remember { mutableIntStateOf(0) }
    var total by remember { mutableIntStateOf(0) }

    val (pagesValid, resolvedPages) = pageScope.resolve(currentPage, nullForAll = false)

    Text(
        stringResource(hint),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    beforePages(busy)

    if (document.pageCount > 1) PageScopePicker(pageScope, valid = pagesValid, enabled = !busy)

    afterPages(busy)

    if (busy) {
        if (progressLabel != null && total > 1) {
            Text(
                stringResource(progressLabel, minOf(done + 1, total), total),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            LinearWavyProgressIndicator(progress = { done.toFloat() / total }, modifier = Modifier.fillMaxWidth())
        } else {
            LinearWavyProgressIndicator(Modifier.fillMaxWidth())
        }
    }
    error?.let { Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.error) }

    ToolActionRow(
        actionLabel = stringResource(actionLabel),
        enabled = !busy && ready && pagesValid && resolvedPages != null,
        running = busy,
        onBack = onBack,
        onCancel = if (progressLabel != null) ({ job?.cancel() }) else null,
        onAction = {
            val pages = resolvedPages ?: return@ToolActionRow
            busy = true
            error = null
            done = 0
            total = pages.size
            job = scope.launch {
                try {
                    run(pages) { done = it }
                    onDone()
                } catch (e: IOException) {
                    error = e.message ?: getString(failed)
                } finally {
                    busy = false
                    job = null
                }
            }
        },
    )
}

/** PKCS#12 certificate signing tool view. */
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
