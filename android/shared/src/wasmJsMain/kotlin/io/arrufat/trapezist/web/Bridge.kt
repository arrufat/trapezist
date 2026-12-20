@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import io.arrufat.trapezist.core.PasswordException
import kotlin.js.Promise
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.await
import kotlinx.io.IOException

// web/trapezist.js, the worker bridge to libtrapezist, seen from Kotlin: its objects as
// interfaces, so nothing binds to a class the page hasn't imported yet. Calls go by the
// name of core.js's methods.

/** trapezist.js's Trapezist: the worker, with the module loaded */
internal external interface JsTrapezist : JsAny {
    val version: String

    fun open(bytes: JsAny, name: String, options: JsAny): Promise<JsDocument>

    /** A core.js method that takes no document, as setAnnotAuthor */
    fun call(method: String, args: JsArray<JsAny?>): Promise<JsAny?>
}

/** trapezist.js's TrapezistDocument */
internal external interface JsDocument : JsAny {
    val pageCount: Int
    val isPdf: Boolean
    val isReflowable: Boolean

    /** Float32Array: each page's width, then height */
    val pageSizes: JsAny

    fun call(method: String, args: JsArray<JsAny?>, signal: JsAny?): Promise<JsAny?>

    fun close(): Promise<JsAny?>
}

/** The worker, started once, from web/ beside the page */
internal object Bridge {
    private var started: JsTrapezist? = null

    suspend fun get(): JsTrapezist = started ?: run {
        loadSkiko()
        val module = call { importBridge() }
        call { startBridge(module) }.also { started = it }
    }
}

/**
 * A promise's value. Cancelling the coroutine aborts [signal]'s call if the worker hasn't
 * started it; a rejection becomes PasswordException, or an IOException with MuPDF's message.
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

/** A document's call by name; [abortable] for one a scroll can make unneeded, as a render */
internal suspend fun JsDocument.invoke(method: String, vararg args: JsAny?, abortable: Boolean = false): JsAny? {
    val controller = if (abortable) newAbortController() else null
    return call(controller) { call(method, jsArrayOf(*args), controller?.let(::signalOf)) }
}

internal fun jsArrayOf(vararg items: JsAny?): JsArray<JsAny?> {
    val array = JsArray<JsAny?>()
    for ((i, item) in items.withIndex()) array[i] = item
    return array
}

// An import webpack doesn't see: it would bundle trapezist.js away from its worker and
// module, which it finds by its own address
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
