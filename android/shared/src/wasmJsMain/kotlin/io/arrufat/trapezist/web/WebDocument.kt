@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.unit.IntRect
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.AttachmentInfo
import io.arrufat.trapezist.core.BookmarkEdit
import io.arrufat.trapezist.core.ChoiceOption
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.DocumentFamily
import io.arrufat.trapezist.core.DocumentFont
import io.arrufat.trapezist.core.ExportFormat
import io.arrufat.trapezist.core.ExtractedImage
import io.arrufat.trapezist.core.FieldProps
import io.arrufat.trapezist.core.FontInfo
import io.arrufat.trapezist.core.FormDataFormat
import io.arrufat.trapezist.core.Layer
import io.arrufat.trapezist.core.Link
import io.arrufat.trapezist.core.ListKind
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.PageNumbering
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.core.Renderer
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.SearchOptions
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.SignatureInfo
import io.arrufat.trapezist.core.Size
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextBlock
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.core.TextWrap
import io.arrufat.trapezist.core.channels
import io.arrufat.trapezist.core.rgb
import io.arrufat.trapezist.core.zipped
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

    override val openPassword: String? get() = password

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
        val layer = it!!.unsafeCast<JsLayer>()
        Layer(layer.text, layer.depth, layer.kind, layer.shown, layer.locked)
    }

    override suspend fun toggleLayer(index: Int) {
        js.invoke("toggleLayer", index.toJsNumber())
    }

    override suspend fun setMetadata(key: String, value: String) {
        js.invoke("setMetadata", key.toJsString(), value.toJsString())
    }

    override suspend fun setMetadataDate(key: String, epochSeconds: Long?) {
        js.invoke("setMetadataDate", key.toJsString(), epochSeconds?.toDouble()?.toJsNumber())
    }

    override suspend fun addBlankPage(at: Int, width: Float, height: Float) {
        js.invoke("insertBlankPage", at.toJsNumber(), width.js, height.js)
    }

    override suspend fun pageNumbering(page: Int): PageNumbering? =
        js.invoke("pageNumbering", page.toJsNumber())?.unsafeCast<JsPageNumbering>()?.let {
            PageNumbering(it.firstPage, it.style, it.prefix, it.start)
        }

    override suspend fun applyPageNumbering(page: Int, style: Int, prefix: String, start: Int) {
        js.invoke("setPageNumbering", page.toJsNumber(), style.toJsNumber(), prefix.toJsString(), start.toJsNumber())
    }

    override suspend fun clearPageNumbering(page: Int) {
        js.invoke("removePageNumbering", page.toJsNumber())
    }

    override suspend fun turnPages(pages: IntArray, degrees: Int) {
        js.invoke("rotatePages", ints(pages), degrees.toJsNumber())
    }

    /** The worker gets a copy of the bytes */
    override suspend fun insertCopy(at: Int, copy: Copy): Int = int(js.invoke("insertPages", at.toJsNumber(), (copy as MemoryCopy).bytes))

    /** In the worker, from the bytes last saved */
    override suspend fun rewrite(rewrite: Rewrite, password: String?): Copy {
        val bridge = Bridge.get()
        val pw = (password ?: this.password)?.toJsString()
        val options = rewriteOptions(
            rewrite.compression.ordinal, rewrite.flattenAnnots, rewrite.flattenFields, rewrite.redrawFields,
            rewrite.password.ordinal, rewrite.userPassword, rewrite.ownerPassword, rewrite.denyPrint, rewrite.denyCopy, rewrite.denyEdit,
        )
        rewrite.customCompress?.let { cc ->
            setCustomCompress(options, cc.garbage, cc.objectStreams, cc.maxEffort, cc.cleanContent, cc.sanitize, cc.subsetFonts, cc.imageDpi, cc.jpegQuality, cc.grayscale)
        }
        rewrite.marks?.let { mk ->
            val markRgb = channels(mk.color)
            setMarkOptions(
                options, mk.text, mk.size.toDouble(), markRgb[0].toDouble(), markRgb[1].toDouble(), markRgb[2].toDouble(),
                mk.opacity.toDouble(), mk.placement.ordinal, mk.margin.toDouble(), mk.atX.toDouble(), mk.atY.toDouble(),
                mk.batesStart != null, (mk.batesStart ?: 1L).toDouble(), mk.batesDigits,
            )
        }
        rewrite.nUp?.let { nup ->
            setNUpOptions(options, nup.perSheet, nup.sheetWidth.toDouble(), nup.sheetHeight.toDouble(), nup.margin.toDouble(), nup.borders)
        }
        rewrite.cut?.let { cut -> setCutOptions(options, cut.cols, cut.rows, cut.overlap.toDouble(), cut.rtl) }
        rewrite.poster?.let { pst ->
            setPosterOptions(
                options, pst.sheetWidth.toDouble(), pst.sheetHeight.toDouble(), pst.scale.toDouble(),
                pst.fitAxis, pst.fitCount, pst.margin.toDouble(), pst.overlap.toDouble(), pst.marks,
            )
        }
        val bytes = call { bridge.call("rewriteExMemory", jsArrayOf(copy.bytes, pw, options)) }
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
        val item = it!!.unsafeCast<JsOutlineItem>()
        OutlineItem(item.title, item.page, item.y.toFloat(), item.depth)
    }

    override suspend fun readPageLabels(): List<String?>? =
        js.invoke("pageLabels")?.let { labels -> list(labels) { (it as JsString?)?.toString() } }

    override suspend fun readLinks(page: Int): List<Link> = list(js.invoke("pageLinks", page.toJsNumber())) {
        val link = it!!.unsafeCast<JsLink>()
        Link(link.x0.toFloat(), link.y0.toFloat(), link.x1.toFloat(), link.y1.toFloat(), link.page, link.y.toFloat(), link.uri)
    }

    override suspend fun search(page: Int, query: String, options: SearchOptions): List<SearchMatch> =
        list(js.invoke("search", page.toJsNumber(), query.toJsString(), options.flags.toJsNumber(), abortable = true)) {
            val match = it!!.unsafeCast<JsMatch>()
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
        js.invoke("findNear", words.toJsString(), near.toJsNumber())?.unsafeCast<JsFound>()?.let { floatArrayOf(it.page.toFloat(), it.y.toFloat()) }

    override suspend fun annots(page: Int): List<Annot> = list(js.invoke("pageAnnots", page.toJsNumber())) {
        val a = it!!.unsafeCast<JsAnnot>()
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

    /** The web keeps no signature files: the core takes the picture's bytes */
    override suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float, ink: FloatArray?): Int {
        val png = WebSignatures.png(signature) ?: throw IOException("The signature is gone")
        return int(js.invoke("addSignature", page.toJsNumber(), bytes(png), x.js, y.js, width.js, height.js, ink?.let(::floats)))
    }

    override suspend fun addImage(page: Int, image: Picture, x: Float, y: Float, maxWidth: Float, maxHeight: Float): Int {
        return int(js.invoke("addImage", page.toJsNumber(), (image as JsPicture).bytes, x.js, y.js, maxWidth.js, maxHeight.js))
    }

    override suspend fun addShape(page: Int, shape: Int, ax: Float, ay: Float, bx: Float, by: Float, rgb: FloatArray, width: Float): Int =
        int(js.invoke("addShape", page.toJsNumber(), shape.toJsNumber(), ax.js, ay.js, bx.js, by.js, floats(rgb), width.js))

    override suspend fun addPolygon(page: Int, points: FloatArray, rgb: FloatArray, width: Float): Int =
        int(js.invoke("addPolygon", page.toJsNumber(), floats(points), floats(rgb), width.js))

    override suspend fun addCaret(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, rgb: FloatArray, text: String): Int =
        int(js.invoke("addCaret", page.toJsNumber(), x0.js, y0.js, x1.js, y1.js, floats(rgb), text.toJsString()))

    override suspend fun setStampImage(page: Int, id: Int, image: Picture) {
        js.invoke("setStampImage", page.toJsNumber(), id.toJsNumber(), (image as JsPicture).bytes)
    }

    override suspend fun addRedaction(page: Int, rects: FloatArray, rgb: FloatArray?, text: String, repeat: Boolean): Int =
        int(js.invoke("addRedactionEx", page.toJsNumber(), floats(rects), rgb?.let(::floats), text.toJsString(), repeat.toJsBoolean()))

    override suspend fun setOverlayText(page: Int, id: Int, text: String) {
        js.invoke("setOverlayText", page.toJsNumber(), id.toJsNumber(), text.toJsString())
    }

    override suspend fun overlayText(page: Int, id: Int): String? =
        (js.invoke("overlayText", page.toJsNumber(), id.toJsNumber()) as JsString?)?.toString()

    override suspend fun setOverlayRepeat(page: Int, id: Int, repeat: Boolean) {
        js.invoke("setOverlayRepeat", page.toJsNumber(), id.toJsNumber(), repeat.toJsBoolean())
    }

    override suspend fun overlayRepeats(page: Int, id: Int): Boolean =
        (js.invoke("overlayRepeats", page.toJsNumber(), id.toJsNumber()) as JsBoolean).toBoolean()

    override suspend fun copyAnnot(page: Int, id: Int): ByteArray =
        byteArrayOf(js.invoke("copyAnnot", page.toJsNumber(), id.toJsNumber()) as Uint8Array)

    override suspend fun pasteAnnot(page: Int, data: ByteArray, x: Float?, y: Float?): Int =
        int(js.invoke("pasteAnnot", page.toJsNumber(), bytes(data), x?.js, y?.js))

    override suspend fun insertLinks(page: Int, rects: FloatArray, uri: String) {
        js.invoke("addLinks", page.toJsNumber(), floats(rects), uri.toJsString())
    }

    override suspend fun addField(page: Int, kind: Int, x0: Float, y0: Float, x1: Float, y1: Float, join: Int): Int =
        int(js.invoke("addField", page.toJsNumber(), kind.toJsNumber(), x0.js, y0.js, x1.js, y1.js, join.toJsNumber()))

    override suspend fun fieldProps(page: Int, id: Int): FieldProps {
        val p = js.invoke("fieldProps", page.toJsNumber(), id.toJsNumber())!!.unsafeCast<JsFieldProps>()
        val opts = list(p.options) {
            val o = it!!.unsafeCast<JsChoiceOption>()
            ChoiceOption(o.label, o.exportValue)
        }
        return FieldProps(p.name, p.tooltip, p.readOnly, p.required, p.multiline, p.value, opts)
    }

    override suspend fun setFieldProps(page: Int, id: Int, props: FieldProps) {
        val opts = JsArray<JsAny?>()
        props.options.forEachIndexed { idx, o -> opts[idx] = choiceOptionObj(o.label, o.exportValue) }
        val jsProps = fieldPropsObj(props.name, props.tooltip, props.value, props.readOnly, props.required, props.multiline, opts)
        js.invoke("setFieldProps", page.toJsNumber(), id.toJsNumber(), jsProps)
    }

    override suspend fun setChoiceValue(page: Int, id: Int, value: String) {
        js.invoke("setChoiceValue", page.toJsNumber(), id.toJsNumber(), value.toJsString())
    }

    override suspend fun textBlockAt(page: Int, x: Float, y: Float): TextBlock? =
        js.invoke("textBlockAt", page.toJsNumber(), x.js, y.js)?.unsafeCast<JsTextBlock>()?.let {
            val band = it.band
            TextBlock(
                it.x0.toFloat(), it.y0.toFloat(), it.x1.toFloat(), it.y1.toFloat(), it.originX.toFloat(), it.originY.toFloat(), it.text, it.fontSize.toFloat(), it.recognized,
                listOf(band.x0.toFloat(), band.y0.toFloat(), band.x1.toFloat(), band.y1.toFloat()),
                it.wrap?.let { w -> TextWrap(w.left.toFloat(), w.right.toFloat(), w.pitch.toFloat(), TextWrap.Alignment.entries[w.alignment]) },
                TextFont.entries[it.family],
                floatsOf(it.rgb).let { c -> rgb(c[0], c[1], c[2]) },
                it.bold,
                it.italic,
                list(it.runs) { r ->
                    val run = r!!.unsafeCast<JsStyleRun>()
                    StyleRun(
                        start = run.start,
                        length = run.length,
                        family = TextFont.entries.getOrNull(run.family),
                        familyName = run.familyName,
                        size = run.size.toFloat(),
                        color = floatsOf(run.rgb).let { c -> rgb(c[0], c[1], c[2]) },
                        bold = run.bold,
                        italic = run.italic,
                        underline = run.underline,
                        strikethrough = run.strikethrough,
                        highlight = run.highlight?.let { h -> floatsOf(h).let { c -> rgb(c[0], c[1], c[2]) } },
                        documentFont = run.documentFont,
                    )
                },
                it.spacing.toFloat(),
                ListKind.entries.getOrElse(it.list) { ListKind.None },
            )
        }

    override suspend fun replaceText(
        page: Int,
        remove: FloatArray,
        text: String,
        originX: Float,
        originY: Float,
        font: Int,
        size: Float,
        rgb: FloatArray?,
        wrap: TextWrap?,
        recognized: Boolean,
        alignment: Int,
        spacing: Float,
        styles: List<StyleRun>,
    ): Boolean {
        fun flag(b: Boolean?) = when (b) { null -> -1; true -> 1; false -> 0 }
        val runs = JsArray<JsAny?>()
        styles.forEachIndexed { i, r ->
            runs[i] = styleRunObj(
                r.start, r.length, r.family?.ordinal ?: -1, r.familyName, (r.size ?: 0f).toDouble(),
                r.color?.let { floats(channels(it)) }, r.highlight?.let { floats(channels(it)) },
                flag(r.bold), flag(r.italic), flag(r.underline), flag(r.strikethrough), r.documentFont ?: 0,
            )
        }
        return (js.invoke(
            "replaceText", page.toJsNumber(), floats(remove), text.toJsString(),
            originX.js, originY.js, font.toJsNumber(), size.js, rgb?.let(::floats),
            wrap?.let { textWrapObj(it.left, it.right, it.pitch, it.alignment.ordinal) }, recognized.toJsBoolean(),
            alignment.toJsNumber(), spacing.js, runs,
        ) as JsBoolean?)?.toBoolean() == true
    }

    override suspend fun tableAt(page: Int, x: Float, y: Float, csv: Boolean): String? =
        (js.invoke("tableAt", page.toJsNumber(), x.js, y.js, csv.toJsBoolean()) as JsString?)?.toString()

    override suspend fun imageAt(page: Int, x: Float, y: Float): Boolean =
        (js.invoke("imageAt", page.toJsNumber(), x.js, y.js) as JsBoolean).toBoolean()

    override suspend fun extractImage(page: Int, x: Float, y: Float): ExtractedImage? =
        js.invoke("extractImage", page.toJsNumber(), x.js, y.js)?.unsafeCast<JsExtractedImage>()?.let {
            ExtractedImage(byteArrayOf(it.bytes), it.isJpeg)
        }

    override suspend fun renderAreaPng(page: Int, x0: Float, y0: Float, x1: Float, y1: Float, scale: Float): ByteArray =
        byteArrayOf(js.invoke("renderAreaPng", page.toJsNumber(), x0.js, y0.js, x1.js, y1.js, scale.js) as Uint8Array)

    override suspend fun hasFormFields(): Boolean = (js.invoke("hasFormFields") as JsBoolean).toBoolean()

    override suspend fun exportFormData(format: FormDataFormat): ByteArray =
        byteArrayOf(js.invoke("exportFormData", format.ordinal.toJsNumber(), "$name.pdf".toJsString()) as Uint8Array)

    override suspend fun importFormData(bytes: ByteArray): Int =
        int(js.invoke("importFormData", bytes(bytes)))

    override suspend fun documentFamilies(): List<DocumentFamily> = list(js.invoke("documentFamilies")) {
        val family = it!!.unsafeCast<JsDocumentFamily>()
        DocumentFamily(
            family.name,
            TextFont.entries.getOrNull(family.family),
            list(family.faces) { face ->
                val f = face!!.unsafeCast<JsDocumentFont>()
                DocumentFont(f.id, f.name, f.familyName, f.family, f.bold, f.italic, f.hasFile)
            },
        )
    }

    override suspend fun documentFontFile(id: Int): ByteArray? =
        (js.invoke("documentFontFile", id.toJsNumber()) as Uint8Array?)?.let(::byteArrayOf)

    override suspend fun fonts(): List<FontInfo> = list(js.invoke("fonts")) {
        val f = it!!.unsafeCast<JsFontInfo>()
        FontInfo(f.name, f.type, f.embedded, f.subset)
    }

    override suspend fun attachments(): List<AttachmentInfo> = list(js.invoke("attachments")) {
        val a = it!!.unsafeCast<JsAttachment>()
        AttachmentInfo(a.name, a.description, a.size.toLong(), a.page, a.indexOrObjNum)
    }

    override suspend fun attachmentData(attachment: AttachmentInfo): ByteArray =
        byteArrayOf(js.invoke("attachmentData", attachment.page.toJsNumber(), attachment.indexOrObjNum.toJsNumber()) as Uint8Array)

    override suspend fun addAttachment(name: String, data: ByteArray) {
        js.invoke("addAttachment", name.toJsString(), bytes(data))
    }

    override suspend fun addAttachmentIcon(page: Int, x: Float, y: Float, name: String, data: ByteArray): Int =
        int(js.invoke("addAttachmentIcon", page.toJsNumber(), x.js, y.js, name.toJsString(), bytes(data)))

    override suspend fun removeAttachment(attachment: AttachmentInfo) {
        js.invoke("removeAttachment", attachment.page.toJsNumber(), attachment.indexOrObjNum.toJsNumber())
    }

    override suspend fun signatures(): List<SignatureInfo> = signatureInfos("listSignatures")

    /** In the worker, behind the page */
    override suspend fun checkedSignatures(): List<SignatureInfo> = signatureInfos("signatures")

    private suspend fun signatureInfos(method: String): List<SignatureInfo> = list(js.invoke(method)) {
        val s = it!!.unsafeCast<JsSignature>()
        SignatureInfo(
            s.signer, s.issuer, s.date.toLong(), s.reason, s.location, s.page, s.objNum, s.verdict, s.severity,
            s.timestamp, s.timestampTime.toLong(), s.timestampServer, s.revocation, s.revokedAt.toLong(), s.changed, s.removable,
        )
    }

    override suspend fun hasRecognizedText(): Boolean = (js.invoke("hasRecognizedText") as JsBoolean).toBoolean()

    /** The web build has no OCR: never reads any page */
    override suspend fun recognizePages(pages: IntArray, language: String, skipText: Boolean, onProgress: (done: Int) -> Unit): Int =
        int(js.invoke("recognizePages", pages.takeIf { it.isNotEmpty() }?.let(::ints), language.toJsString(), skipText.toJsBoolean()))

    override suspend fun removeRecognizedText(pages: IntArray): Int =
        int(js.invoke("removeRecognizedText", pages.takeIf { it.isNotEmpty() }?.let(::ints)))

    override suspend fun needsRepair(): Boolean = (js.invoke("needsRepair") as JsBoolean).toBoolean()

    override suspend fun isUnrestricted(password: String?): Boolean {
        val bridge = Bridge.get()
        return (call { bridge.call("isUnrestrictedMemory", jsArrayOf(copy.bytes, (password ?: this.password)?.toJsString())) } as JsBoolean).toBoolean()
    }

    override suspend fun export(format: ExportFormat, pages: IntArray?, dpi: Int): Copy {
        val chosen = pages?.takeIf { it.isNotEmpty() }
        val out = checkNotNull(js.invoke("exportMemory", format.ordinal.toJsNumber(), chosen?.let(::ints), dpi.toJsNumber(), name.toJsString()))
        val extension = if (format.zipped(chosen?.size ?: pageCount)) "zip" else format.extension
        return MemoryCopy(out, "$name.$extension", name)
    }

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
        val rendered = result!!.unsafeCast<JsRendered>()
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

private external interface JsChoiceOption : JsAny {
    val label: String
    val exportValue: String
}

private external interface JsFieldProps : JsAny {
    val name: String
    val tooltip: String
    val value: String
    val options: JsArray<JsChoiceOption>
    val readOnly: Boolean
    val required: Boolean
    val multiline: Boolean
}

private external interface JsTextBlock : JsRect {
    val originX: Double
    val originY: Double
    val text: String
    val fontSize: Double
    val recognized: Boolean
    val band: JsRect
    val wrap: JsTextWrap?
    val family: Int
    val rgb: JsArray<JsNumber>
    val bold: Boolean
    val italic: Boolean
    val runs: JsArray<JsAny?>
    val spacing: Double
    val list: Int
}

private external interface JsStyleRun : JsAny {
    val start: Int
    val length: Int
    val family: Int
    val familyName: String?
    val size: Double
    val rgb: JsArray<JsNumber>
    val highlight: JsArray<JsNumber>?
    val bold: Boolean
    val italic: Boolean
    val underline: Boolean
    val strikethrough: Boolean
    val documentFont: Int?
}

private external interface JsDocumentFamily : JsAny {
    val name: String
    val family: Int
    val faces: JsArray<JsAny>
}

private external interface JsDocumentFont : JsAny {
    val id: Int
    val name: String
    val familyName: String
    val family: Int
    val bold: Boolean
    val italic: Boolean
    val hasFile: Boolean
}

private external interface JsTextWrap : JsAny {
    val left: Double
    val right: Double
    val pitch: Double
    val alignment: Int
}

private external interface JsExtractedImage : JsAny {
    val bytes: Uint8Array
    val isJpeg: Boolean
}

private external interface JsPageNumbering : JsAny {
    val firstPage: Int
    val style: Int
    val prefix: String
    val start: Int
}

private external interface JsFontInfo : JsAny {
    val name: String
    val type: String
    val embedded: Boolean
    val subset: Boolean
}

private external interface JsAttachment : JsAny {
    val size: Double
    val name: String
    val description: String
    val page: Int
    val indexOrObjNum: Int
}

private external interface JsSignature : JsAny {
    val date: Double
    val timestampTime: Double
    val revokedAt: Double
    val signer: String
    val issuer: String
    val reason: String
    val location: String
    val timestampServer: String
    val page: Int
    val objNum: Int
    val verdict: Int
    val severity: Int
    val timestamp: Int
    val revocation: Int
    val changed: Int
    val removable: Boolean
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
        val r = array[i]!!.unsafeCast<JsRect>()
        flat[4 * i] = r.x0.toFloat()
        flat[4 * i + 1] = r.y0.toFloat()
        flat[4 * i + 2] = r.x1.toFloat()
        flat[4 * i + 3] = r.y1.toFloat()
    }
    return flat
}

private fun floatsOf(array: JsArray<*>): FloatArray = FloatArray(array.length) { (array[it] as JsNumber).toDouble().toFloat() }

private fun floats(values: FloatArray): Float32Array = Float32Array(values.size).also { for (i in values.indices) it[i] = values[i] }

internal fun ints(values: IntArray): Int32Array = Int32Array(values.size).also { for (i in values.indices) it[i] = values[i] }

private fun changed(value: JsAny?): IntArray {
    val changed = value!!.unsafeCast<JsChanged>()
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

private fun setCustomCompress(
    opts: JsAny,
    garbage: Int,
    objectStreams: Boolean,
    maxEffort: Boolean,
    cleanContent: Boolean,
    sanitize: Boolean,
    subsetFonts: Boolean,
    imageDpi: Int,
    jpegQuality: Int,
    grayscale: Boolean,
) {
    js("Object.assign(opts, { hasCustomCompress: true, garbage, objectStreams, maxEffort, cleanContent, sanitize, subsetFonts, imageDpi, jpegQuality, grayscale })")
}

private fun setMarkOptions(
    opts: JsAny,
    markText: String,
    markSize: Double,
    markR: Double,
    markG: Double,
    markB: Double,
    markOpacity: Double,
    markPlacement: Int,
    markMargin: Double,
    markAtX: Double,
    markAtY: Double,
    isBates: Boolean,
    batesStart: Double,
    batesDigits: Int,
) {
    js("Object.assign(opts, { hasMark: true, markText, markSize, markR, markG, markB, markOpacity, markPlacement, markMargin, markAtX, markAtY, isBates, batesStart, batesDigits })")
}

private fun setNUpOptions(opts: JsAny, nUpPerSheet: Int, nUpSheetW: Double, nUpSheetH: Double, nUpMargin: Double, nUpBorders: Boolean) {
    js("Object.assign(opts, { hasNUp: true, nUpPerSheet, nUpSheetW, nUpSheetH, nUpMargin, nUpBorders })")
}

private fun setCutOptions(opts: JsAny, cutCols: Int, cutRows: Int, cutOverlap: Double, cutRtl: Boolean) {
    js("Object.assign(opts, { hasCut: true, cutCols, cutRows, cutOverlap, cutRtl })")
}

private fun setPosterOptions(
    opts: JsAny,
    posterSheetW: Double,
    posterSheetH: Double,
    posterScale: Double,
    posterFitAxis: Int,
    posterFitCount: Int,
    posterMargin: Double,
    posterOverlap: Double,
    posterMarks: Boolean,
) {
    js("Object.assign(opts, { hasPoster: true, posterSheetW, posterSheetH, posterScale, posterFitAxis, posterFitCount, posterMargin, posterOverlap, posterMarks })")
}

private fun choiceOptionObj(label: String, exportValue: String): JsAny = js("({ label, exportValue })")

private fun textWrapObj(left: Float, right: Float, pitch: Float, alignment: Int): JsAny = js("({ left, right, pitch, alignment })")

/** A run as core.js takes it: flags -1 kept; highlight null for none */
private fun styleRunObj(
    start: Int,
    length: Int,
    family: Int,
    familyName: String?,
    size: Double,
    rgb: JsAny?,
    highlight: JsAny?,
    bold: Int,
    italic: Int,
    underline: Int,
    strikethrough: Int,
    documentFont: Int,
): JsAny = js("({ start, length, family, familyName, size, rgb, highlight, bold: bold < 0 ? null : bold == 1, italic: italic < 0 ? null : italic == 1, underline: underline < 0 ? null : underline == 1, strikethrough: strikethrough < 0 ? null : strikethrough == 1, documentFont })")

private fun fieldPropsObj(
    name: String,
    tooltip: String,
    value: String,
    readOnly: Boolean,
    required: Boolean,
    multiline: Boolean,
    options: JsArray<JsAny?>,
): JsAny = js("({ name, tooltip, value, readOnly, required, multiline, options })")

private fun renderOptions(scale: Double, rotation: Int, dark: Boolean): JsAny = js("({ scale, rotation, dark })")

private fun tileOptions(scale: Double, rotation: Int, dark: Boolean, x: Int, y: Int, w: Int, h: Int): JsAny =
    js("({ scale, rotation, dark, clip: { x, y, w, h } })")

/** A picture's file bytes as a JS Uint8Array, handed to the worker as they are */
class JsPicture(val bytes: JsAny) : Picture
