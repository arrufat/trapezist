package io.arrufat.trapezist

import android.app.Application
import android.net.Uri
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.SavedStateHandle
import androidx.lifecycle.viewModelScope
import io.arrufat.trapezist.core.Document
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
        saved.get<Uri>(URI)?.let { open(it, quiet = true) }
    }

    /**
     * [quiet] for a URI the user didn't just choose, as one restored after the process died,
     * or a task's old intent that Android delivers again: a lost read grant then shows
     * nothing rather than an error.
     */
    fun open(uri: Uri, quiet: Boolean = false) {
        job?.cancel()
        close()
        saved[URI] = uri
        viewing = Viewing.Opening
        job = viewModelScope.launch {
            // Not cancellable midway, so an Opened is never dropped unclosed
            val result = withContext(NonCancellable) { load(uri, quiet) }
            if (isActive) {
                viewing = result
            } else {
                (result as? Viewing.Open)?.opened?.let(::closeLater)
            }
        }
    }

    private suspend fun load(uri: Uri, quiet: Boolean): Viewing = try {
        Viewing.Open(Opened(Document.open(getApplication(), uri)))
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

    private fun close() {
        val open = viewing as? Viewing.Open
        viewing = Viewing.Nothing
        open?.opened?.let(::closeLater)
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
