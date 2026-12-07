@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.await
import org.khronos.webgl.Float32Array
import org.khronos.webgl.get
import kotlin.js.Promise

// web/trapezist.js, the worker bridge to libtrapezist, seen from Kotlin: its objects as
// interfaces, so nothing binds to a class the page hasn't imported yet

/** trapezist.js's Trapezist: the worker, with the module loaded */
internal external interface JsTrapezist : JsAny {
    val version: String
    fun open(bytes: JsAny, name: String, options: JsAny): Promise<JsDocument>
    fun terminate()
}

internal external interface JsDocument : JsAny {
    val pageCount: Int
    val isPdf: Boolean
    val pageSizes: Float32Array
    fun renderPage(page: Int, options: JsAny, signal: JsAny?): Promise<JsRendered>
    fun close(): Promise<JsAny?>
}

internal external interface JsRendered : JsAny {
    val width: Int
    val height: Int
    val pixels: JsAny
}

/** How a call failed, from trapezist.js's TrapezistError or anything else thrown */
class TrapezistException(val status: String?, message: String) : Exception(message)

/** The worker bridge, started from web/ beside the page */
class Trapezist internal constructor(private val js: JsTrapezist) {
    val version: String get() = js.version

    /** bytes: the file, a JS ArrayBuffer, handed to the worker; name: for its format */
    suspend fun open(bytes: JsAny, name: String, password: String? = null): Document =
        Document(call { js.open(bytes, name, openOptions(password)) })

    fun terminate() = js.terminate()

    companion object {
        suspend fun start(): Trapezist {
            val module = call { importBridge() }
            return Trapezist(call { startBridge(module) })
        }
    }
}

/** RGBA pixels, opaque, width * 4 bytes a row: a JS Uint8Array, left where the worker put it */
class Rendered(val width: Int, val height: Int, val pixels: JsAny)

class Document internal constructor(private val js: JsDocument) {
    val pageCount: Int = js.pageCount
    val isPdf: Boolean = js.isPdf

    /** Each page's width and height in points, as displayed */
    val pageSizes: List<Pair<Float, Float>> = List(pageCount) { js.pageSizes[it * 2] to js.pageSizes[it * 2 + 1] }

    /**
     * The page at scale pixels per point. Cancelling it aborts the worker's call if it
     * hasn't started, so pages scrolled past cost nothing.
     */
    suspend fun renderPage(page: Int, scale: Float): Rendered {
        val controller = newAbortController()
        val rendered = try {
            call { js.renderPage(page, renderOptions(scale.toDouble()), signalOf(controller)) }
        } catch (e: CancellationException) {
            abort(controller)
            throw e
        }
        return Rendered(rendered.width, rendered.height, rendered.pixels)
    }

    suspend fun close() {
        call { js.close() }
    }
}

/** A promise's value, its rejection thrown as a TrapezistException */
private suspend fun <T : JsAny?> call(promise: () -> Promise<T>): T = try {
    promise().await()
} catch (e: CancellationException) {
    throw e
} catch (e: Throwable) {
    val thrown = (e as? JsException)?.thrownValue
    throw TrapezistException(thrown?.let(::errorStatus), thrown?.let(::errorMessage) ?: e.message ?: "Failed")
}

// An import webpack doesn't see: it would bundle trapezist.js away from its worker and
// module, which it finds by its own address
private fun importBridge(): Promise<JsAny> =
    js("new Function('url', 'return import(url)')(new URL('web/trapezist.js', document.baseURI).href)")

private fun startBridge(module: JsAny): Promise<JsTrapezist> = js("module.Trapezist.start()")

private fun openOptions(password: String?): JsAny = js("({ password })")

private fun renderOptions(scale: Double): JsAny = js("({ scale })")

private fun newAbortController(): JsAny = js("new AbortController()")

private fun signalOf(controller: JsAny): JsAny = js("controller.signal")

private fun abort(controller: JsAny) {
    js("controller.abort()")
}

private fun errorStatus(e: JsAny): String? = js("(e && typeof e.status === 'string') ? e.status : null")

private fun errorMessage(e: JsAny): String? = js("(e && e.message) ? String(e.message) : null")
