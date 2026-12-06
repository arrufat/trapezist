package io.arrufat.trapezist.core

import android.content.Context
import android.net.Uri
import android.os.Process
import android.os.SystemClock
import android.provider.OpenableColumns
import android.util.SizeF
import io.arrufat.trapezist.data.Position
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExecutorCoroutineDispatcher
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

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
    /** The name its provider gives it, for display */
    val name: String get() = copy.name

    val pageCount: Int = Native.pageCount(handle)

    /** EPUB, FB2 and the like, laid out to a text size rather than with fixed pages */
    val isReflowable: Boolean = Native.isReflowable(handle)

    /** Only PDFs take annotations and are saved */
    val isPdf: Boolean = Native.isPdf(handle)

    /** In points, as displayed; pages never change size */
    val pageSizes: List<SizeF> = Native.pageSizes(handle).let { flat -> List(pageCount) { SizeF(flat[2 * it], flat[2 * it + 1]) } }

    private val renderers = mutableListOf<Renderer>()

    /** A renderer on a thread of its own, closed with the document */
    fun renderer(name: String): Renderer = synchronized(renderers) { Renderer(this, name).also { renderers += it } }

    /** Runs [block] on the document's thread, where every call but rendering belongs */
    internal suspend fun <T> onThread(block: () -> T): T = withContext(thread) { block() }

    private var outlineRead: List<OutlineItem>? = null
    private var labelsRead: List<String?>? = null
    private var labelsDone = false

    /** The table of contents, depth first; read once */
    suspend fun outline(): List<OutlineItem> = onThread {
        outlineRead ?: Native.outline(handle).asList().also { outlineRead = it }
    }

    /** Each page's label, as "iv", null for a page without; null if it labels none. Read once. */
    suspend fun pageLabels(): List<String?>? = onThread {
        if (!labelsDone) {
            labelsRead = Native.pageLabels(handle)?.asList()
            labelsDone = true
        }
        labelsRead
    }

    private val linksRead = HashMap<Int, List<Link>>()

    /** The links on [page]; read once */
    suspend fun links(page: Int): List<Link> = onThread {
        linksRead.getOrPut(page) { Native.pageLinks(handle, page).asList() }
    }

    /** Where [query] occurs on [page], in reading order */
    suspend fun search(page: Int, query: String, options: SearchOptions): List<SearchMatch> = onThread {
        Native.searchPage(handle, page, query, options.flags).asList()
    }

    /** The word at the point, in [page]'s points; null if it's not on text */
    suspend fun selectWord(page: Int, x: Float, y: Float): Selection? = onThread {
        if (!Native.textAt(handle, page, x, y)) return@onThread null
        val points = floatArrayOf(x, y, x, y)
        Native.snapSelection(handle, page, points, 1)
        selectionOf(page, points[0], points[1], points[2], points[3])
    }

    /** The text on [page] from (ax, ay) to (bx, by), in reading order */
    suspend fun select(page: Int, ax: Float, ay: Float, bx: Float, by: Float): Selection = onThread {
        selectionOf(page, ax, ay, bx, by)
    }

    /** Every word on [page] */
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

    /** The annotations on [page], in drawing order; read anew each time, as edits change them */
    suspend fun annots(page: Int): List<Annot> = onThread { Native.pageAnnots(handle, page).asList() }

    /** One annotation over [rects], a selection's; its id */
    suspend fun addMarkup(page: Int, kind: Markup, rects: FloatArray, color: Int): Int = onThread {
        Native.addTextMarkup(handle, page, kind.ordinal, rects, rgb(color))
    }

    /** Makes markup another kind or color; its id, which may change */
    suspend fun remark(page: Int, id: Int, kind: Markup, color: Int): Int = onThread {
        Native.remark(handle, page, id, kind.ordinal, rgb(color))
    }

    suspend fun deleteAnnot(page: Int, id: Int) = onThread { Native.deleteAnnot(handle, page, id) }

    /** A drawing: [points] as x, y pairs in page points, [strokes] of them in each stroke; its id */
    suspend fun addInk(page: Int, strokes: IntArray, points: FloatArray, width: Float, color: Int): Int = onThread {
        Native.addInk(handle, page, strokes, points, width, rgb(color), android.graphics.Color.alpha(color) / 255f)
    }

    /** A note with its icon's corner at ([x], [y]) in page points; its id */
    suspend fun addNote(page: Int, x: Float, y: Float, color: Int, text: String): Int = onThread {
        Native.addNote(handle, page, x, y, rgb(color), text)
    }

    /** A note's text, or another annotation's comment */
    suspend fun setContents(page: Int, id: Int, text: String) = onThread { Native.setAnnotContents(handle, page, id, text) }

    /** Checks or unchecks a checkbox, or chooses a radio button, which unchooses others in its group on any page */
    suspend fun toggle(page: Int, id: Int) = onThread { Native.toggleWidget(handle, page, id) }

    /** A text field's value */
    suspend fun fill(page: Int, id: Int, text: String) = onThread { Native.setTextWidgetValue(handle, page, id, text) }

    /** The signature picture at [path], fitted in the box at ([x], [y]) [width] by [height] points */
    suspend fun addSignature(page: Int, path: String, x: Float, y: Float, width: Float, height: Float): Int = onThread {
        Native.addSignature(handle, page, path, x, y, width, height)
    }

    /** Moves and scales an annotation, so the box at [from] goes to [to], as x0, y0, x1, y1 in points */
    suspend fun reframe(page: Int, id: Int, from: FloatArray, to: FloatArray) = onThread {
        val sx = (to[2] - to[0]) / (from[2] - from[0])
        val sy = (to[3] - to[1]) / (from[3] - from[1])
        val matrix = floatArrayOf(sx, 0f, 0f, sy, to[0] - from[0] * sx, to[1] - from[1] * sy)
        Native.transformAnnot(handle, page, id, matrix, (sx + sy) / 2)
    }

    /** A new [color], null to keep it, and stroke [width], 0 to keep it */
    suspend fun restyle(page: Int, id: Int, color: Int?, width: Float = 0f) = onThread {
        Native.setAnnotStyle(handle, page, id, color?.let(::rgb), width)
    }

    /** Whether there's an edit to undo, and one to redo */
    suspend fun undoable(): Pair<Boolean, Boolean> = onThread { Native.canUndo(handle) to Native.canRedo(handle) }

    suspend fun undo(): Changed = onThread { changed(Native.undo(handle)) }

    suspend fun redo(): Changed = onThread { changed(Native.redo(handle)) }

    private fun changed(kindAndPage: IntArray) = Changed(kindAndPage[1].takeIf { kindAndPage[0] == 0 })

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

    /** MuPDF's metadata, such as `info:Title` or `format`; null if absent */
    suspend fun metadata(key: String): String? = onThread { Native.metadata(handle, key) }

    /** Its renderers first, then the document on its own thread, then its copy */
    override fun close() {
        release()
        copy.close()
    }

    private fun release() {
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
        /** The author new annotations get, in every document; null for none */
        fun setAnnotAuthor(name: String?) = Native.setAnnotAuthor(name)

        private fun rgb(color: Int) = floatArrayOf(
            android.graphics.Color.red(color) / 255f,
            android.graphics.Color.green(color) / 255f,
            android.graphics.Color.blue(color) / 255f,
        )

        /** In the app's files, which Android doesn't clear as it may a cache, for copies to outlive the process */
        private fun copies(context: Context) = File(context.filesDir, "open")

        /**
         * Deletes the copies a process that died left behind: those older than this one, so
         * never a copy that is being made or is open, and but [keep].
         */
        suspend fun sweepCopies(context: Context, keep: File?) = withContext(Dispatchers.IO) {
            val started = System.currentTimeMillis() - (SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime())
            copies(context).listFiles()?.forEach { if (it.lastModified() < started && it != keep) it.delete() }
            // Where copies were once made
            File(context.cacheDir, "open").deleteRecursively()
        }

        /** A copy made before, that a document had [checkpoint]ed, named [name]; null if it's gone */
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
            try {
                val handle = withContext(thread) {
                    Native.open(copy.file.path, password, options.em, options.publisherStyles, options.maxStore)
                }
                return Document(handle, thread, copy, password)
            } catch (e: Exception) {
                thread.close()
                throw e
            }
        }
    }
}
