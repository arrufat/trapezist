@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist

import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.statusBars
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.ui.window.DialogProperties
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.web.JsPicture
import io.arrufat.trapezist.web.byteArrayOf
import io.arrufat.trapezist.web.bytes
import io.arrufat.trapezist.web.downloadBytes
import io.arrufat.trapezist.web.downloadPlace
import io.arrufat.trapezist.web.fileName
import io.arrufat.trapezist.web.placeOf
import io.arrufat.trapezist.web.readFile
import kotlinx.coroutines.await
import kotlinx.coroutines.launch
import org.khronos.webgl.Uint8Array

/** Returns the standard Material 3 light or dark [ColorScheme] (no dynamic wallpaper colors on Web). */
@Composable
actual fun platformColorScheme(dark: Boolean): ColorScheme = if (dark) darkColorScheme() else lightColorScheme()

/** Opens a single-file browser `<input type="file">` picker for supported document formats. */
@Composable
actual fun rememberOpenDocument(onPick: (Place) -> Unit): () -> Unit {
    val current = rememberUpdatedState(onPick)
    return remember { { pickFileJs(DocumentTypes) { file -> current.value(placeOf(file)) } } }
}

/** Opens a multi-file browser `<input type="file" multiple>` picker for supported document formats. */
@Composable
actual fun rememberOpenDocuments(onPick: (List<Place>) -> Unit): () -> Unit {
    val current = rememberUpdatedState(onPick)
    return remember {
        {
            pickFilesJs(DocumentTypes) { files ->
                val list = List(files.length) { i -> placeOf(files[i]!!) }
                if (list.isNotEmpty()) current.value(list)
            }
        }
    }
}

/** Returns a synthetic download [Place] so saving triggers a browser download with the given name and MIME type. */
@Composable
actual fun rememberSaveCopyAs(onPick: (Place?) -> Unit): (name: String, mimeType: String) -> Unit {
    val current = rememberUpdatedState(onPick)
    return remember { { name, mimeType -> current.value(downloadPlace(name, mimeType)) } }
}

/** Triggers a browser Blob download of raw bytes and reports success to [onResult]. */
@Composable
actual fun rememberSaveBytes(onResult: (Boolean) -> Unit): (name: String, mimeType: String, bytes: ByteArray) -> Unit {
    val currentResult = rememberUpdatedState(onResult)
    return remember {
        { name, mimeType, data ->
            val ok = runCatching { downloadBytes(bytes(data), name, mimeType) }.isSuccess
            currentResult.value(ok)
        }
    }
}

/** Opens a browser file picker filtered by [mimeTypes] and reads the chosen file into a [PickedFile]. */
@Composable
actual fun rememberPickFile(mimeTypes: List<String>, onPick: (PickedFile?) -> Unit): () -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    val accept = remember(mimeTypes) { mimeTypesToAccept(mimeTypes) }
    return remember(accept) {
        {
            pickFileJs(accept, onCancel = { current.value(null) }) { file ->
                scope.launch {
                    val picked = try {
                        val data = byteArrayOf(readFile(file).await<JsAny>() as Uint8Array)
                        PickedFile(fileName(file), data)
                    } catch (_: Throwable) {
                        null
                    }
                    current.value(picked)
                }
            }
        }
    }
}

/** Opens a browser image picker (PNG/JPEG) and delivers its bytes as a [JsPicture]. */
@Composable
actual fun rememberPickImage(onPick: (Picture?) -> Unit): () -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    return remember {
        {
            pickFileJs(ImageTypes) { file ->
                scope.launch {
                    val bytes = try {
                        JsPicture(readFile(file).await())
                    } catch (_: Throwable) {
                        null
                    }
                    current.value(bytes)
                }
            }
        }
    }
}

private fun mimeTypesToAccept(mimeTypes: List<String>): String {
    if (mimeTypes.isEmpty()) return ""
    val out = LinkedHashSet<String>()
    for (entry in mimeTypes) {
        val t = entry.trim()
        when (t.lowercase()) {
            "*/*", "*", "application/octet-stream" -> return ""
            "application/x-pkcs12", "application/pkcs12" -> {
                out += t
                out += ".p12"
                out += ".pfx"
            }
            "application/vnd.fdf" -> {
                out += t
                out += ".fdf"
            }
            "application/vnd.adobe.xfdf" -> {
                out += t
                out += ".xfdf"
            }
            else -> if (t.isNotEmpty()) out += t
        }
    }
    return out.joinToString(",")
}

private const val ImageTypes = "image/png,image/jpeg"

private const val DocumentTypes = ".pdf,.epub,.cbz,.cbr,.fb2,.mobi,.xps,.oxps,application/pdf,application/epub+zip"

/** Full-width [DialogProperties] for browser dialogs. */
actual fun fullScreenDialog(): DialogProperties = DialogProperties(usePlatformDefaultWidth = false)

private fun pickFileJs(accept: String, onCancel: () -> Unit = {}, onPick: (JsAny) -> Unit) {
    js(
        """{
        const input = document.createElement('input');
        input.type = 'file';
        if (accept) input.accept = accept;
        input.onchange = () => { if (input.files && input.files[0]) onPick(input.files[0]); else onCancel(); };
        input.oncancel = () => onCancel();
        input.click();
    }""",
    )
}

private fun pickFilesJs(accept: String, onPick: (JsArray<JsAny?>) -> Unit) {
    js(
        """{
        const input = document.createElement('input');
        input.type = 'file';
        input.multiple = true;
        if (accept) input.accept = accept;
        input.onchange = () => { if (input.files && input.files.length > 0) onPick(Array.from(input.files)); };
        input.click();
    }""",
    )
}

/** No-op on Web (browser tabs have no system bars to hide). */
@Composable
actual fun ImmersiveBars(hidden: Boolean) {}

/** Status bar insets on Web. */
actual val WindowInsets.Companion.statusBarsAlways: WindowInsets
    @Composable get() = statusBars

/** Navigation bar insets on Web. */
actual val WindowInsets.Companion.navigationBarsAlways: WindowInsets
    @Composable get() = navigationBars

/** Always `false` on Web. */
actual val canKeepScreenOn: Boolean = false

/** No-op on Web. */
@Composable
actual fun KeepScreenOn() {}

/** Returns `null` on Web (canvas document printing is unsupported). */
@Composable
actual fun rememberPrint(): ((Document) -> Unit)? = null
