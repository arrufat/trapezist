@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import androidx.compose.ui.graphics.ImageBitmap
import io.arrufat.trapezist.APP_VERSION
import io.arrufat.trapezist.Documents
import io.arrufat.trapezist.NoAccessException
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.Platform
import io.arrufat.trapezist.Signatures
import io.arrufat.trapezist.Stamp
import io.arrufat.trapezist.core.CompareChange
import io.arrufat.trapezist.core.CompareResult
import io.arrufat.trapezist.core.CompareSummary
import io.arrufat.trapezist.core.Comparison
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.core.parts
import io.arrufat.trapezist.data.JsonStore
import io.arrufat.trapezist.data.RecentList
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.StoreJson
import io.arrufat.trapezist.fileStem
import kotlin.js.Promise
import kotlinx.browser.localStorage
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.io.IOException
import kotlinx.serialization.KSerializer

/**
 * Browser [Platform] implementation. Settings and signatures persist in `localStorage`;
 * picked files, recents, and covers live for the page session; saves trigger browser downloads.
 */
object WebPlatform : Platform {
    override val io: CoroutineDispatcher = Dispatchers.Default

    override val backLeavesDocument = false

    override val savesByDownload = true

    override val documents: Documents = WebDocuments

    override val settings: JsonStore<Settings> = LocalStorageJson("trapezist.settings", Settings.serializer(), Settings())

    override val recentList: JsonStore<RecentList> = MemoryJson(RecentList())

    override val recovery: JsonStore<Recovery?> = MemoryJson(null)

    override suspend fun displayName(place: Place): String = when {
        place.key.startsWith(PICKED) -> PickedFiles[place]?.let(::fileName)
            ?: place.key.removePrefix(PICKED).substringAfter(':').ifBlank { place.key }
        place.key.startsWith(URL) -> place.key.removePrefix(URL).substringAfterLast('/').substringBefore('?').ifBlank { place.key }
        place.key.startsWith(DOWNLOAD) -> place.key.removePrefix(DOWNLOAD).substringAfter('\u0000').ifBlank { place.key }
        else -> place.key.substringAfterLast('/').ifBlank { place.key }
    }

    override fun keepGrant(place: Place) {}

    override fun releaseGrant(place: Place) {
        PickedFiles.forget(place)
    }

    private val covers = HashMap<String, ImageBitmap>()

    override suspend fun hasCover(place: Place): Boolean = place.key in covers

    override suspend fun cover(place: Place): ImageBitmap? = covers[place.key]

    override suspend fun saveCover(place: Place, cover: ImageBitmap) {
        covers[place.key] = cover
    }

    override suspend fun deleteCover(place: Place) {
        covers.remove(place.key)
    }

    override val signatures: Signatures = WebSignatures

    override fun notify(message: String) = showNotice(message)

    override fun copyText(label: String, text: String) = writeClipboard(text)

    override fun shareText(text: String) = shareOrCopy(text)

    override val sharesDocuments = false

    override suspend fun shareDocument(copy: Copy) = Unit

    override fun openUri(uri: String): Boolean {
        openWindow(uri)
        return true
    }

    override fun formatDateTime(epochSeconds: Long): String = dateTime(epochSeconds.toDouble() * 1000)
}

private const val PICKED = "picked:"
private const val DOWNLOAD = "download:"
private const val URL = "url:"

internal object PickedFiles {
    private val files = HashMap<String, JsAny>()
    private var next = 0

    fun add(file: JsAny): Place = Place("$PICKED${next++}:${fileName(file)}").also { files[it.key] = file }

    operator fun get(place: Place): JsAny? = files[place.key]

    fun forget(place: Place) {
        files.remove(place.key)
    }
}

private object WebDocuments : Documents {
    override suspend fun setAnnotAuthor(name: String?) {
        val bridge = Bridge.get()
        call { bridge.call("setAnnotAuthor", jsArrayOf(name?.toJsString())) }
    }

    override suspend fun fetch(place: Place): Copy {
        val fileName: String
        val bytes: JsAny = when {
            place.key.startsWith(PICKED) -> {
                val file = PickedFiles[place] ?: throw NoAccessException()
                fileName = fileName(file)
                call { readFile(file) }
            }
            place.key.startsWith(URL) -> {
                val url = place.key.removePrefix(URL)
                fileName = url.substringAfterLast('/').substringBefore('?')
                call { fetchBytes(url) }
            }
            else -> throw NoAccessException()
        }
        return MemoryCopy(bytes, fileName, fileStem(fileName))
    }

    override suspend fun stamp(place: Place): Stamp {
        val file = PickedFiles[place] ?: return Stamp(null, null)
        return Stamp(fileSize(file).toLong(), fileModified(file).toLong())
    }

    override suspend fun canWrite(place: Place): Boolean = place.key.startsWith(DOWNLOAD)

    override suspend fun write(copy: Copy, place: Place) {
        if (!place.key.startsWith(DOWNLOAD)) throw IOException("Can't write ${place.key}")
        val payload = place.key.removePrefix(DOWNLOAD)
        val sep = payload.indexOf('\u0000')
        val mime = if (sep >= 0) payload.substring(0, sep) else "application/pdf"
        val name = if (sep >= 0) payload.substring(sep + 1) else payload
        downloadBytes((copy as MemoryCopy).bytes, name, mime)
    }

    override suspend fun writeAsCopy(copy: Copy, place: Place): Copy {
        write(copy, place)
        return copy
    }

    override suspend fun discard(place: Place) {}

    override suspend fun open(copy: Copy, password: String?, options: Document.Options): Document {
        val bridge = Bridge.get()
        cachedVersion = bridge.version
        probe(bridge)
        return WebDocument.open(copy as MemoryCopy, password, options)
    }

    override suspend fun copyOf(key: String, name: String): Copy? = null

    override suspend fun sweepCopies(keep: String?) {}

    override val maxStore: Long = 256L * 1024 * 1024

    private var cachedVersion: String = APP_VERSION

    override val appVersion: String get() = cachedVersion

    override var ocrAvailable: Boolean = false
        private set

    override suspend fun ocrLanguages(): List<String> {
        if (!ocrAvailable) return emptyList()
        val bridge = Bridge.get()
        val languages = call { bridge.call("ocrLanguages", jsArrayOf()) } as JsArray<*>
        return List(languages.length) { (languages[it] as JsString).toString() }
    }

    override var signingAvailable: Boolean = false
        private set

    override var recolorAvailable: Boolean = true
        private set

    private var probed = false

    private suspend fun probe(bridge: JsTrapezist) {
        if (probed) return
        suspend fun ask(method: String) = (call { bridge.call(method, jsArrayOf()) } as JsBoolean).toBoolean()
        ocrAvailable = ask("ocrAvailable")
        signingAvailable = ask("signingAvailable")
        recolorAvailable = ask("recolorAvailable")
        probed = true
    }

    override suspend fun mergePdfs(copies: List<Copy>, passwords: List<String?>): Copy {
        val bridge = Bridge.get()
        val arr = JsArray<JsAny?>()
        val pws = JsArray<JsAny?>()
        copies.forEachIndexed { idx, c ->
            arr[idx] = (c as MemoryCopy).bytes
            pws[idx] = passwords.getOrNull(idx)?.toJsString()
        }
        val out = checkNotNull(call { bridge.call("mergeMemory", jsArrayOf(arr, pws)) })
        return MemoryCopy(out, "merged.pdf", "merged")
    }

    override suspend fun splitPdf(copy: Copy, password: String?, mode: SplitMode): List<Pair<String, Copy>> {
        val bridge = Bridge.get()
        val split = checkNotNull(call { bridge.call("openSplitMemory", jsArrayOf((copy as MemoryCopy).bytes, password?.toJsString())) })
            .unsafeCast<JsSplit>()
        try {
            return mode.parts(copy.name) { split.pageCount }.map { part ->
                val out = checkNotNull(call { bridge.call("splitPartMemory", jsArrayOf(split.handle, ints(part.pages))) })
                "${part.name}.pdf" to MemoryCopy(out, "${part.name}.pdf", part.name)
            }
        } finally {
            bridge.call("closeSplit", jsArrayOf(split.handle))
        }
    }

    override suspend fun compare(oldCopy: Copy, oldPassword: String?, newCopy: Copy, newPassword: String?, owned: List<Copy>): Comparison {
        val bridge = Bridge.get()
        val oldM = oldCopy as MemoryCopy
        val newM = newCopy as MemoryCopy
        val res = call {
            bridge.call("compareAnalyzeMemory", jsArrayOf(oldM.bytes, oldPassword?.toJsString(), newM.bytes, newPassword?.toJsString()))
        }!!.unsafeCast<JsCompareResult>()
        owned.forEach { it.close() }
        val changes = List(res.changes.length) { i ->
            val c = res.changes[i]!!
            CompareChange(c.kind, c.oldPage, c.newPage, c.label, c.y.toFloat())
        }
        val result = CompareResult(CompareSummary(res.inserted, res.deleted, res.replaced, res.pagesAdded, res.pagesRemoved), changes)
        return WebComparison(bridge, res.handle, result, oldM.fileName, newM.fileName)
    }

    override suspend fun signPdf(
        copy: Copy,
        password: String?,
        certBytes: ByteArray,
        certPassword: String,
        reason: String?,
        location: String?,
    ): Copy = throw IOException("Certificate signing is not available in the browser")

    override suspend fun removeLatestSignature(copy: Copy, password: String?): Copy {
        val bridge = Bridge.get()
        val m = copy as MemoryCopy
        val out = checkNotNull(call { bridge.call("removeLatestSignatureMemory", jsArrayOf(m.bytes, password?.toJsString())) })
        return MemoryCopy(out, m.fileName, m.name)
    }
}

private external interface JsCompareChange : JsAny {
    val kind: Int
    val oldPage: Int
    val newPage: Int
    val label: String
    val y: Double
}

private external interface JsSplit : JsAny {
    val handle: JsNumber
    val pageCount: Int
}

private external interface JsCompareResult : JsAny {
    val handle: JsNumber
    val inserted: Int
    val deleted: Int
    val replaced: Int
    val pagesAdded: Int
    val pagesRemoved: Int
    val changes: JsArray<JsCompareChange>
}

private class WebComparison(
    private val bridge: JsTrapezist,
    private val handle: JsNumber,
    result: CompareResult,
    private val oldName: String,
    private val newName: String,
) : Comparison(result) {
    private var closed = false

    override suspend fun report(): Copy {
        if (closed) throw IOException("The comparison was closed")
        val out = checkNotNull(
            call { bridge.call("comparisonReportMemory", jsArrayOf(handle, oldName.toJsString(), newName.toJsString())) },
        )
        return MemoryCopy(out, "comparison.pdf", "comparison")
    }

    override fun close() {
        if (closed) return
        closed = true
        bridge.call("freeComparison", jsArrayOf(handle))
    }
}

private class MemoryJson<T>(initial: T) : JsonStore<T> {
    private val state = MutableStateFlow(initial)

    override val data: Flow<T> = state

    override suspend fun update(transform: (T) -> T) {
        state.value = transform(state.value)
    }
}

private class LocalStorageJson<T>(private val key: String, private val serializer: KSerializer<T>, default: T) : JsonStore<T> {
    private val state = MutableStateFlow(
        localStorage.getItem(key)?.let { runCatching { StoreJson.decodeFromString(serializer, it) }.getOrNull() } ?: default,
    )

    override val data: Flow<T> = state

    override suspend fun update(transform: (T) -> T) {
        val value = transform(state.value)
        state.value = value
        val _ = runCatching { localStorage.setItem(key, StoreJson.encodeToString(serializer, value)) }
    }
}

/** Registers a picked or dropped JS `File` and returns its [Place]. */
fun placeOf(file: JsAny): Place = PickedFiles.add(file)

/** Creates a [Place] fetched from [url]. */
fun urlPlace(url: String): Place = Place(URL + url)

/** Creates a synthetic download [Place] for [name] and [mimeType]. */
fun downloadPlace(name: String, mimeType: String = "application/pdf"): Place =
    Place("$DOWNLOAD$mimeType\u0000$name")

internal fun fileName(file: JsAny): String = js("file.name")

private fun fileSize(file: JsAny): Double = js("file.size")

private fun fileModified(file: JsAny): Double = js("file.lastModified")

internal fun readFile(file: JsAny): Promise<JsAny> = js("file.arrayBuffer().then((b) => new Uint8Array(b))")

private fun fetchBytes(url: String): Promise<JsAny> =
    js("fetch(url).then((r) => r.ok ? r.arrayBuffer() : Promise.reject(new Error(url + ': HTTP ' + r.status))).then((b) => new Uint8Array(b))")

internal fun downloadBytes(bytes: JsAny, name: String, mimeType: String = "application/octet-stream") {
    js(
        """{
        const url = URL.createObjectURL(new Blob([bytes], { type: mimeType }));
        const a = document.createElement('a');
        a.href = url;
        a.download = name;
        a.click();
        setTimeout(() => URL.revokeObjectURL(url), 60000);
    }""",
    )
}

private fun writeClipboard(text: String) {
    js("navigator.clipboard?.writeText(text)")
}

private fun shareOrCopy(text: String) {
    js("navigator.share ? navigator.share({ text }).catch(() => {}) : navigator.clipboard?.writeText(text)")
}

private fun openWindow(uri: String) {
    js("window.open(uri, '_blank', 'noopener')")
}

private fun dateTime(millis: Double): String =
    js("new Intl.DateTimeFormat(undefined, { dateStyle: 'medium', timeStyle: 'short' }).format(new Date(millis))")

private fun showNotice(message: String) {
    js(
        """{
        const old = document.getElementById('tpz-notice');
        if (old) old.remove();
        const notice = document.createElement('div');
        notice.id = 'tpz-notice';
        notice.textContent = message;
        notice.setAttribute('role', 'status');
        Object.assign(notice.style, {
            position: 'fixed', left: '50%', bottom: '32px', transform: 'translateX(-50%)',
            maxWidth: 'min(90vw, 560px)', padding: '12px 20px', borderRadius: '24px',
            background: 'rgba(32, 33, 36, 0.92)', color: 'white', font: '14px system-ui, sans-serif',
            zIndex: '10', pointerEvents: 'none', transition: 'opacity 0.3s',
        });
        document.body.append(notice);
        setTimeout(() => { notice.style.opacity = '0'; }, 2500);
        setTimeout(() => notice.remove(), 2900);
    }""",
    )
}
