package io.arrufat.trapezist

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.core.os.BundleCompat

class MainActivity : ComponentActivity() {
    private val model: ViewerModel by viewModels()

    /** The documents intents brought, opened already */
    private var handled = ArrayList<Uri>()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        savedInstanceState?.let { BundleCompat.getParcelableArrayList(it, HANDLED, Uri::class.java) }?.let { handled = it }
        // Restored, the activity may come back with a new intent, which a dead process never
        // saw, or with the one that started its task, long handled: only the first is opened
        val data = intent?.data
        // Without saved state, it may be the task's old intent, its read grant gone with the last process
        if (data != null && data !in handled) model.open(data, quiet = savedInstanceState == null)
        data?.let(::handle)
        setContent {
            TrapezistTheme {
                Viewer(model)
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        intent.data?.let { uri ->
            handle(uri)
            model.leave { model.open(uri) }
        }
    }

    override fun onStop() {
        super.onStop()
        if (!isChangingConfigurations) model.checkpoint()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putParcelableArrayList(HANDLED, handled)
    }

    private fun handle(uri: Uri) {
        if (handled.firstOrNull() == uri) return
        handled.remove(uri)
        handled += uri
        // A handful is plenty: only the task's first intent, kept first, and the last come back
        while (handled.size > 8) handled.removeAt(1)
    }

    private companion object {
        /** The data of the intents handled, oldest first */
        const val HANDLED = "handled"
    }
}
