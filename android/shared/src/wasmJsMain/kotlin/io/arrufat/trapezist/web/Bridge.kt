@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import io.arrufat.trapezist.core.PasswordException
import kotlin.js.Promise
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.await
import kotlinx.io.IOException

/** Worker client interface exposed by `web/trapezist.js`. */
internal external interface JsTrapezist : JsAny {
    val version: String

    fun open(bytes: JsAny, name: String, options: JsAny): Promise<JsDocument>

    fun call(method: String, args: JsArray<JsAny?>): Promise<JsAny?>
}

/** Open document proxy returned by `web/trapezist.js`. */
internal external interface JsDocument : JsAny {
    val isPdf: Boolean
    val isReflowable: Boolean

    /** `Float32Array` of interleaved `[width, height]` pairs in page points. */
    val pageSizes: JsAny

    fun call(method: String, args: JsArray<JsAny?>, signal: JsAny?): Promise<JsAny?>

    fun close(): Promise<JsAny?>
}

/** Singleton loader for the `web/trapezist.js` worker bridge and Skiko module. */
internal object Bridge {
    private var started: JsTrapezist? = null

    suspend fun get(): JsTrapezist = started ?: run {
        loadSkiko()
        val module = call { importBridge() }
        call { startBridge(module) }.also { started = it }
    }
}

/**
 * Awaits [promise], forwarding coroutine cancellation to [signal] and translating worker error
 * statuses into typed Kotlin exceptions ([PasswordException], [IllegalArgumentException],
 * [IndexOutOfBoundsException], or [IOException]).
 */
internal suspend fun <T : JsAny?> call(signal: JsAny? = null, promise: () -> Promise<T>): T = try {
    promise().await()
} catch (e: CancellationException) {
    signal?.let(::abort)
    throw e
} catch (e: Throwable) {
    val thrown = (e as? JsException)?.thrownValue
    val status = thrown?.let(::errorStatus)
    val message = thrown?.let(::errorMessage) ?: e.message
    throw when (status) {
        "needs_password" -> PasswordException(message ?: "Password needed")
        "invalid_argument" -> IllegalArgumentException(message ?: "Invalid argument")
        "out_of_range" -> IndexOutOfBoundsException(message ?: "Out of range")
        else -> IOException(message ?: status ?: "Failed")
    }
}

internal suspend fun JsDocument.invoke(method: String, vararg args: JsAny?, abortable: Boolean = false): JsAny? {
    val controller = if (abortable) newAbortController() else null
    return call(controller) { call(method, jsArrayOf(*args), controller?.let(::signalOf)) }
}

internal fun jsArrayOf(vararg items: JsAny?): JsArray<JsAny?> {
    val array = JsArray<JsAny?>()
    for ((i, item) in items.withIndex()) array[i] = item
    return array
}

// Dynamic import hidden from webpack so trapezist.js stays alongside its worker and wasm assets.
private fun importBridge(): Promise<JsAny> =
    js("new Function('url', 'return import(url)')(new URL('web/trapezist.js', document.baseURI).href)")

private fun startBridge(module: JsAny): Promise<JsTrapezist> = js("module.Trapezist.start()")

private fun newAbortController(): JsAny = js("new AbortController()")

private fun signalOf(controller: JsAny): JsAny = js("controller.signal")

private fun abort(controller: JsAny) {
    js("controller.abort()")
}

private fun errorStatus(e: JsAny): String? = js("(e && typeof e.status === 'string') ? e.status : null")

private fun errorMessage(e: JsAny): String? = js("(e && e.message) ? String(e.message) : null")
