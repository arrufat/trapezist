@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.unit.IntRect
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.BookmarkEdit
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.core.Layer
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Link
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.Renderer
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.SearchOptions
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.Size
import kotlinx.io.IOException
import org.khronos.webgl.Float32Array
import org.khronos.webgl.Int32Array
import org.khronos.webgl.Uint8Array
import org.khronos.webgl.get
import org.khronos.webgl.set

/**
 * A document's bytes in memory, a JS Uint8Array; [fileName] tells MuPDF its format. Each
 * opening sends the worker a copy, so the bytes stay to open again.
 */
internal class MemoryCopy(var bytes: JsAny, val fileName: String, name: String) : Copy(name) {
    override val key: String get() = fileName

    override fun close() {}
}

/**
 * A document open in the worker. Calls queue there one at a time, in order; renders a
 * scroll makes unneeded are dropped before they start.
 */
internal class WebDocument private constructor(
    private val js: JsDocument,
    override val copy: MemoryCopy,
    private val password: String?,
) : Document() {
    override val isReflowable: Boolean = js.isReflowable

    override val isPdf: Boolean = js.isPdf

    init {
        pageSizes = sizesOf(js.pageSizes)
    }

    override suspend fun readPageSizes(): List<Size> = sizesOf(js.invoke("pageSizes"))

    override suspend fun removePages(pages: IntArray) {
        js.invoke("deletePages", ints(pages))
    }

    override suspend fun reorderPages(pages: IntArray, before: Int) {
        js.invoke("movePages", ints(pages), before.toJsNumber())
    }

    override suspend fun crop(pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean) {
        js.invoke("cropPages", ints(pages), margin.js, toContent.toJsBoolean(), sameSize.toJsBoolean())
    }

    override suspend fun countMatches(pages: IntArray, query: String, options: SearchOptions): IntArray {
        val array = js.invoke("countMatches", ints(pages), query.toJsString(), options.flags.toJsNumber(), abortable = true) as JsArray<*>
        return IntArray(array.length) { (array[it] as JsNumber).toInt() }
    }

    override suspend fun croppedPages(): BooleanArray {
        val array = js.invoke("croppedPages") as JsArray<*>
        return BooleanArray(array.length) { (array[it] as JsBoolean).toBoolean() }
    }

    override suspend fun layers(): List<Layer> = list(js.invoke("layers")) {
        val layer = it as JsLayer
        Layer(layer.text, layer.depth, layer.kind, layer.shown, layer.locked)
    }

    override suspend fun toggleLayer(index: Int) {
        js.invoke("toggleLayer", index.toJsNumber())
    }

    override suspend fun setMetadata(key: String, value: String) {
        js.invoke("setMetadata", key.toJsString(), value.toJsString())
    }

    override suspend fun turnPages(pages: IntArray, degrees: Int) {
        js.invoke("rotatePages", ints(pages), degrees.toJsNumber())
    }

    /** The worker gets a copy of the bytes */
    override suspend fun insertCopy(at: Int, copy: Copy): Int = int(js.invoke("insertPages", at.toJsNumber(), (copy as MemoryCopy).bytes))

    /** In the worker, from the bytes last saved */
    override suspend fun rewrite(rewrite: Rewrite, password: String?): Copy {
        val options = rewriteOptions(
            rewrite.compression.ordinal, rewrite.flattenAnnots, rewrite.flattenFields, rewrite.redrawFields,
            rewrite.password.ordinal, rewrite.userPassword, rewrite.ownerPassword, rewrite.denyPrint, rewrite.denyCopy, rewrite.denyEdit,
        )
        val bridge = Bridge.get()
        val bytes = call { bridge.call("rewriteMemory", jsArrayOf(copy.bytes, (password ?: this.password)?.toJsString(), options)) }
        return MemoryCopy(checkNotNull(bytes), copy.fileName, "rewritten")
    }

    override suspend fun extractPages(pages: IntArray): Copy =
        MemoryCopy(checkNotNull(js.invoke("extractPages", ints(pages))), "pages.pdf", "pages")

    private var closed = false

    /** One worker draws for every renderer: thumbnails queue behind pages */
    override suspend fun renderer(name: String): Renderer = WebRenderer(js)

    override suspend fun metadata(key: String): String? = (js.invoke("metadata", key.toJsString()) as JsString?)?.toString()

    override suspend fun metadataDate(key: String): Long? = (js.invoke("metadataDate", key.toJsString()) as JsNumber?)?.toDouble()?.toLong()

    override suspend fun insertBookmark(title: String, page: Int, y: Float): Int =
        int(js.invoke("addBookmark", title.toJsString(), page.toJsNumber(), y.js))

    override suspend fun bookmarkEdits(index: Int): Set<BookmarkEdit> {
        val bits = int(js.invoke("bookmarkEdits", index.toJsNumber(), BookmarkEdit.entries.size.toJsNumber()))
        return BookmarkEdit.entries.filterTo(mutableSetOf()) { bits and (1 shl it.ordinal) != 0 }
    }

    override suspend fun changeBookmark(index: Int, edit: BookmarkEdit, title: String?): Int =
        int(js.invoke("editBookmark", index.toJsNumber(), edit.ordinal.toJsNumber(), title?.toJsString()))

    override suspend fun readOutline(): List<OutlineItem> = list(js.invoke("outline")) {
        val item = it as JsOutlineItem
        OutlineItem(item.title, item.page, item.y.toFloat(), item.depth)
    }

    override suspend fun readPageLabels(): List<String?>? =
        js.invoke("pageLabels")?.let { labels -> list(labels) { (it as JsString?)?.toString() } }

    override suspend fun readLinks(page: Int): List<Link> = list(js.invoke("pageLinks", page.toJsNumber())) {
        val link = it as JsLink
        Link(link.x0.toFloat(), link.y0.toFloat(), link.x1.toFloat(), link.y1.toFloat(), link.page, link.y.toFloat(), link.uri)
    }

    override suspend fun search(page: Int, query: String, options: SearchOptions): List<SearchMatch> =
        list(js.invoke("search", page.toJsNumber(), query.toJsString(), options.flags.toJsNumber(), abortable = true)) {
            val match = it as JsMatch
            SearchMatch(page, rects(match.rects), match.context, match.matchStart, match.matchLen)
        }

    override suspend fun textAt(page: Int, x: Float, y: Float): Boolean =
        (js.invoke("textAt", page.toJsNumber(), x.js, y.js) as JsBoolean).toBoolean()

    override suspend fun snapSelection(page: Int, points: FloatArray, mode: Int): FloatArray {
        val snapped = js.invoke("snapSelection", page.toJsNumber(), points[0].js, points[1].js, points[2].js, points[3].js, mode.toJsNumber())
        return floatsOf(snapped as JsArray<*>)
    }

    override suspend fun selectionRects(page: Int, ax: Float, ay: Float, bx: Float, by: Float): FloatArray =
        rects(js.invoke("selectionRects", page.toJsNumber(), ax.js, ay.js, bx.js, by.js) as JsArray<*>)

    override suspend fun selectionText(page: Int, ax: Float, ay: Float, bx: Float, by: Float): String? =
        (js.invoke("selectionText", page.toJsNumber(), ax.js, ay.js, bx.js, by.js) as JsString?)?.toString()

    override suspend fun wordsFrom(page: Int, y: Float): String? = (js.invoke("wordsFrom", page.toJsNumber(), y.js) as JsString?)?.toString()

    override suspend fun findNear(words: String, near: Int): FloatArray? =
        (js.invoke("findNear", words.toJsString(), near.toJsNumber()) as JsFound?)?.let { floatArrayOf(it.page.toFloat(), it.y.toFloat()) }

    override suspend fun annots(page: Int): List<Annot> = list(js.invoke("pageAnnots", page.toJsNumber())) {
        val a = it as JsAnnot
        Annot(
            a.id, a.type, a.widget, a.readonly, a.hasColor,
            a.x0.toFloat(), a.y0.toFloat(), a.x1.toFloat(), a.y1.toFloat(),
            a.red.toFloat(), a.green.toFloat(), a.blue.toFloat(),
            a.borderWidth.toFloat(), a.fontSize.toFloat(), a.contents, a.author, a.modified.toLong(), a.inReplyTo, a.font,
        )
    }

    override suspend fun addTextMarkup(page: Int, kind: Int, rects: FloatArray, rgb: FloatArray): Int =
        int(js.invoke("addTextMarkup", page.toJsNumber(), kind.toJsNumber(), floats(rects), floats(rgb)))

    override suspend fun remark(page: Int, id: Int, kind: Int, rgb: FloatArray): Int =
        int(js.invoke("remark", page.toJsNumber(), id.toJsNumber(), kind.toJsNumber(), floats(rgb)))

    override suspend fun deleteAnnot(page: Int, id: Int) {
        js.invoke("deleteAnnot", page.toJsNumber(), id.toJsNumber())
    }

    override suspend fun addInk(page: Int, strokes: IntArray, points: FloatArray, width: Float, rgb: FloatArray, opacity: Float): Int =
        int(js.invoke("addInk", page.toJsNumber(), ints(strokes), floats(points), width.js, floats(rgb), opacity.js))

    override suspend fun addNote(page: Int, x: Float, y: Float, rgb: FloatArray, text: String): Int =
        int(js.invoke("addNote", page.toJsNumber(), x.js, y.js, floats(rgb), text.toJsString()))

    override suspend fun addReply(page: Int, parent: Int, text: String): Int =
        int(js.invoke("addReply", page.toJsNumber(), parent.toJsNumber(), text.toJsString()))

    override suspend fun addFreeText(page: Int, x: Float, y: Float, text: String, font: Int, size: Float, rgb: FloatArray): Int =
        int(js.invoke("addFreeText", page.toJsNumber(), x.js, y.js, text.toJsString(), font.toJsNumber(), size.js, floats(rgb)))

    override suspend fun updateFreeText(page: Int, id: Int, text: String, font: Int, size: Float, rgb: FloatArray) {
        js.invoke("updateFreeText", page.toJsNumber(), id.toJsNumber(), text.toJsString(), font.toJsNumber(), size.js, floats(rgb))
    }

    override suspend fun setContents(page: Int, id: Int, text: String) {
        js.invoke("setAnnotContents", page.toJsNumber(), id.toJsNumber(), text.toJsString())
    }

    override suspend fun toggle(page: Int, id: Int) {
        js.invoke("toggleWidget", page.toJsNumber(), id.toJsNumber())
    }

    override suspend fun fill(page: Int, id: Int, text: String) {
        js.invoke("setTextWidgetValue", page.toJsNumber(), id.toJsNumber(), text.toJsString())
    }

    /** The web keeps no signatures yet: the core takes them from a file */
    override suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float): Int {
        val png = WebSignatures.png(signature) ?: throw IOException("The signature is gone")
        return int(js.invoke("addSignature", page.toJsNumber(), bytes(png), x.js, y.js, width.js, height.js))
    }

    override suspend fun addImage(page: Int, image: Picture, x: Float, y: Float, maxWidth: Float, maxHeight: Float): Int {
        return int(js.invoke("addImage", page.toJsNumber(), (image as JsPicture).bytes, x.js, y.js, maxWidth.js, maxHeight.js))
    }

    override suspend fun addShape(page: Int, shape: Int, ax: Float, ay: Float, bx: Float, by: Float, rgb: FloatArray, width: Float): Int =
        int(js.invoke("addShape", page.toJsNumber(), shape.toJsNumber(), ax.js, ay.js, bx.js, by.js, floats(rgb), width.js))

    override suspend fun addRedaction(page: Int, rects: FloatArray, rgb: FloatArray?, text: String): Int =
        int(js.invoke("addRedaction", page.toJsNumber(), floats(rects), rgb?.let(::floats), text.toJsString()))

    override suspend fun hasRedactions(): Boolean = (js.invoke("hasRedactions") as JsBoolean).toBoolean()

    override suspend fun applyRedactions(): Int = int(js.invoke("applyRedactions"))

    override suspend fun transformAnnot(page: Int, id: Int, matrix: FloatArray, borderScale: Float) {
        js.invoke("transformAnnot", page.toJsNumber(), id.toJsNumber(), floats(matrix), borderScale.js)
    }

    override suspend fun setAnnotStyle(page: Int, id: Int, rgb: FloatArray?, width: Float) {
        js.invoke("setAnnotStyle", page.toJsNumber(), id.toJsNumber(), rgb?.let(::floats), width.js)
    }

    override suspend fun undoable(): Pair<Boolean, Boolean> =
        (js.invoke("canUndo") as JsBoolean).toBoolean() to (js.invoke("canRedo") as JsBoolean).toBoolean()

    override suspend fun undoEdit(): IntArray = changed(js.invoke("undo"))

    override suspend fun redoEdit(): IntArray = changed(js.invoke("redo"))

    /**
     * The whole file anew, or the bytes opened with the changes appended, into the copy. The
     * core can't append twice to what it saved in memory, so it's opened again either way.
     */
    override suspend fun saveToCopy(): Boolean {
        val incremental = (js.invoke("canSaveIncrementally") as JsBoolean).toBoolean()
        copy.bytes = checkNotNull(js.invoke("save", incremental.toJsBoolean()))
        return true
    }

    /** Nothing outlives the page here to recover from */
    override suspend fun checkpoint(): Boolean = false

    override suspend fun reload(options: Options): Document {
        release()
        return open(copy, password, options)
    }

    override fun close() {
        if (closed) return
        closed = true
        js.close()
    }

    private suspend fun release() {
        if (closed) return
        closed = true
        call { js.close() }
    }

    companion object {
        /** Opens a copy of [copy]'s bytes in the worker */
        suspend fun open(copy: MemoryCopy, password: String?, options: Options): Document {
            val bridge = Bridge.get()
            val opened = call { bridge.open(sliceOf(copy.bytes), copy.fileName, openOptions(password, options.em.toDouble(), options.publisherStyles, options.bookFont, options.maxStore.toDouble())) }
            return WebDocument(opened, copy, password)
        }
    }
}

/** Draws in the worker, beside every other call */
private class WebRenderer(private val js: JsDocument) : Renderer {
    override suspend fun render(page: Int, scale: Float, dark: Boolean, tile: IntRect?, rotation: Int): ImageBitmap {
        val options = if (tile == null) {
            renderOptions(scale.toDouble(), rotation, dark)
        } else {
            tileOptions(scale.toDouble(), rotation, dark, tile.left, tile.top, tile.width, tile.height)
        }
        return image(js.invoke("renderPage", page.toJsNumber(), options, abortable = true))
    }

    override suspend fun thumbnail(page: Int, width: Int, height: Int, dark: Boolean): ImageBitmap =
        image(js.invoke("renderThumbnail", page.toJsNumber(), width.toJsNumber(), height.toJsNumber(), dark.toJsBoolean(), abortable = true))

    private fun image(result: JsAny?): ImageBitmap {
        val rendered = result as JsRendered
        return imageOf(rendered.width, rendered.height, rendered.pixels)
    }

    override fun close() {}
}

// What core.js gives back: plain objects and arrays

private external interface JsOutlineItem : JsAny {
    val title: String
    val page: Int
    val y: Double
    val depth: Int
}

private external interface JsLayer : JsAny {
    val text: String
    val depth: Int
    val kind: Int
    val shown: Boolean
    val locked: Boolean
}

private external interface JsRect : JsAny {
    val x0: Double
    val y0: Double
    val x1: Double
    val y1: Double
}

private external interface JsLink : JsRect {
    val page: Int
    val y: Double
    val uri: String?
}

private external interface JsMatch : JsAny {
    val rects: JsArray<JsRect>
    val context: String?
    val matchStart: Int
    val matchLen: Int
}

private external interface JsFound : JsAny {
    val page: Int
    val y: Double
}

private external interface JsAnnot : JsRect {
    val id: Int
    val type: Int
    val widget: Int
    val readonly: Boolean
    val hasColor: Boolean
    val red: Double
    val green: Double
    val blue: Double
    val borderWidth: Double
    val fontSize: Double
    val contents: String?
    val author: String?
    val modified: Double
    val inReplyTo: Int
    val font: Int
}

private external interface JsChanged : JsAny {
    val kind: Int
    val page: Int
}

private external interface JsRendered : JsAny {
    val width: Int
    val height: Int
    val pixels: JsAny
}

private val Float.js: JsNumber get() = toDouble().toJsNumber()

private fun int(value: JsAny?): Int = (value as JsNumber).toInt()

/** Each page's width, then height, from a Float32Array */
private fun sizesOf(value: JsAny?): List<Size> = (value as Float32Array).let { flat -> List(flat.length / 2) { Size(flat[2 * it], flat[2 * it + 1]) } }

private fun <T> list(array: JsAny?, item: (JsAny?) -> T): List<T> {
    val items = array as JsArray<*>
    return List(items.length) { item(items[it]) }
}

/** Rectangles as `x0, y0, x1, y1` each */
private fun rects(array: JsArray<*>): FloatArray {
    val flat = FloatArray(array.length * 4)
    for (i in 0 until array.length) {
        val r = array[i] as JsRect
        flat[4 * i] = r.x0.toFloat()
        flat[4 * i + 1] = r.y0.toFloat()
        flat[4 * i + 2] = r.x1.toFloat()
        flat[4 * i + 3] = r.y1.toFloat()
    }
    return flat
}

private fun floatsOf(array: JsArray<*>): FloatArray = FloatArray(array.length) { (array[it] as JsNumber).toDouble().toFloat() }

private fun floats(values: FloatArray): Float32Array = Float32Array(values.size).also { for (i in values.indices) it[i] = values[i] }

private fun ints(values: IntArray): Int32Array = Int32Array(values.size).also { for (i in values.indices) it[i] = values[i] }

private fun bytes(values: ByteArray): Uint8Array = Uint8Array(values.size).also { for (i in values.indices) it[i] = values[i] }

private fun changed(value: JsAny?): IntArray {
    val changed = value as JsChanged
    return intArrayOf(changed.kind, changed.page)
}

private fun sliceOf(bytes: JsAny): JsAny = js("bytes.slice()")

private fun openOptions(password: String?, em: Double, publisherStyles: Boolean, bookFont: Int, maxStore: Double): JsAny =
    js("({ password, em, publisherStyles, bookFont, maxStore })")




private fun rewriteOptions(
    compress: Int,
    flattenAnnots: Boolean,
    flattenFields: Boolean,
    redrawFields: Boolean,
    password: Int,
    userPassword: String?,
    ownerPassword: String?,
    denyPrint: Boolean,
    denyCopy: Boolean,
    denyEdit: Boolean,
): JsAny = js("({ compress, flattenAnnots, flattenFields, redrawFields, password, userPassword, ownerPassword, denyPrint, denyCopy, denyEdit })")

private fun renderOptions(scale: Double, rotation: Int, dark: Boolean): JsAny = js("({ scale, rotation, dark })")

private fun tileOptions(scale: Double, rotation: Int, dark: Boolean, x: Int, y: Int, w: Int, h: Int): JsAny =
    js("({ scale, rotation, dark, clip: { x, y, w, h } })")

/** A picture's file bytes as a JS Uint8Array, handed to the worker as they are */
class JsPicture(val bytes: JsAny) : Picture
