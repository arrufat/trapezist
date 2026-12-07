@file:OptIn(ExperimentalWasmJsInterop::class)

package io.arrufat.trapezist.web

import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.window.ComposeViewport
import androidx.lifecycle.SavedStateHandle
import io.arrufat.trapezist.TrapezistTheme
import io.arrufat.trapezist.Viewer
import io.arrufat.trapezist.ViewerModel

@OptIn(ExperimentalComposeUiApi::class)
fun main() {
    val model = ViewerModel(WebPlatform, SavedStateHandle())
    // ?file= opens a document by its address, as for tests
    urlParameter("file")?.let { model.open(urlPlace(it)) }
    ComposeViewport {
        TrapezistTheme {
            Viewer(model)
        }
    }
}

/** The page address's ?name= parameter */
private fun urlParameter(name: String): String? = js("new URLSearchParams(location.search).get(name)")
