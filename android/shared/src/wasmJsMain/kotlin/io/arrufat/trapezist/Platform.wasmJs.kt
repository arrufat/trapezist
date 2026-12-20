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

/** No wallpaper to take colors from: Material's own */
@Composable
actual fun platformColorScheme(dark: Boolean): ColorScheme = if (dark) darkColorScheme() else lightColorScheme()

@Composable
actual fun rememberOpenDocument(onPick: (Place) -> Unit): () -> Unit {
    val current = rememberUpdatedState(onPick)
    return remember { { pickFile { file -> current.value(placeOf(file)) } } }
}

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

/** A download, named as suggested: the browser asks where, or puts it with the others */
@Composable
actual fun rememberSaveCopy(onPick: (Place?) -> Unit): (name: String) -> Unit {
    val current = rememberUpdatedState(onPick)
    return remember { { name -> current.value(downloadPlace(name)) } }
}

@Composable
actual fun rememberSaveCopyAs(onPick: (Place?) -> Unit): (name: String, mimeType: String) -> Unit {
    val current = rememberUpdatedState(onPick)
    return remember { { name, mimeType -> current.value(downloadPlace(name, mimeType)) } }
}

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

@Composable
actual fun rememberPickFiles(mimeTypes: List<String>, onPick: (List<PickedFile>) -> Unit): () -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    val accept = remember(mimeTypes) { mimeTypesToAccept(mimeTypes) }
    return remember(accept) {
        {
            pickFilesJs(accept) { files ->
                scope.launch {
                    val list = buildList {
                        for (i in 0 until files.length) {
                            val file = files[i] ?: continue
                            try {
                                val data = byteArrayOf(readFile(file).await<JsAny>() as Uint8Array)
                                add(PickedFile(fileName(file), data))
                            } catch (_: Throwable) {
                            }
                        }
                    }
                    if (list.isNotEmpty()) current.value(list)
                }
            }
        }
    }
}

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
                    } catch (e: Throwable) {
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

/** What picking a picture accepts */
private const val ImageTypes = "image/png,image/jpeg"

/** What picking a document accepts */
private const val DocumentTypes = ".pdf,.epub,.cbz,.cbr,.fb2,.mobi,.xps,.oxps,application/pdf,application/epub+zip"

actual fun fullScreenDialog(): DialogProperties = DialogProperties(usePlatformDefaultWidth = false)

/** The browser's file picker; [onPick] gets the File chosen. Call from a click, which it needs. */
private fun pickFile(onPick: (JsAny) -> Unit) {
    pickFileJs(DocumentTypes) { onPick(it) }
}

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

/** A browser tab has no system bars to hide */
@Composable
actual fun ImmersiveBars(hidden: Boolean) {}

actual val WindowInsets.Companion.statusBarsAlways: WindowInsets
    @Composable get() = statusBars

actual val WindowInsets.Companion.navigationBarsAlways: WindowInsets
    @Composable get() = navigationBars

/** A browser's Wake Lock asks for a secure context and a visible tab: not worth a promise here */
actual val canKeepScreenOn: Boolean = false

@Composable
actual fun KeepScreenOn() {}

/** A browser prints the page, not a document in a canvas: none here */
@Composable
actual fun rememberPrint(): ((io.arrufat.trapezist.core.Document) -> Unit)? = null
