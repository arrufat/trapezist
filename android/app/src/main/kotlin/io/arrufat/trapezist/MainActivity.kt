package io.arrufat.trapezist

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.core.os.BundleCompat
import androidx.lifecycle.createSavedStateHandle
import androidx.lifecycle.viewmodel.initializer
import androidx.lifecycle.viewmodel.viewModelFactory

class MainActivity : ComponentActivity() {
    private val model: ViewerModel by viewModels {
        viewModelFactory {
            initializer { ViewerModel(AndroidPlatform.get(application), createSavedStateHandle()) }
        }
    }

    private var handled = ArrayList<Uri>()

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        savedInstanceState?.let { BundleCompat.getParcelableArrayList(it, HANDLED, Uri::class.java) }?.let { handled = it }
        val data = intent?.data
        // Without saved state this may be a stale task intent whose URI grant expired after process death.
        if (data != null && data !in handled) model.open(Place(data.toString()), quiet = savedInstanceState == null)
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
            model.leave { model.open(Place(uri.toString())) }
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
        // Preserve index 0 (task root intent) so it is never re-opened on recreation.
        while (handled.size > MAX_HANDLED_INTENTS) handled.removeAt(1)
    }

    private companion object {
        const val HANDLED = "handled"
        const val MAX_HANDLED_INTENTS = 8
    }
}
