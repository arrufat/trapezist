@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.window.ComposeViewport
import kotlinx.coroutines.await
import kotlin.js.Promise

@OptIn(ExperimentalComposeUiApi::class)
fun main() {
    ComposeViewport { App() }
}

/** A file the user picked, its bytes a JS ArrayBuffer */
class PickedFile(val name: String, val bytes: JsAny)

private external interface JsPicked : JsAny {
    val name: String
    val bytes: JsAny
}

/** The browser's file picker; null if cancelled. Call from a click, which it needs. */
suspend fun pickFile(): PickedFile? = pickFileJs().await<JsPicked?>()?.let { PickedFile(it.name, it.bytes) }

private fun pickFileJs(): Promise<JsPicked?> = js(
    """new Promise((resolve) => {
        const input = document.createElement('input');
        input.type = 'file';
        input.accept = '.pdf,.epub,.cbz,.fb2,.mobi,.xps,application/pdf,application/epub+zip';
        input.onchange = () => {
            const file = input.files[0];
            if (!file) return resolve(null);
            file.arrayBuffer().then((bytes) => resolve({ name: file.name, bytes }));
        };
        input.oncancel = () => resolve(null);
        input.click();
    })""",
)

/** The file at url, as a JS ArrayBuffer */
suspend fun fetchFile(url: String): JsAny = fetchFileJs(url).await()

private fun fetchFileJs(url: String): Promise<JsAny> =
    js("fetch(url).then((r) => r.ok ? r.arrayBuffer() : Promise.reject(new Error(url + ': HTTP ' + r.status)))")

/** The page address's ?name= parameter */
fun urlParameter(name: String): String? = js("new URLSearchParams(location.search).get(name)")

fun now(): Double = js("performance.now()")

fun postReport(url: String, json: String) {
    js("fetch(url, { method: 'POST', body: json })")
}
