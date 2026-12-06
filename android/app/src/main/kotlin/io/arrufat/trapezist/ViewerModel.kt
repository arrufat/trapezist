package io.arrufat.trapezist

import android.app.ActivityManager
import android.app.Application
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.widget.Toast
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import androidx.core.net.toUri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.viewModelScope
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.PasswordException
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Recent
import io.arrufat.trapezist.data.Recents
import io.arrufat.trapezist.data.Source
import io.arrufat.trapezist.reader.Edits
import io.arrufat.trapezist.reader.Spreads
import io.arrufat.trapezist.reader.Thumbnails
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.IOException

/** MuPDF's own text size for books, in points */
const val DefaultTextSize = 12f

/** The text sizes offered for books */
val TextSizes = 8f..32f

/**
 * An open document, where it came from and where reading stopped last time, with renderers
 * for its pages and for thumbnails; closing the document closes them too. Saving a copy
 * makes the copy where it comes from; [stamp] is how that was when last read or written.
 */
class Opened(val document: Document, uri: Uri, val start: Position, internal var stamp: Source.Stamp) : AutoCloseable {
    var uri by mutableStateOf(uri)
        internal set

    val renderer = document.renderer("pages")

    /** Apart, so thumbnails never wait behind the page being read */
    val thumbs = document.renderer("thumbs")

    val thumbnails = Thumbnails(thumbs)

    val edits = Edits()

    override fun close() = document.close()
}

sealed interface Viewing {
    /** The recent documents */
    data object Nothing : Viewing

    data object Opening : Viewing

    class Open(val opened: Opened) : Viewing

    /**
     * The copy waits for a password: [wrong] after a failed attempt, [checking] while one is
     * tried
     */
    class NeedsPassword(
        internal val uri: Uri,
        internal val copy: Document.Copy,
        internal val stamp: Source.Stamp,
        val wrong: Boolean = false,
        val checking: Boolean = false,
    ) : Viewing {
        val name: String get() = copy.name
    }

    /** A string resource saying why */
    class Failed(val message: Int, val detail: String? = null) : Viewing
}

/** Why a save stopped short, for the reader to ask what next */
sealed interface SaveProblem {
    /** The original can't be written, as a mail attachment: a copy can */
    data object ReadOnly : SaveProblem

    /** The original changed since it was opened, elsewhere */
    data object Changed : SaveProblem

    class Failed(val detail: String?) : SaveProblem
}

/**
 * The document on screen, kept open across configuration changes, and the recent ones. Its
 * URI is saved, so a new process opens it again, if its read grant survived.
 */
class ViewerModel(application: Application, private val saved: SavedStateHandle) : AndroidViewModel(application) {
    var viewing: Viewing by mutableStateOf(Viewing.Nothing)
        private set

    private val recents = Recents.get(application)

    val recentItems: Flow<List<Recent>> = recents.items

    private var job: Job? = null

    private val settings = application.getSharedPreferences("settings", Context.MODE_PRIVATE)

    /** Books' text size in points, the same for every book */
    var textSize by mutableFloatStateOf(settings.getFloat(TEXT_SIZE, DefaultTextSize))
        private set

    /** How pages are laid out, the same for every document */
    var spreads by mutableStateOf(settings.getString(SPREADS, null)?.let { name -> Spreads.entries.firstOrNull { it.name == name } } ?: Spreads.Auto)
        private set

    fun changeSpreads(choice: Spreads) {
        spreads = choice
        settings.edit { putString(SPREADS, choice.name) }
    }

    var saveProblem by mutableStateOf<SaveProblem?>(null)
        private set

    /** What to do once the document is saved or its changes discarded, while asking which */
    var leaving by mutableStateOf<(() -> Unit)?>(null)
        private set

    /** What to do once a save that stopped short to ask something succeeds */
    private var afterSave: (() -> Unit)? = null

    /** Where reading is in the open document */
    private var position = Position()

    init {
        background.launch { Document.sweepCopies(application) }
        saved.get<Uri>(URI)?.let { open(it, quiet = true) }
    }

    /**
     * [quiet] for a URI the user didn't just choose, as one restored after the process died,
     * or a task's old intent that Android delivers again: a lost read grant then shows
     * nothing rather than an error.
     */
    fun open(uri: Uri, quiet: Boolean = false) {
        saved[URI] = uri
        start(Viewing.Opening) { load(uri, quiet) }
    }

    /** Back to the recent documents */
    fun closeDocument() {
        job?.cancel()
        close()
        saved.remove<Uri>(URI)
    }

    fun dismissFailure() {
        if (viewing is Viewing.Failed) viewing = Viewing.Nothing
    }

    fun forget(recent: Recent) {
        background.launch { recents.remove(recent.uri.toUri()) }
    }

    /** Where reading is, to start there next time */
    fun moved(opened: Opened, position: Position) {
        this.position = position
        background.launch { recents.moved(opened.uri, position) }
    }

    /** Does [then] now, unless there are changes to save: then asks first, through [leaving] */
    fun leave(then: () -> Unit) {
        val opened = (viewing as? Viewing.Open)?.opened
        if (opened != null && opened.edits.unsaved) leaving = then else then()
    }

    fun saveAndLeave() {
        val then = leaving ?: return
        leaving = null
        save(then = then)
    }

    fun discardAndLeave() {
        val then = leaving ?: return
        leaving = null
        then()
    }

    fun stay() {
        leaving = null
    }

    fun dismissSaveProblem() {
        saveProblem = null
        afterSave = null
    }

    /** While a place for a copy is chosen; what was to follow the save still does */
    fun beginCopy() {
        saveProblem = null
    }

    /**
     * Writes the changes to where the document came from, or to [to], a new file it then
     * comes from. Stops short, with [saveProblem] saying why, if the original can't be
     * written or changed meanwhile, unless [overwrite]; [then] follows a save that succeeds.
     */
    fun save(overwrite: Boolean = false, to: Uri? = null, then: (() -> Unit)? = afterSave) {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (opened.edits.saving || !opened.document.isPdf) return
        saveProblem = null
        afterSave = null
        opened.edits.saving = true
        val context = getApplication<Application>()
        viewModelScope.launch {
            try {
                val target = to ?: opened.uri
                if (to == null && !Source.canWrite(context, target)) {
                    saveProblem = SaveProblem.ReadOnly
                    afterSave = then
                    return@launch
                }
                if (to == null && !overwrite && Source.stamp(context, target) != opened.stamp) {
                    saveProblem = SaveProblem.Changed
                    afterSave = then
                    return@launch
                }
                // Once begun, finished: the copy and the original must agree
                val reload = withContext(NonCancellable) {
                    opened.document.saveToCopy().also { Source.write(context, target, opened.document.file) }
                }
                // Nothing may draw from the document while it's opened again
                if (reload) viewing = Viewing.Opening
                val reloaded = if (reload) withContext(NonCancellable) { opened.document.reload(options()) } else null
                if (to != null) {
                    recents.keepGrant(to)
                    recents.moved(to, position)
                }
                val stamp = Source.stamp(context, target)
                if (reloaded != null) {
                    // Written anew, so read anew; the old one is closed
                    val again = Opened(reloaded, target, position, stamp)
                    viewing = Viewing.Open(again)
                    remember(again)
                } else {
                    opened.uri = target
                    opened.stamp = stamp
                    opened.edits.saved()
                    if (to != null) remember(opened)
                }
                Toast.makeText(context, R.string.saved, Toast.LENGTH_SHORT).show()
                then?.invoke()
            } catch (e: Exception) {
                if (e !is IOException && e !is SecurityException) throw e
                // Saved, but not opened again
                if (viewing == Viewing.Opening) viewing = Viewing.Failed(R.string.cant_open, e.message) else saveProblem = SaveProblem.Failed(e.message)
            } finally {
                opened.edits.saving = false
            }
        }
    }

    /**
     * Lays the open book out again at [size] points, keeping the words at [at] in view; the
     * size stays for other books
     */
    fun changeTextSize(size: Float, at: Position) {
        if (size == textSize) return
        textSize = size
        settings.edit { putFloat(TEXT_SIZE, size) }
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.document.isReflowable) return
        job?.cancel()
        viewing = Viewing.Opening
        job = viewModelScope.launch {
            val result = withContext(NonCancellable) {
                try {
                    val again = opened.document.reopen(options(), at)
                    Viewing.Open(Opened(again.document, opened.uri, again.start, opened.stamp))
                } catch (e: IOException) {
                    Viewing.Failed(R.string.cant_open, e.message)
                }
            }
            if (!isActive) {
                discard(result)
                return@launch
            }
            viewing = result
            if (result is Viewing.Open) {
                remember(result.opened)
                recents.moved(opened.uri, result.opened.start)
            }
        }
    }

    /** Tries [password] on the document waiting for one; never kept */
    fun submitPassword(password: String) {
        val pending = viewing as? Viewing.NeedsPassword ?: return
        if (pending.checking) return
        job?.cancel()
        viewing = Viewing.NeedsPassword(pending.uri, pending.copy, pending.stamp, checking = true)
        start(null) { attempt(pending.uri, pending.copy, password, pending.stamp) }
    }

    /** Gives up on the document waiting for a password */
    fun cancelPassword() {
        if (viewing is Viewing.NeedsPassword) closeDocument()
    }

    /** Shows [meanwhile], unless null, and then what [load] gives */
    private fun start(meanwhile: Viewing?, load: suspend () -> Viewing) {
        job?.cancel()
        if (meanwhile != null) {
            close()
            viewing = meanwhile
        }
        job = viewModelScope.launch {
            // Not cancellable midway, so a document or its copy is never dropped unclosed
            val result = withContext(NonCancellable) { load() }
            if (!isActive) {
                discard(result)
                return@launch
            }
            viewing = result
            if (result is Viewing.Open) remember(result.opened)
        }
    }

    private suspend fun load(uri: Uri, quiet: Boolean): Viewing = try {
        recents.keepGrant(uri)
        val stamp = Source.stamp(getApplication(), uri)
        attempt(uri, Document.copy(getApplication(), uri), null, stamp)
    } catch (e: IOException) {
        Viewing.Failed(R.string.cant_open, e.message)
    } catch (_: SecurityException) {
        if (quiet) {
            // An old intent's grant, gone with its process; a new one may follow with the
            // same document, whose place is kept
            saved.remove<Uri>(URI)
            Viewing.Nothing
        } else {
            // A recent document whose grant is gone can't be opened again
            recents.remove(uri)
            Viewing.Failed(R.string.no_access)
        }
    }

    /** Opens [copy], which is closed unless it opens or waits for a password */
    private suspend fun attempt(uri: Uri, copy: Document.Copy, password: String?, stamp: Source.Stamp): Viewing = try {
        val start = recents.find(uri)?.position ?: Position()
        position = start
        Viewing.Open(Opened(Document.open(copy, password, options()), uri, start, stamp))
    } catch (_: PasswordException) {
        Viewing.NeedsPassword(uri, copy, stamp, wrong = password != null)
    } catch (e: IOException) {
        copy.close()
        Viewing.Failed(R.string.cant_open, e.message)
    }

    /** Puts it first among the recent documents, with a cover the first time */
    private suspend fun remember(opened: Opened) {
        val document = opened.document
        recents.opened(opened.uri, document.name, document.pageCount, System.currentTimeMillis())
        if (recents.cover(opened.uri.toString()).exists() || document.pageCount == 0) return
        try {
            val cover = opened.thumbs.thumbnail(0, CoverWidth, CoverHeight)
            withContext(Dispatchers.IO) {
                recents.saveCover(opened.uri) { cover.compress(Bitmap.CompressFormat.WEBP_LOSSY, 85, it) }
            }
            cover.recycle()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // Closed meanwhile, or the page didn't draw: no cover, then
        }
    }

    /**
     * MuPDF's cache sized to the device: half the heap Android gives apps like this one, a
     * fair measure of its memory, between 32 and 256 MB
     */
    private fun options(): Document.Options {
        val activities = getApplication<Application>().getSystemService(ActivityManager::class.java)
        val megabytes = (activities.memoryClass / 2).coerceIn(32, 256)
        return Document.Options(em = textSize, maxStore = megabytes * 1024L * 1024L)
    }

    private fun close() {
        val was = viewing
        viewing = Viewing.Nothing
        discard(was)
    }

    private fun discard(viewing: Viewing) {
        when (viewing) {
            // Off the main thread: closing waits for the renders in progress
            is Viewing.Open -> background.launch { viewing.opened.close() }
            is Viewing.NeedsPassword -> background.launch { viewing.copy.close() }
            else -> {}
        }
    }

    override fun onCleared() {
        job?.cancel()
        close()
    }

    private companion object {
        const val URI = "uri"
        const val TEXT_SIZE = "text_size"
        const val SPREADS = "spreads"

        /** Covers in pixels: two columns of a phone's grid, at its density */
        const val CoverWidth = 360
        const val CoverHeight = 480

        /** Outlives the model, which is cleared before its document is closed */
        val background = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    }
}
