package io.arrufat.trapezist

import android.app.ActivityManager
import android.app.Application
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.viewModelScope
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.PasswordException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.IOException

/** An open document and the renderer for its pages; closing the document closes it too */
class Opened(val document: Document) : AutoCloseable {
    val renderer = document.renderer("pages")

    override fun close() = document.close()
}

sealed interface Viewing {
    data object Nothing : Viewing

    data object Opening : Viewing

    class Open(val opened: Opened) : Viewing

    /**
     * The copy waits for a password: [wrong] after a failed attempt, [checking] while one is
     * tried
     */
    class NeedsPassword(internal val copy: Document.Copy, val wrong: Boolean = false, val checking: Boolean = false) : Viewing {
        val name: String get() = copy.name
    }

    /** A string resource saying why */
    class Failed(val message: Int, val detail: String? = null) : Viewing
}

/**
 * The document on screen, kept open across configuration changes. Its URI is saved, so a new
 * process opens it again, if its read grant survived.
 */
class ViewerModel(application: Application, private val saved: SavedStateHandle) : AndroidViewModel(application) {
    var viewing: Viewing by mutableStateOf(Viewing.Nothing)
        private set

    private var job: Job? = null

    init {
        closing.launch { Document.sweepCopies(application) }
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

    /** Tries [password] on the document waiting for one; never kept */
    fun submitPassword(password: String) {
        val pending = viewing as? Viewing.NeedsPassword ?: return
        if (pending.checking) return
        job?.cancel()
        viewing = Viewing.NeedsPassword(pending.copy, checking = true)
        start(null) { attempt(pending.copy, password) }
    }

    /** Gives up on the document waiting for a password */
    fun cancelPassword() {
        if (viewing !is Viewing.NeedsPassword) return
        job?.cancel()
        close()
        saved.remove<Uri>(URI)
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
            if (isActive) viewing = result else discard(result)
        }
    }

    private suspend fun load(uri: Uri, quiet: Boolean): Viewing = try {
        attempt(Document.copy(getApplication(), uri), null)
    } catch (e: IOException) {
        Viewing.Failed(R.string.cant_open, e.message)
    } catch (_: SecurityException) {
        if (quiet) {
            saved.remove<Uri>(URI)
            Viewing.Nothing
        } else {
            Viewing.Failed(R.string.no_access)
        }
    }

    /** Opens [copy], which is closed unless it opens or waits for a password */
    private suspend fun attempt(copy: Document.Copy, password: String?): Viewing = try {
        Viewing.Open(Opened(Document.open(copy, password, options())))
    } catch (_: PasswordException) {
        Viewing.NeedsPassword(copy, wrong = password != null)
    } catch (e: IOException) {
        copy.close()
        Viewing.Failed(R.string.cant_open, e.message)
    }

    /**
     * MuPDF's cache sized to the device: half the heap Android gives apps like this one, a
     * fair measure of its memory, between 32 and 256 MB
     */
    private fun options(): Document.Options {
        val activities = getApplication<Application>().getSystemService(ActivityManager::class.java)
        val megabytes = (activities.memoryClass / 2).coerceIn(32, 256)
        return Document.Options(maxStore = megabytes * 1024L * 1024L)
    }

    private fun close() {
        val was = viewing
        viewing = Viewing.Nothing
        discard(was)
    }

    private fun discard(viewing: Viewing) {
        when (viewing) {
            is Viewing.Open -> closeLater(viewing.opened)
            is Viewing.NeedsPassword -> closing.launch { viewing.copy.close() }
            else -> {}
        }
    }

    /** Off the main thread: closing waits for the renders in progress */
    private fun closeLater(opened: Opened) {
        closing.launch { opened.close() }
    }

    override fun onCleared() {
        job?.cancel()
        close()
    }

    private companion object {
        const val URI = "uri"

        /** Outlives the model, which is cleared before its document is closed */
        val closing = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    }
}
