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
import io.arrufat.trapezist.web.downloadPlace
import io.arrufat.trapezist.web.placeOf
import io.arrufat.trapezist.web.readFile
import kotlin.js.Promise
import kotlinx.coroutines.await
import kotlinx.coroutines.launch
import org.khronos.webgl.Uint8Array
import org.khronos.webgl.get

/** No wallpaper to take colors from: Material's own */
@Composable
actual fun platformColorScheme(dark: Boolean): ColorScheme = if (dark) darkColorScheme() else lightColorScheme()

@Composable
actual fun rememberOpenDocument(onPick: (Place) -> Unit): () -> Unit {
    val current = rememberUpdatedState(onPick)
    return remember { { pickFile { file -> current.value(placeOf(file)) } } }
}

/** A download, named as suggested: the browser asks where, or puts it with the others */
@Composable
actual fun rememberSaveCopy(onPick: (Place?) -> Unit): (name: String) -> Unit {
    val current = rememberUpdatedState(onPick)
    return remember { { name -> current.value(downloadPlace(name)) } }
}

@Composable
actual fun rememberPickImage(onPick: (ByteArray?) -> Unit): () -> Unit {
    val scope = rememberCoroutineScope()
    val current = rememberUpdatedState(onPick)
    return remember {
        {
            pickFileJs(ImageTypes) { file ->
                scope.launch {
                    val bytes = try {
                        bytesOf(readFile(file).await())
                    } catch (e: Throwable) {
                        null
                    }
                    current.value(bytes)
                }
            }
        }
    }
}

/** What picking a picture accepts */
private const val ImageTypes = "image/png,image/jpeg"

/** What picking a document accepts */
private const val DocumentTypes = ".pdf,.epub,.cbz,.cbr,.fb2,.mobi,.xps,.oxps,application/pdf,application/epub+zip"

private fun bytesOf(array: JsAny): ByteArray {
    val bytes = array as Uint8Array
    return ByteArray(bytes.length) { bytes[it] }
}

actual fun fullScreenDialog(): DialogProperties = DialogProperties(usePlatformDefaultWidth = false)

/** The browser's file picker; [onPick] gets the File chosen. Call from a click, which it needs. */
private fun pickFile(onPick: (JsAny) -> Unit) {
    pickFileJs(DocumentTypes) { onPick(it) }
}

private fun pickFileJs(accept: String, onPick: (JsAny) -> Unit) {
    js(
        """{
        const input = document.createElement('input');
        input.type = 'file';
        input.accept = accept;
        input.onchange = () => { if (input.files[0]) onPick(input.files[0]); };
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
