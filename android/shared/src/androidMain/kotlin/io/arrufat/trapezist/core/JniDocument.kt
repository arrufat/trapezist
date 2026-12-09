package io.arrufat.trapezist.core

import java.io.File
import java.io.IOException
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext

/**
 * A document open through JNI. The C API wants one thread for every call but rendering, so
 * each document has a thread of its own, behind [onThread]; [JniRenderer]s draw beside it.
 */
internal class JniDocument private constructor(
    internal val handle: Long,
    private val thread: ExecutorCoroutineDispatcher,
    override val copy: FileCopy,
    /** Kept to open the copy again once it's saved anew */
    private val password: String?,
) : Document() {
    override val isReflowable: Boolean = Native.isReflowable(handle)

    override val isPdf: Boolean = Native.isPdf(handle)

    init {
        pageSizes = sizesNow()
    }

    private fun sizesNow(): List<Size> = Native.pageSizes(handle).let { flat -> List(flat.size / 2) { Size(flat[2 * it], flat[2 * it + 1]) } }

    override suspend fun readPageSizes() = onThread { sizesNow() }

    override suspend fun removePages(pages: IntArray) = onThread { Native.deletePages(handle, pages) }

    override suspend fun reorderPages(pages: IntArray, before: Int) = onThread { Native.movePages(handle, pages, before) }

    override suspend fun turnPages(pages: IntArray, degrees: Int) = onThread { Native.rotatePages(handle, pages, degrees) }

    override suspend fun crop(pages: IntArray, margin: Float, toContent: Boolean, sameSize: Boolean) =
        onThread { Native.cropPages(handle, pages, margin, toContent, sameSize) }

    override suspend fun countMatches(pages: IntArray, query: String, options: SearchOptions): IntArray =
        onThread { Native.countMatches(handle, query, options.flags, pages) }

    override suspend fun croppedPages(): BooleanArray = onThread { Native.croppedPages(handle) }

    override suspend fun layers(): List<Layer> = onThread { Native.layers(handle).asList() }

    override suspend fun toggleLayer(index: Int) = onThread { Native.toggleLayer(handle, index) }

    override suspend fun setMetadata(key: String, value: String) = onThread { Native.setMetadata(handle, key, value) }

    override suspend fun insertCopy(at: Int, copy: Copy) = onThread { Native.insertFile(handle, at, (copy as FileCopy).file.path) }

    /** Beside the copy, in the app's files, until written where the user chose */
    /** On its own thread, beside the document's */
    override suspend fun rewrite(rewrite: Rewrite, password: String?): Copy = withContext(Dispatchers.IO) {
        val file = File.createTempFile("rewritten", ".pdf", copy.file.parentFile)
        try {
            Native.rewrite(
                copy.file.path, password ?: this@JniDocument.password, file.path,
                rewrite.compression.ordinal, rewrite.flags, rewrite.password.ordinal, rewrite.userPassword, rewrite.ownerPassword,
            )
        } catch (e: Exception) {
            file.delete()
            throw e
        }
        FileCopy(file, "rewritten")
    }

    override suspend fun extractPages(pages: IntArray): Copy = onThread {
        val file = File.createTempFile("pages", ".pdf", copy.file.parentFile)
        try {
            Native.extractPages(handle, pages, file.path)
        } catch (e: Exception) {
            file.delete()
            throw e
        }
        FileCopy(file, "pages")
    }

    private val renderers = mutableListOf<JniRenderer>()
    private val released = AtomicBoolean(false)

    override suspend fun renderer(name: String): Renderer {
        val created = JniRenderer.create(this, name)
        synchronized(renderers) { renderers += created }
        return created
    }

    /** Runs [block] on the document's thread, where every call but rendering belongs */
    private suspend fun <T> onThread(block: () -> T): T = withContext(thread) { block() }

    override suspend fun metadata(key: String) = onThread { Native.metadata(handle, key) }

    override suspend fun metadataDate(key: String) = onThread { Native.metadataDate(handle, key).takeIf { it != Long.MIN_VALUE } }

    override suspend fun readOutline() = onThread { Native.outline(handle).asList() }

    override suspend fun insertBookmark(title: String, page: Int, y: Float) = onThread { Native.addBookmark(handle, title, page, y) }

    override suspend fun bookmarkEdits(index: Int): Set<BookmarkEdit> = onThread {
        BookmarkEdit.entries.filterTo(mutableSetOf()) { Native.canEditBookmark(handle, index, it.ordinal) }
    }

    override suspend fun changeBookmark(index: Int, edit: BookmarkEdit, title: String?) =
        onThread { Native.editBookmark(handle, index, edit.ordinal, title) }

    override suspend fun readPageLabels() = onThread { Native.pageLabels(handle)?.asList() }

    override suspend fun readLinks(page: Int) = onThread { Native.pageLinks(handle, page).asList() }

    override suspend fun search(page: Int, query: String, options: SearchOptions) = onThread { Native.searchPage(handle, page, query, options.flags).asList() }

    override suspend fun textAt(page: Int, x: Float, y: Float) = onThread { Native.textAt(handle, page, x, y) }

    override suspend fun snapSelection(page: Int, points: FloatArray, mode: Int) = onThread {
        points.copyOf().also { Native.snapSelection(handle, page, it, mode) }
    }

    override suspend fun selectionRects(page: Int, ax: Float, ay: Float, bx: Float, by: Float) = onThread { Native.selectionRects(handle, page, ax, ay, bx, by) }

    override suspend fun selectionText(page: Int, ax: Float, ay: Float, bx: Float, by: Float) = onThread { Native.selectionText(handle, page, ax, ay, bx, by) }

    override suspend fun wordsFrom(page: Int, y: Float) = onThread { Native.wordsFrom(handle, page, y) }

    override suspend fun findNear(words: String, near: Int) = onThread { Native.findNear(handle, words, near) }

    override suspend fun annots(page: Int) = onThread { Native.pageAnnots(handle, page).asList() }

    override suspend fun addTextMarkup(page: Int, kind: Int, rects: FloatArray, rgb: FloatArray) = onThread { Native.addTextMarkup(handle, page, kind, rects, rgb) }

    override suspend fun remark(page: Int, id: Int, kind: Int, rgb: FloatArray) = onThread { Native.remark(handle, page, id, kind, rgb) }

    override suspend fun deleteAnnot(page: Int, id: Int) = onThread { Native.deleteAnnot(handle, page, id) }

    override suspend fun addInk(page: Int, strokes: IntArray, points: FloatArray, width: Float, rgb: FloatArray, opacity: Float) =
        onThread { Native.addInk(handle, page, strokes, points, width, rgb, opacity) }

    override suspend fun addNote(page: Int, x: Float, y: Float, rgb: FloatArray, text: String) = onThread { Native.addNote(handle, page, x, y, rgb, text) }

    override suspend fun setContents(page: Int, id: Int, text: String) = onThread { Native.setAnnotContents(handle, page, id, text) }

    override suspend fun addReply(page: Int, parent: Int, text: String) = onThread { Native.addReply(handle, page, parent, text) }

    override suspend fun addFreeText(page: Int, x: Float, y: Float, text: String, font: Int, size: Float, rgb: FloatArray) =
        onThread { Native.addFreeText(handle, page, x, y, text, font, size, rgb) }

    override suspend fun updateFreeText(page: Int, id: Int, text: String, font: Int, size: Float, rgb: FloatArray) =
        onThread { Native.updateFreeText(handle, page, id, text, font, size, rgb) }

    override suspend fun toggle(page: Int, id: Int) = onThread { Native.toggleWidget(handle, page, id) }

    override suspend fun fill(page: Int, id: Int, text: String) = onThread { Native.setTextWidgetValue(handle, page, id, text) }

    /** [signature]'s key is its picture's path */
    override suspend fun addSignature(page: Int, signature: Signature, x: Float, y: Float, width: Float, height: Float) =
        onThread { Native.addSignature(handle, page, signature.key, x, y, width, height) }

    override suspend fun addImage(page: Int, image: Picture, x: Float, y: Float, maxWidth: Float, maxHeight: Float) =
        onThread { Native.addImage(handle, page, (image as BytePicture).bytes, x, y, maxWidth, maxHeight) }

    override suspend fun addShape(page: Int, shape: Int, ax: Float, ay: Float, bx: Float, by: Float, rgb: FloatArray, width: Float) =
        onThread { Native.addShape(handle, page, shape, ax, ay, bx, by, rgb, width) }

    override suspend fun addRedaction(page: Int, rects: FloatArray, rgb: FloatArray?, text: String) =
        onThread { Native.addRedaction(handle, page, rects, rgb, text) }


    override suspend fun hasRedactions() = onThread { Native.hasRedactions(handle) }

    override suspend fun applyRedactions() = onThread { Native.applyRedactions(handle) }

    override suspend fun transformAnnot(page: Int, id: Int, matrix: FloatArray, borderScale: Float) = onThread { Native.transformAnnot(handle, page, id, matrix, borderScale) }

    override suspend fun setAnnotStyle(page: Int, id: Int, rgb: FloatArray?, width: Float) = onThread { Native.setAnnotStyle(handle, page, id, rgb, width) }

    override suspend fun undoable() = onThread { Native.canUndo(handle) to Native.canRedo(handle) }

    override suspend fun undoEdit() = onThread { Native.undo(handle) }

    override suspend fun redoEdit() = onThread { Native.redo(handle) }

    override suspend fun saveToCopy(): Boolean = onThread {
        if (Native.canSaveIncrementally(handle)) {
            Native.save(handle, copy.file.path, true)
            false
        } else {
            // Written whole beside it, then moved over it
            Native.save(handle, copy.file.path, false)
            true
        }
    }

    override suspend fun checkpoint(): Boolean = onThread {
        Native.canSaveIncrementally(handle).also {
            if (it) {
                Native.save(handle, copy.file.path, true)
                copy.kept = true
            }
        }
    }

    override suspend fun reload(options: Options): Document {
        withContext(Dispatchers.IO) { release() }
        return try {
            open(copy, password, options)
        } catch (e: Exception) {
            copy.close()
            throw e
        }
    }

    override fun close() {
        release()
        copy.close()
    }

    private fun release() {
        if (!released.compareAndSet(false, true)) return
        synchronized(renderers) {
            renderers.forEach { it.close() }
            renderers.clear()
        }
        runBlocking(thread) { Native.close(handle) }
        thread.close()
    }

    companion object {
        /**
         * Opens [copy], which the document then owns; on failure it stays the caller's.
         * @throws PasswordException if [password] is needed, or wrong
         */
        @Throws(IOException::class)
        suspend fun open(copy: FileCopy, password: String?, options: Options): Document {
            val thread = Executors.newSingleThreadExecutor { Thread(it, "tpz-doc") }.asCoroutineDispatcher()
            return try {
                withContext(thread) {
                    val handle = Native.open(copy.file.path, password, options.em, options.publisherStyles, options.bookFont, options.maxStore)
                    JniDocument(handle, thread, copy, password)
                }
            } catch (e: Exception) {
                thread.close()
                throw e
            }
        }
    }
}

/**
 * A document copied into the app's files: MuPDF opens paths, and reopening a content URI's
 * file descriptor as /proc/self/fd/N needs read access to the file behind it, which apps lack
 */
internal class FileCopy(val file: File, name: String) : Copy(name) {
    override val key: String get() = file.path

    override fun close() {
        if (!kept) file.delete()
    }
}
