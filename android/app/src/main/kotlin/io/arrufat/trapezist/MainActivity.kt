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

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        // Restored, the activity may come back with a new intent, which a dead process never
        // saw: one but the last handled is opened
        val handled = savedInstanceState?.let { BundleCompat.getParcelable(it, HANDLED, Uri::class.java) }
        val data = intent?.data
        // Without saved state, it may be the task's old intent, its read grant gone with the last process
        if (data != null && (savedInstanceState == null || data != handled)) model.open(data, quiet = savedInstanceState == null)
        setContent {
            TrapezistTheme {
                Viewer(model)
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        intent.data?.let { uri -> model.leave { model.open(uri) } }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        intent?.data?.let { outState.putParcelable(HANDLED, it) }
    }

    private companion object {
        /** The data of the last intent handled */
        const val HANDLED = "handled"
    }
}
