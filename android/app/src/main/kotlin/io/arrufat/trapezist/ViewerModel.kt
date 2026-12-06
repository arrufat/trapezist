package io.arrufat.trapezist

import android.app.ActivityManager
import android.app.Application
import android.graphics.Bitmap
import android.net.Uri
import android.widget.Toast
import androidx.annotation.StringRes
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.net.toUri
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.viewModelScope
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.PasswordException
import io.arrufat.trapezist.core.Renderer
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Recent
import io.arrufat.trapezist.data.Recents
import io.arrufat.trapezist.data.Recovery
import io.arrufat.trapezist.data.RecoveryStore
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.SettingsStore
import io.arrufat.trapezist.data.Source
import io.arrufat.trapezist.data.Spreads
import io.arrufat.trapezist.reader.Edits
import io.arrufat.trapezist.reader.Thumbnails
import java.io.File
import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class Opened private constructor(
    val document: Document,
    uri: Uri,
    val start: Position,
    internal var stamp: Source.Stamp,
    val renderer: Renderer,
    /** Separate from [renderer] so thumbnails never wait behind page renders. */
    val thumbs: Renderer,
) : AutoCloseable {
    var uri by mutableStateOf(uri)
        internal set

    val thumbnails = Thumbnails(thumbs)

    val edits = Edits(document, thumbnails)

    override fun close() = document.close()

    companion object {
        suspend fun create(document: Document, uri: Uri, start: Position, stamp: Source.Stamp): Opened = coroutineScope {
            val pages = async { document.renderer("pages") }
            val thumbs = async { document.renderer("thumbs") }
            Opened(document, uri, start, stamp, pages.await(), thumbs.await())
        }
    }
}

sealed interface Viewing {
    data object Nothing : Viewing

    data object Opening : Viewing

    class Open(val opened: Opened) : Viewing

    class NeedsPassword(
        internal val uri: Uri,
        internal val copy: Document.Copy,
        internal val stamp: Source.Stamp,
        /** True when [copy] holds checkpointed unsaved edits. */
        internal val recovered: Boolean,
        val wrong: Boolean = false,
        val checking: Boolean = false,
    ) : Viewing {
        val name: String get() = copy.name
    }

    class Failed(@param:StringRes val message: Int, val detail: String? = null) : Viewing
}

sealed interface SaveProblem {
    /** The original can't be written, as a mail attachment: a copy can. */
    data object ReadOnly : SaveProblem

    /** The original changed since it was opened, elsewhere. */
    data object Changed : SaveProblem

    class Failed(val detail: String?) : SaveProblem
}

class ViewerModel(application: Application, private val saved: SavedStateHandle) : AndroidViewModel(application) {
    var viewing: Viewing by mutableStateOf(Viewing.Nothing)
        private set

    private val recents = Recents.get(application)
    private val settingsStore = SettingsStore.get(application)
    private val recoveryStore = RecoveryStore.get(application)

    val recentItems: Flow<List<Recent>> = recents.items

    private var job: Job? = null
    /** Checkpoints and clears of the recovery entry, in order; joined off the main thread */
    @Volatile
    private var recoveryJob: Job? = null
    private var settingsLoaded = false

    var settings by mutableStateOf(Settings())
        private set

    var saveProblem by mutableStateOf<SaveProblem?>(null)
        private set

    var leaving by mutableStateOf<(() -> Unit)?>(null)
        private set

    private var afterSave: (() -> Unit)? = null
    private var position = Position()

    init {
        viewModelScope.launch {
            settingsStore.data.collect {
                settings = it
                settingsLoaded = true
            }
        }
        background.launch {
            Document.sweepCopies(application, recoveryStore.get()?.path?.let(::File))
        }
        saved.get<Uri>(URI)?.let { open(it, quiet = true) }
    }

    fun updateSettings(transform: (Settings) -> Settings) {
        settings = transform(settings)
        background.launch { settingsStore.update(transform) }
    }

    fun changeSpreads(choice: Spreads) = updateSettings { it.copy(spreads = choice) }

    /**
     * [quiet] is for URIs not just chosen by the user (process restoration or a task's old intent):
     * a lost read grant silently returns to Nothing instead of showing an error.
     */
    fun open(uri: Uri, quiet: Boolean = false) {
        // Any previous document was already saved or discarded
        if (viewing is Viewing.Open) forgetRecovery()
        saved[URI] = uri
        start(Viewing.Opening) { load(uri, quiet) }
    }

    fun closeDocument() {
        forgetRecovery()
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

    fun moved(opened: Opened, position: Position) {
        this.position = position
        background.launch { recents.moved(opened.uri, position) }
    }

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
        forgetRecovery()
        then()
    }

    fun stay() {
        leaving = null
    }

    fun dismissSaveProblem() {
        saveProblem = null
        afterSave = null
    }

    /** Clears [saveProblem] while keeping [afterSave] pending for the Save As picker result. */
    fun beginCopy() {
        saveProblem = null
    }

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
                if (to == null) {
                    val problem = checkWritable(context, target, opened.stamp, overwrite)
                    if (problem != null) {
                        saveProblem = problem
                        afterSave = then
                        return@launch
                    }
                }
                // Once begun, finish so the copy and original never diverge
                val reload = withContext(NonCancellable) {
                    opened.document.saveToCopy().also { Source.write(context, target, opened.document.file) }
                }
                // Stop rendering before closing and reloading the document
                if (reload) viewing = Viewing.Opening
                val reloaded = if (reload) withContext(NonCancellable) { opened.document.reload(options()) } else null
                if (to != null) {
                    withContext(Dispatchers.IO) { recents.keepGrant(to) }
                    recents.moved(to, position)
                }
                val stamp = Source.stamp(context, target)
                if (reloaded != null) {
                    val again = Opened.create(reloaded, target, position, stamp)
                    viewing = Viewing.Open(again)
                    remember(again)
                } else {
                    opened.uri = target
                    opened.stamp = stamp
                    opened.edits.unsaved = false
                    if (to != null) remember(opened)
                }
                recoveryJob?.cancel()
                recoveryStore.clear()
                Toast.makeText(context, R.string.saved, Toast.LENGTH_SHORT).show()
                then?.invoke()
            } catch (e: Exception) {
                if (e !is IOException && e !is SecurityException) throw e
                // Saved, but failed to reopen
                if (viewing == Viewing.Opening) viewing = Viewing.Failed(R.string.cant_open, e.message) else saveProblem = SaveProblem.Failed(e.message)
            } finally {
                opened.edits.saving = false
            }
        }
    }

    private suspend fun checkWritable(context: Application, target: Uri, openedStamp: Source.Stamp, overwrite: Boolean): SaveProblem? = coroutineScope {
        val writable = async { Source.canWrite(context, target) }
        val currentStamp = if (!overwrite) async { Source.stamp(context, target) } else null
        if (!writable.await()) return@coroutineScope SaveProblem.ReadOnly
        if (currentStamp != null && currentStamp.await() != openedStamp) return@coroutineScope SaveProblem.Changed
        null
    }

    fun checkpoint() {
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.edits.unsaved || opened.edits.saving || !opened.document.isPdf) return
        val previous = recoveryJob
        recoveryJob = background.launch {
            previous?.join()
            try {
                // Skip if saved while checkpoint was running
                if (!opened.document.checkpoint() || !opened.edits.unsaved) return@launch
                recoveryStore.save(
                    Recovery(
                        uri = opened.uri.toString(),
                        path = opened.document.file.path,
                        name = opened.document.name,
                        size = opened.stamp.size,
                        modified = opened.stamp.modified,
                    ),
                )
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                // Closed meanwhile or write failed
            }
        }
    }

    private fun forgetRecovery() {
        recoveryJob?.cancel()
        recoveryJob = background.launch { recoveryStore.clear() }
    }

    private suspend fun recovered(uri: Uri): Pair<Document.Copy, Source.Stamp>? = withContext(Dispatchers.IO) {
        recoveryJob?.join()
        val entry = recoveryStore.get() ?: return@withContext null
        if (entry.uri != uri.toString()) return@withContext null
        val copy = Document.copyOf(getApplication(), File(entry.path), entry.name) ?: return@withContext null
        copy to Source.Stamp(entry.size, entry.modified)
    }

    fun changeTextSize(size: Float, at: Position) {
        if (size == settings.textSize) return
        updateSettings { it.copy(textSize = size) }
        val opened = (viewing as? Viewing.Open)?.opened ?: return
        if (!opened.document.isReflowable) return
        viewing = Viewing.Opening
        start(null) {
            try {
                val again = opened.document.reopen(options(), at)
                recents.moved(opened.uri, again.start)
                Viewing.Open(Opened.create(again.document, opened.uri, again.start, opened.stamp))
            } catch (e: IOException) {
                Viewing.Failed(R.string.cant_open, e.message)
            }
        }
    }

    fun submitPassword(password: String) {
        val pending = viewing as? Viewing.NeedsPassword ?: return
        if (pending.checking) return
        viewing = Viewing.NeedsPassword(pending.uri, pending.copy, pending.stamp, pending.recovered, checking = true)
        start(null) { attempt(pending.uri, pending.copy, password, pending.stamp, pending.recovered) }
    }

    fun cancelPassword() {
        if (viewing is Viewing.NeedsPassword) closeDocument()
    }

    private fun start(meanwhile: Viewing?, load: suspend () -> Viewing) {
        job?.cancel()
        if (meanwhile != null) {
            close()
            viewing = meanwhile
        }
        job = viewModelScope.launch {
            // NonCancellable ensures opened documents and copies are always returned for cleanup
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
        val kept = withContext(Dispatchers.IO) {
            recents.keepGrant(uri)
            recovered(uri)
        }
        if (kept != null) {
            attempt(uri, kept.first, null, kept.second, recovered = true)
        } else {
            var copied: Document.Copy? = null
            val (stamp, copy) = try {
                coroutineScope {
                    val stampDeferred = async { Source.stamp(getApplication(), uri) }
                    val copyDeferred = async { Document.copy(getApplication(), uri).also { copied = it } }
                    stampDeferred.await() to copyDeferred.await()
                }
            } catch (e: Exception) {
                copied?.close()
                throw e
            }
            attempt(uri, copy, null, stamp, recovered = false)
        }
    } catch (e: IOException) {
        Viewing.Failed(R.string.cant_open, e.message)
    } catch (_: SecurityException) {
        if (quiet) {
            // Old intent's grant expired with its process; keep its recent entry in case a fresh intent follows
            saved.remove<Uri>(URI)
            Viewing.Nothing
        } else {
            // Persisted grant was revoked; drop from recents
            recents.remove(uri)
            Viewing.Failed(R.string.no_access)
        }
    }

    private suspend fun attempt(uri: Uri, copy: Document.Copy, password: String?, stamp: Source.Stamp, recovered: Boolean): Viewing = try {
        val (start, document) = coroutineScope {
            val recentDeferred = async { recents.find(uri)?.position ?: Position() }
            val docDeferred = async { Document.open(copy, password, options()) }
            recentDeferred.await() to docDeferred.await()
        }
        position = start
        val opened = Opened.create(document, uri, start, stamp)
        if (recovered) opened.edits.unsaved = true
        Viewing.Open(opened)
    } catch (_: PasswordException) {
        Viewing.NeedsPassword(uri, copy, stamp, recovered, wrong = password != null)
    } catch (e: IOException) {
        copy.close()
        Viewing.Failed(R.string.cant_open, e.message)
    }

    private suspend fun remember(opened: Opened) {
        val document = opened.document
        recents.opened(opened.uri, document.name, document.pageCount)
        val hasCover = withContext(Dispatchers.IO) { recents.cover(opened.uri.toString()).exists() }
        if (hasCover || document.pageCount == 0) return
        try {
            val cover = opened.thumbs.thumbnail(0, CoverWidth, CoverHeight)
            try {
                withContext(Dispatchers.IO) {
                    recents.saveCover(opened.uri) { cover.compress(Bitmap.CompressFormat.WEBP_LOSSY, 85, it) }
                }
            } finally {
                cover.recycle()
            }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            // Closed meanwhile or render failed
        }
    }

    /** Sizes MuPDF's store to half the app's heap class, clamped to 32..256 MB. */
    private suspend fun options(): Document.Options {
        if (!settingsLoaded) {
            settings = settingsStore.data.first()
            settingsLoaded = true
        }
        val activities = getApplication<Application>().getSystemService(ActivityManager::class.java)
        val megabytes = (activities.memoryClass / 2).coerceIn(32, 256)
        return Document.Options(em = settings.textSize, maxStore = megabytes * 1024L * 1024L)
    }

    private fun close() {
        val was = viewing
        viewing = Viewing.Nothing
        discard(was)
    }

    private fun discard(viewing: Viewing) {
        when (viewing) {
            // Off the main thread: closing waits for renders in progress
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
        const val CoverWidth = 360
        const val CoverHeight = 480

        /** Outlives the ViewModel, which is cleared before its document finishes closing. */
        val background = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    }
}
