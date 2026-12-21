package io.arrufat.trapezist.reader

import androidx.compose.runtime.Stable
import androidx.compose.runtime.State
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.Platform
import io.arrufat.trapezist.ViewerHost
import io.arrufat.trapezist.core.AttachmentInfo
import io.arrufat.trapezist.core.BookmarkEdit
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.FieldProps
import io.arrufat.trapezist.core.NumberStyle
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.core.TextWrap
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.resources.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.io.IOException
import org.jetbrains.compose.resources.getPluralString
import org.jetbrains.compose.resources.getString

/** Mutable picker/saver hooks supplied by [Reader] after composition. */
internal class ReaderPickers {
    var pickPicture: () -> Unit = {}
    var pickAttachment: () -> Unit = {}
    var saveBytes: (name: String, mimeType: String, bytes: ByteArray) -> Unit = { _, _, _ -> }
}

/**
 * Serializes document mutations behind a [Mutex] and owns bookmarks, attachments, page operations,
 * OCR, cropping, numbering, metadata, text replacement, and table/image extraction.
 */
@Stable
internal class DocumentEditor(
    val opened: Opened,
    private val scope: CoroutineScope,
    val platform: Platform,
    private val nav: ReaderNavigation,
    private val hostState: State<ViewerHost>,
    private val outlineState: State<List<OutlineItem>?>,
    private val labelsState: State<List<String?>?>,
    private val pickers: ReaderPickers,
    private val showModal: (ReaderModal?) -> Unit,
    private val onSettle: () -> Unit,
    private val activeToolIfAnnotating: () -> Tool?,
) {
    val document get() = opened.document

    /** Serializes edits so each mutation observes the annotation ids produced by the prior edit. */
    private val editing = Mutex()

    private var lastBookmark by mutableStateOf<Int?>(null)

    var cropBusy by mutableStateOf(false)
        private set

    val bookmarks: BookmarkActions? = if (!opened.document.isPdf) {
        null
    } else {
        BookmarkActions(
            add = ::addBookmark,
            can = { index -> opened.document.bookmarkEdits(index) },
            edit = { index, edit ->
                if (edit == BookmarkEdit.Rename) {
                    outlineState.value?.getOrNull(index)?.let { showModal(ReaderModal.BookmarkName(Naming(index, it.title))) }
                } else {
                    editOutline { opened.document.editBookmark(index, edit) }
                }
            },
            last = { lastBookmark },
        )
    }

    /** Suspends until any in-flight serialized edit finishes. */
    suspend fun awaitIdle() = editing.withLock {}

    suspend fun notifyFailed(e: IOException) = platform.notify(e.message ?: getString(Res.string.cant_edit))

    /** Runs [block] on [scope], reporting [IOException]s via toast, then invokes [after]. */
    fun attempt(after: () -> Unit = {}, block: suspend () -> Unit) {
        scope.launch {
            try {
                block()
            } catch (e: IOException) {
                notifyFailed(e)
            }
            after()
        }
    }

    suspend fun copyImage(bytes: ByteArray) =
        platform.notify(getString(if (platform.copyImageToClipboard(bytes)) Res.string.image_copied else Res.string.copy_image_unsupported))

    /** Executes [block] under [editing], notifying on [IOException]; returns `true` on success. */
    suspend fun tryEdit(block: suspend () -> Unit): Boolean = try {
        editing.withLock { block() }
        true
    } catch (e: IOException) {
        notifyFailed(e)
        false
    }

    /** Applies [changed] to [Opened.edits] and reloads the reader when structural pages changed. */
    suspend fun apply(changed: Changed) {
        opened.edits.apply(changed)
        if (changed.pages) {
            hostState.value.onPagesChanged(positionOf(nav.list, nav.rows) ?: Position(), activeToolIfAnnotating())
        }
    }

    fun edit(block: suspend () -> Unit) {
        scope.launch { tryEdit(block) }
    }

    fun editPage(page: Int, block: suspend () -> Unit) = edit {
        block()
        opened.edits.apply(Changed(page))
    }

    fun deleteAnnot(page: Int, id: Int) = editPage(page) { document.deleteAnnot(page, id) }

    fun saveNote(note: Noting, text: String?, reply: String?) {
        showModal(null)
        editPage(note.page) {
            if (text != null) {
                when {
                    note.id == 0 && note.isCaret ->
                        document.addCaret(note.page, note.x, note.y, note.x + 16f, note.y + 16f, note.color, text)
                    note.id == 0 ->
                        document.addNote(note.page, note.x, note.y, note.color, text)
                    else ->
                        document.setContents(note.page, note.id, text)
                }
            }
            if (reply != null) document.addReply(note.page, note.id, reply)
        }
    }

    fun saveFreeText(writing: Writing, text: String, font: TextFont, size: Float, color: Int) {
        showModal(null)
        hostState.value.onUpdateSettings { it.copy(freeTextFont = font, freeTextSize = size, freeTextColor = color) }
        editPage(writing.page) {
            when {
                writing.id == 0 -> document.addFreeText(writing.page, writing.x, writing.y, text, font, size, color)
                text.isBlank() -> document.deleteAnnot(writing.page, writing.id)
                else -> document.updateFreeText(writing.page, writing.id, text, font, size, color)
            }
        }
    }

    fun saveChoice(choice: ChoiceFilling, value: String) {
        showModal(null)
        editPage(choice.field.page) {
            document.setChoiceValue(choice.field.page, choice.field.annot.id, value)
        }
    }

    fun saveFieldProperties(editing: FieldPropsEditing, props: FieldProps) {
        showModal(null)
        editPage(editing.field.page) {
            document.setFieldProps(editing.field.page, editing.field.annot.id, props)
        }
    }

    fun addBookmark() {
        if (!document.isPdf) return
        val page = nav.currentPage.value
        val top = placementOf(nav.rows, nav.list, nav.zoom, page)?.toPoints(Offset(0f, nav.clearTop.toFloat()))?.y ?: 0f
        val label = labelsState.value.pageLabel(page)
        val y = top.coerceIn(0f, document.pageSizes[page].height)
        scope.launch {
            showModal(ReaderModal.BookmarkName(Naming(-1, getString(Res.string.page_named, label), page, y)))
        }
    }

    fun nameBookmark(naming: Naming, title: String) {
        showModal(null)
        editOutline {
            if (naming.index < 0) {
                document.addBookmark(title, naming.page, naming.y)
            } else {
                document.editBookmark(naming.index, BookmarkEdit.Rename, title)
            }
        }
    }

    private fun editOutline(block: suspend () -> Int) = edit {
        lastBookmark = block()
        opened.edits.apply(Changed(null, outline = true))
    }

    /** Retypes [editing] text; prompts via [ReaderModal.AddWholeFont] if a font must be embedded whole. */
    fun retype(editing: EditingText, text: String, styles: List<StyleRun>?, alignment: TextWrap.Alignment?, spacing: Float?) = edit {
        val retype = PendingRetype(editing, text, styles, alignment, spacing)
        val font = document.retypeWholeFont(text, styles)
        if (font != null) showModal(ReaderModal.AddWholeFont(retype.copy(font = font))) else replace(retype)
    }

    fun retypeAddingFont(retype: PendingRetype) = edit { replace(retype) }

    private suspend fun replace(r: PendingRetype) {
        if (document.replaceText(r.editing.page, r.editing.block, r.text, r.styles, r.alignment, r.spacing)) {
            platform.notify(getString(Res.string.edit_text_overflows))
        }
        opened.edits.apply(Changed(r.editing.page))
    }

    fun openAttachmentAnnot(page: Int, annotId: Int) = attempt {
        val info = document.attachments().firstOrNull { it.page == page && it.indexOrObjNum == annotId }
            ?: AttachmentInfo("", 0L, page, annotId)
        showModal(ReaderModal.PageAttachment(PageAttachmentViewing(page, annotId, info)))
    }

    fun saveAttachment(info: AttachmentInfo) = attempt {
        val bytes = document.attachmentData(info)
        val fileName = info.name.ifBlank { "${document.name}-attachment" }
        pickers.saveBytes(fileName, "application/octet-stream", bytes)
    }

    fun addAttachment(name: String, bytes: ByteArray) {
        scope.launch {
            val added = tryEdit {
                document.addAttachment(name, bytes)
                opened.edits.apply(Changed(null))
            }
            if (added) platform.notify(getString(Res.string.attachment_added))
        }
    }

    fun removeAttachment(info: AttachmentInfo) {
        scope.launch {
            val removed = tryEdit {
                document.removeAttachment(info)
                opened.edits.apply(Changed(info.page.takeIf { it >= 0 }))
            }
            if (removed) platform.notify(getString(Res.string.attachment_removed))
        }
    }

    fun deletePageAttachment(viewing: PageAttachmentViewing) {
        showModal(null)
        editPage(viewing.page) {
            document.removeAttachment(viewing.info)
        }
    }

    fun rotateSinglePage(page: Int, degrees: Int) {
        onSettle()
        edit { apply(document.rotatePages(intArrayOf(page), degrees)) }
    }

    fun deleteSinglePage(page: Int) {
        if (document.pageCount <= 1) return
        onSettle()
        edit { apply(document.deletePages(intArrayOf(page))) }
    }

    fun extractSinglePage(page: Int, target: Place) = attempt {
        editing.withLock {
            document.extractPages(intArrayOf(page)).use { platform.documents.write(it, target) }
        }
        platform.notify(getString(Res.string.pages_saved))
    }

    fun insertPagesFromPlace(at: Int, source: Place) {
        onSettle()
        edit {
            platform.documents.fetch(source).use { document.insertPages(at.coerceIn(0, document.pageCount), it) }
            apply(Changed(null, pages = true))
        }
    }

    /** Updates PDF text and UTC epoch-second date metadata entries. */
    suspend fun setProperties(textChanged: Map<String, String>, dateChanged: Map<String, Long?>) {
        tryEdit {
            for ((key, value) in textChanged) document.setMetadata(key, value)
            for ((key, epoch) in dateChanged) document.setMetadataDate(key, epoch)
            apply(Changed(null, metadata = true))
        }
    }

    fun crop(choice: CropChoice) {
        onSettle()
        cropBusy = true
        scope.launch {
            val changed = try {
                editing.withLock { document.cropPages(choice.pages, choice.margin, choice.toContent, choice.sameSize) }
            } catch (e: IOException) {
                notifyFailed(e)
                null
            } finally {
                cropBusy = false
            }
            if (changed == null) return@launch
            showModal(null)
            apply(changed)
        }
    }

    suspend fun setPageNumbering(page: Int, style: NumberStyle, prefix: String, start: Int) {
        onSettle()
        editing.withLock {
            document.setPageNumbering(page, style, prefix, start)
            opened.edits.apply(Changed(null))
        }
        platform.notify(getString(Res.string.numbering_applied))
    }

    suspend fun removePageNumbering(page: Int) {
        onSettle()
        editing.withLock {
            document.removePageNumbering(page)
            opened.edits.apply(Changed(null))
        }
        platform.notify(getString(Res.string.numbering_removed))
    }

    /** Runs in-place OCR on [pages] in a single undo step and returns the recognized page count. */
    suspend fun recognizeText(pages: IntArray, language: String, skipText: Boolean, onProgress: (done: Int) -> Unit): Int {
        onSettle()
        hostState.value.onUpdateSettings { it.copy(ocrLanguage = language) }
        val recognized = editing.withLock {
            val count = document.recognizePages(pages, language, skipText, onProgress)
            if (count > 0) opened.edits.apply(Changed(null))
            count
        }
        if (recognized > 0) {
            platform.notify(getPluralString(Res.plurals.ocr_recognized_pages, recognized, recognized))
        } else {
            platform.notify(getString(Res.string.ocr_nothing_recognized))
        }
        return recognized
    }

    /** Removes invisible OCR text layers from [pages] in a single undo step and returns the changed count. */
    suspend fun removeRecognizedText(pages: IntArray): Int {
        onSettle()
        val removed = editing.withLock {
            val count = document.removeRecognizedText(pages)
            if (count > 0) opened.edits.apply(Changed(null))
            count
        }
        if (removed > 0) {
            platform.notify(getPluralString(Res.plurals.remove_ocr_done, removed, removed))
        } else {
            platform.notify(getString(Res.string.remove_ocr_none_changed))
        }
        return removed
    }

    fun toggleLayer(index: Int) = edit {
        document.toggleLayer(index)
        opened.edits.apply(Changed(null, layers = true))
    }

    fun copyTableAt(page: Int, x: Float, y: Float) = attempt {
        val tsv = document.tableAt(page, x, y, csv = false)
        if (!tsv.isNullOrBlank()) {
            platform.copyText(document.name, tsv)
            platform.notify(getString(Res.string.table_copied))
        }
    }

    fun saveTableCsvAt(page: Int, x: Float, y: Float) = attempt {
        val csv = document.tableAt(page, x, y, csv = true)
        if (!csv.isNullOrBlank()) {
            pickers.saveBytes("${document.name}-table.csv", "text/csv", csv.encodeToByteArray())
        }
    }

    fun copyEmbeddedImage(hit: EmbeddedImageHit, after: () -> Unit = {}) = attempt(after = after) {
        document.extractImage(hit.page, hit.x, hit.y)?.let { copyImage(it.bytes) }
    }

    fun saveEmbeddedImage(hit: EmbeddedImageHit, after: () -> Unit = {}) = attempt(after = after) {
        val extracted = document.extractImage(hit.page, hit.x, hit.y) ?: return@attempt
        val ext = if (extracted.isJpeg) "jpg" else "png"
        val mime = if (extracted.isJpeg) "image/jpeg" else "image/png"
        pickers.saveBytes("${document.name}-image.$ext", mime, extracted.bytes)
    }

    /** Launches page organization once any pending edits finish settling. */
    fun openOrganize(page: Int) {
        onSettle()
        scope.launch {
            awaitIdle()
            hostState.value.onOrganize(page)
        }
    }
}
