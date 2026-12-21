package io.arrufat.trapezist.desktop

import androidx.compose.foundation.draganddrop.dragAndDropTarget
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.draganddrop.DragAndDropEvent
import androidx.compose.ui.draganddrop.DragAndDropTarget
import androidx.compose.ui.draganddrop.DragData
import androidx.compose.ui.draganddrop.dragData
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.WindowPlacement
import androidx.compose.ui.window.WindowPosition
import androidx.compose.ui.window.WindowState
import io.arrufat.trapezist.data.StoreJson
import java.awt.GraphicsEnvironment
import java.io.File
import java.net.URI
import kotlinx.serialization.Serializable

private fun firstSize(): DpSize {
    val screen = runCatching { GraphicsEnvironment.getLocalGraphicsEnvironment().maximumWindowBounds }.getOrNull()
    return DpSize(minOf(1280, screen?.width ?: 1280).dp, minOf(860, screen?.height ?: 860).dp)
}

@Serializable
private data class WindowPrefs(
    val maximized: Boolean = false,
    val width: Float? = null,
    val height: Float? = null,
    val x: Float? = null,
    val y: Float? = null,
)

/** Persists desktop window bounds and placement as JSON in [file]. */
internal class WindowPlace(private val file: File) {
    private fun load(): WindowPrefs = runCatching {
        if (file.isFile) StoreJson.decodeFromString(WindowPrefs.serializer(), file.readText()) else WindowPrefs()
    }.getOrDefault(WindowPrefs())

    fun restore(): WindowState {
        val prefs = load()
        return WindowState(
            placement = if (prefs.maximized) WindowPlacement.Maximized else WindowPlacement.Floating,
            position = if (prefs.x != null && prefs.y != null) WindowPosition(prefs.x.dp, prefs.y.dp) else WindowPosition.PlatformDefault,
            size = if (prefs.width != null && prefs.height != null) DpSize(prefs.width.dp, prefs.height.dp) else firstSize(),
        )
    }

    fun save(state: WindowState) = runCatching {
        val maximized = state.placement == WindowPlacement.Maximized
        val prefs = if (state.placement == WindowPlacement.Floating) {
            WindowPrefs(
                maximized = false,
                width = state.size.width.value,
                height = state.size.height.value,
                x = if (state.position.isSpecified) state.position.x.value else null,
                y = if (state.position.isSpecified) state.position.y.value else null,
            )
        } else {
            load().copy(maximized = maximized)
        }
        file.parentFile?.mkdirs()
        file.writeText(StoreJson.encodeToString(WindowPrefs.serializer(), prefs))
    }
}

/** Accepts local files dropped onto the desktop window. */
@OptIn(ExperimentalComposeUiApi::class)
internal fun Modifier.dropFiles(onDrop: (List<File>) -> Unit): Modifier = dragAndDropTarget(
    shouldStartDragAndDrop = { it.dragData() is DragData.FilesList },
    target = object : DragAndDropTarget {
        override fun onDrop(event: DragAndDropEvent): Boolean {
            val files = (event.dragData() as? DragData.FilesList)?.readFiles().orEmpty()
                .mapNotNull { runCatching { File(URI(it)) }.getOrNull() }
                .filter(File::isFile)
            if (files.isEmpty()) return false
            onDrop(files)
            return true
        }
    },
)
