package io.arrufat.trapezist.core

import android.content.Context
import android.graphics.Color
import android.net.Uri
import android.os.Process
import android.os.SystemClock
import android.provider.OpenableColumns
import android.util.SizeF
import io.arrufat.trapezist.data.Position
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
 * An open document. The C API wants one thread for every call but rendering, so each document
 * has a thread of its own, behind [onThread]; [Renderer]s draw beside it.
 */
class Document private constructor(
    internal val handle: Long,
    private val thread: ExecutorCoroutineDispatcher,
    private val copy: Copy,
    /** Kept to open the copy again once it's saved anew */
    private val password: String?,
) : AutoCloseable {
    val name: String get() = copy.name

    /** As of the last page edit, or its undo or redo; read again on the document's thread */
    @Volatile
    var pageCount: Int = Native.pageCount(handle)
        private set

    /** EPUB, FB2 and the like, laid out to a text size rather than in fixed pages */
    val isReflowable: Boolean = Native.isReflowable(handle)

    /** Only PDFs take annotations and are saved */
    val isPdf: Boolean = Native.isPdf(handle)

    /** In points, as displayed; changed only with [pageCount] */
    @Volatile
    var pageSizes: List<SizeF> = readPageSizes()
        private set

    private fun readPageSizes(): List<SizeF> = Native.pageSizes(handle).let { flat -> List(flat.size / 2) { SizeF(flat[2 * it], flat[2 * it + 1]) } }

    private val renderers = mutableListOf<Renderer>()
    private val released = AtomicBoolean(false)

    /** A renderer on a thread of its own, closed with the document */
    suspend fun renderer(name: String): Renderer {
        val created = Renderer.create(this, name)
        synchronized(renderers) { renderers += created }
        return created
    }

    /** Runs [block] on the document's thread, where every call but rendering belongs */
    internal suspend fun <T> onThread(block: () -> T): T = withContext(thread) { block() }

    private var outlineRead: List<OutlineItem>? = null
    private var labelsRead: List<String?>? = null
    private var labelsDone = false

    /** Depth first; read once */
    suspend fun outline(): List<OutlineItem> = onThread {
        outlineRead ?: Native.outline(handle).asList().also { outlineRead = it }
    }

    /**
     * Each page's label, as "iv", null for a page without; null if none are labelled. Read once.
     */
    suspend fun pageLabels(): List<String?>? = onThread {
        if (!labelsDone) {
            labelsRead = Native.pageLabels(handle)?.asList()
            labelsDone = true
        }
        labelsRead
    }

    private val linksRead = HashMap<Int, List<Link>>()

    /** On the document's thread, after the pages changed: what's kept by page number is read anew */
    private fun pagesChanged() {
        pageSizes = readPageSizes()
        pageCount = pageSizes.size
        outlineRead = null
        labelsRead = null
        labelsDone = false
        linksRead.clear()
    }

    /** A page edit, after which [pageCount], [pageSizes] and the rest are read anew, even if it failed */
    private suspend fun <T> pageEdit(block: () -> T): T = onThread {
        try {
            block()
        } finally {
            pagesChanged()
        }
    }

    /** One undo step; a page at most once, and at least one page must stay */
    suspend fun deletePages(pages: IntArray): Changed = pageEdit {
        Native.deletePages(handle, pages)
        Changed(null, pages = true)
    }

    /** [pages], in that order, before page [before] as numbered now, which may be [pageCount] */
    suspend fun movePages(pages: IntArray, before: Int): Changed = pageEdit {
        Native.movePages(handle, pages, before)
        Changed(null, pages = true)
    }

    /** [degrees] clockwise, a multiple of 90 */
    suspend fun rotatePages(pages: IntArray, degrees: Int): Changed = pageEdit {
        Native.rotatePages(handle, pages, degrees)
        Changed(null, pages = true)
    }

    /** Every page of the PDF at [path] before page [at]; how many went in */
    @Throws(IOException::class)
    suspend fun insertFile(at: Int, path: String): Int = pageEdit { Native.insertFile(handle, at, path) }

    /** [pages], in that order, written to a new PDF at [path] */
    @Throws(IOException::class)
    suspend fun extractPages(pages: IntArray, path: String) = onThread { Native.extractPages(handle, pages, path) }

    /** Read once */
    suspend fun links(page: Int): List<Link> = onThread {
        linksRead.getOrPut(page) { Native.pageLinks(handle, page).asList() }
    }

    /** In reading order */
    suspend fun search(page: Int, query: String, options: SearchOptions): List<SearchMatch> = onThread {
        Native.searchPage(handle, page, query, options.flags).asList()
    }

    /** The word at ([x], [y]) in page points; null if it's not on text */
    suspend fun selectWord(page: Int, x: Float, y: Float): Selection? = onThread {
        if (!Native.textAt(handle, page, x, y)) return@onThread null
        val points = floatArrayOf(x, y, x, y)
        Native.snapSelection(handle, page, points, SNAP_WORD)
        selectionOf(page, points[0], points[1], points[2], points[3])
    }

    suspend fun select(page: Int, ax: Float, ay: Float, bx: Float, by: Float): Selection = onThread {
        selectionOf(page, ax, ay, bx, by)
    }

    suspend fun selectPage(page: Int): Selection = select(page, 0f, 0f, pageSizes[page].width, pageSizes[page].height)

    suspend fun text(selection: Selection): String? = onThread {
        with(selection) { Native.selectionText(handle, page, ax, ay, bx, by) }
    }

    private fun selectionOf(page: Int, ax: Float, ay: Float, bx: Float, by: Float) =
        Selection(page, ax, ay, bx, by, Native.selectionRects(handle, page, ax, ay, bx, by))

    /**
     * Closes this and opens its copy again with [options], as a book laid out anew at another
     * text size, finding the words at [at] in it; where they are is its [Reopened.start]
     */
    @Throws(IOException::class)
    suspend fun reopen(options: Options, at: Position): Reopened {
        val words = onThread { Native.wordsFrom(handle, at.page, at.offset * pageSizes[at.page].height) }
        val count = pageCount
        val document = reload(options)
        // Pages move in proportion, roughly
        val guess = if (document.pageCount == 0) 0 else minOf(document.pageCount - 1, at.page * document.pageCount / maxOf(count, 1))
        val found = words?.let { document.onThread { Native.findNear(document.handle, it, guess) } }
        val start = if (found != null) {
            val page = found[0].toInt()
            Position(page, found[1] / document.pageSizes[page].height)
        } else {
            Position(guess)
        }
        return Reopened(document, start)
    }

    class Reopened(val document: Document, val start: Position)

    /** In drawing order; read anew each time, as edits change them */
    suspend fun annots(page: Int): List<Annot> = onThread { Native.pageAnnots(handle, page).asList() }

    /** One annotation over a selection's [rects]; its id */
    suspend fun addMarkup(page: Int, kind: Markup, rects: FloatArray, color: Int): Int = onThread {
        Native.addTextMarkup(handle, page, kind.ordinal, rects, rgb(color))
    }

    /** Another kind or color for markup; its id, which may change */
    suspend fun remark(page: Int, id: Int, kind: Markup, color: Int): Int = onThread {
        Native.remark(handle, page, id, kind.ordinal, rgb(color))
    }

    suspend fun deleteAnnot(page: Int, id: Int) = onThread { Native.deleteAnnot(handle, page, id) }

    /** [points] as x, y pairs in page points, [strokes] of them in each stroke; its id */
    suspend fun addInk(page: Int, strokes: IntArray, points: FloatArray, width: Float, color: Int): Int = onThread {
        val c = Color.valueOf(color)
        Native.addInk(handle, page, strokes, points, width, floatArrayOf(c.red(), c.green(), c.blue()), c.alpha())
    }

    /** Its icon's corner at ([x], [y]) in page points; its id */
    suspend fun addNote(page: Int, x: Float, y: Float, color: Int, text: String): Int = onThread {
        Native.addNote(handle, page, x, y, rgb(color), text)
    }

    /** A note's text, or another annotation's comment */
    suspend fun setContents(page: Int, id: Int, text: String) = onThread { Native.setAnnotContents(handle, page, id, text) }

    /**
     * Checks or unchecks a checkbox, or chooses a radio button, unchoosing others in its group on
     * any page
     */
    suspend fun toggle(page: Int, id: Int) = onThread { Native.toggleWidget(handle, page, id) }

    suspend fun fill(page: Int, id: Int, text: String) = onThread { Native.setTextWidgetValue(handle, page, id, text) }

    /** The picture at [path], fitted in the box at ([x], [y]), [width] by [height] points */
    suspend fun addSignature(page: Int, path: String, x: Float, y: Float, width: Float, height: Float): Int = onThread {
        Native.addSignature(handle, page, path, x, y, width, height)
    }

    /**
     * Moves and scales an annotation so the box [from] goes to [to], as x0, y0, x1, y1 in points
     */
    suspend fun reframe(page: Int, id: Int, from: FloatArray, to: FloatArray) = onThread {
        val sx = (to[2] - to[0]) / (from[2] - from[0])
        val sy = (to[3] - to[1]) / (from[3] - from[1])
        val matrix = floatArrayOf(sx, 0f, 0f, sy, to[0] - from[0] * sx, to[1] - from[1] * sy)
        Native.transformAnnot(handle, page, id, matrix, (sx + sy) / 2)
    }

    /** [color] null keeps it, [width] 0 keeps it */
    suspend fun restyle(page: Int, id: Int, color: Int?, width: Float = 0f) = onThread {
        Native.setAnnotStyle(handle, page, id, color?.let(::rgb), width)
    }

    /** Whether there's an edit to undo, and one to redo */
    suspend fun undoable(): Pair<Boolean, Boolean> = onThread { Native.canUndo(handle) to Native.canRedo(handle) }

    suspend fun undo(): Changed = onThread { changed(Native.undo(handle)) }

    suspend fun redo(): Changed = onThread { changed(Native.redo(handle)) }

    /** On the document's thread */
    private fun changed(kindAndPage: IntArray): Changed {
        val pages = kindAndPage[0] == CHANGED_PAGES
        if (pages) pagesChanged()
        return Changed(kindAndPage[1].takeIf { kindAndPage[0] == CHANGED_PAGE }, pages)
    }

    /**
     * Writes the changes to its copy: appended to it when MuPDF can, else the whole file
     * anew, which the document can't read on from: [reload] it then, as this returns true
     */
    @Throws(IOException::class)
    suspend fun saveToCopy(): Boolean = onThread {
        if (Native.canSaveIncrementally(handle)) {
            Native.save(handle, copy.file.path, true)
            false
        } else {
            val whole = File(copy.file.path + ".new")
            try {
                Native.save(handle, whole.path, false)
                if (!whole.renameTo(copy.file)) throw IOException("Can't replace ${copy.file}")
            } finally {
                whole.delete()
            }
            true
        }
    }

    /** The copy, as saved, which it was last written to; read it, not the document, meanwhile */
    val file: File get() = copy.file

    /**
     * Writes the changes to the copy, where opening it again finds them, without writing
     * the original; false if the copy can't take them as they are, saved incrementally
     */
    suspend fun checkpoint(): Boolean = onThread {
        Native.canSaveIncrementally(handle).also {
            if (it) {
                Native.save(handle, copy.file.path, true)
                copy.kept = true
            }
        }
    }

    /** Closes this and opens its copy again, as saved */
    @Throws(IOException::class)
    suspend fun reload(options: Options): Document {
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

    /**
     * How to open. [em] is a reflowable document's text size in points, 0 for MuPDF's;
     * [maxStore] the bytes MuPDF may cache, 0 for its default.
     */
    data class Options(val em: Float = 0f, val publisherStyles: Boolean = true, val maxStore: Long = 0)

    /**
     * A document copied to the cache: MuPDF opens paths, and reopening a content URI's file
     * descriptor as /proc/self/fd/N needs read access to the file behind it, which apps lack.
     * Kept between attempts at a password; deleted when closed.
     */
    class Copy internal constructor(internal val file: File, val name: String) : AutoCloseable {
        /** Holds a checkpoint, which outlives the document: [sweepCopies] deletes it once it's forgotten */
        @Volatile
        internal var kept = false

        override fun close() {
            if (!kept) file.delete()
        }
    }

    companion object {
        private const val SNAP_WORD = 1
        private const val CHANGED_PAGE = 0
        private const val CHANGED_PAGES = 2

        private fun rgb(color: Int): FloatArray {
            val c = Color.valueOf(color)
            return floatArrayOf(c.red(), c.green(), c.blue())
        }

        /** In the app's files, which Android doesn't clear as it may a cache, for copies to outlive the process */
        private fun copies(context: Context) = File(context.filesDir, "open")

        /**
         * Deletes the copies a process that died left behind: those older than this one, so
         * never a copy that is being made or is open, and all but [keep].
         */
        suspend fun sweepCopies(context: Context, keep: File?) = withContext(Dispatchers.IO) {
            val started = System.currentTimeMillis() - (SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime())
            copies(context).listFiles()?.forEach { if (it.lastModified() < started && it != keep) it.delete() }
            // Where copies were once made
            File(context.cacheDir, "open").deleteRecursively()
        }

        /** A copy a document [checkpoint]ed before, named [name]; null if it's gone */
        fun copyOf(context: Context, file: File, name: String): Copy? =
            Copy(file, name).takeIf { file.parentFile == copies(context) && file.isFile }?.apply { kept = true }

        /** The copy keeps the name's extension, by which MuPDF tells formats */
        @Throws(IOException::class)
        suspend fun copy(context: Context, uri: Uri): Copy = withContext(Dispatchers.IO) {
            val resolver = context.contentResolver
            val name = resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }?.substringAfterLast('/')?.takeIf { it.isNotBlank() } ?: uri.lastPathSegment.orEmpty()
            val extension = name.substringAfterLast('.', "pdf").lowercase().filter { it in 'a'..'z' || it in '0'..'9' }.ifEmpty { "pdf" }
            val dir = copies(context).apply { mkdirs() }
            val file = File.createTempFile("doc", ".$extension", dir)
            try {
                val input = resolver.openInputStream(uri) ?: throw IOException("Can't read $uri")
                input.use { from -> file.outputStream().use { to -> from.copyTo(to) } }
            } catch (e: Exception) {
                file.delete()
                throw e
            }
            Copy(file, name.substringBeforeLast('.').ifBlank { name })
        }

        /**
         * Opens [copy], which the document then owns; on failure it stays the caller's.
         * @throws PasswordException if [password] is needed, or wrong
         */
        @Throws(IOException::class)
        suspend fun open(copy: Copy, password: String? = null, options: Options = Options()): Document {
            val thread = Executors.newSingleThreadExecutor { Thread(it, "tpz-doc") }.asCoroutineDispatcher()
            return try {
                withContext(thread) {
                    val handle = Native.open(copy.file.path, password, options.em, options.publisherStyles, options.maxStore)
                    Document(handle, thread, copy, password)
                }
            } catch (e: Exception) {
                thread.close()
                throw e
            }
        }
    }
}
