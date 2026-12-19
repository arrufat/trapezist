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
import java.io.File
import java.net.URI
import java.util.Properties

private fun firstSize(): DpSize {
    val screen = runCatching { java.awt.GraphicsEnvironment.getLocalGraphicsEnvironment().maximumWindowBounds }.getOrNull()
    return DpSize(minOf(1280, screen?.width ?: 1280).dp, minOf(860, screen?.height ?: 860).dp)
}

/** Where the window was and how big, kept in [file] across launches */
internal class WindowPlace(private val file: File) {
    fun restore(): WindowState {
        val saved = Properties().apply { val _ = runCatching { file.reader().use(::load) } }
        fun dp(key: String) = saved.getProperty(key)?.toFloatOrNull()?.dp
        val width = dp("width")
        val height = dp("height")
        val x = dp("x")
        val y = dp("y")
        return WindowState(
            placement = if (saved.getProperty("maximized") == "true") WindowPlacement.Maximized else WindowPlacement.Floating,
            position = if (x != null && y != null) WindowPosition(x, y) else WindowPosition.PlatformDefault,
            size = if (width != null && height != null) DpSize(width, height) else firstSize(),
        )
    }

    fun save(state: WindowState) = runCatching {
        val props = Properties()
        props["maximized"] = (state.placement == WindowPlacement.Maximized).toString()
        if (state.placement == WindowPlacement.Floating) {
            props["width"] = state.size.width.value.toString()
            props["height"] = state.size.height.value.toString()
            if (state.position.isSpecified) {
                props["x"] = state.position.x.value.toString()
                props["y"] = state.position.y.value.toString()
            }
        } else {
            Properties().apply { val _ = runCatching { file.reader().use(::load) } }
                .forEach { (k, v) -> if (k != "maximized") props[k] = v }
        }
        file.parentFile?.mkdirs()
        file.writer().use { props.store(it, null) }
    }
}

/** Local files dropped on the window */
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
