package io.arrufat.trapezist.desktop

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Window
import androidx.compose.ui.window.WindowPlacement
import androidx.compose.ui.window.application
import androidx.lifecycle.SavedStateHandle
import io.arrufat.trapezist.DesktopDirs
import io.arrufat.trapezist.DesktopPlatform
import io.arrufat.trapezist.LocalToggleFullscreen
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.TrapezistTheme
import io.arrufat.trapezist.Viewer
import io.arrufat.trapezist.ViewerModel
import io.arrufat.trapezist.Viewing
import java.io.File
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch

fun main(args: Array<String>) {
    // Packaged app finds libtrapezist.so in its resources dir; Gradle dev runs pass -Dtpz.jni
    System.getProperty("compose.application.resources.dir")?.let { dir ->
        val lib = File(dir, System.mapLibraryName("trapezist"))
        if (lib.isFile) System.setProperty("tpz.jni", lib.absolutePath)
    }

    val notices = Channel<String>(Channel.BUFFERED)
    val platform = DesktopPlatform(onNotify = { message -> notices.trySend(message) })
    val model = ViewerModel(platform, SavedStateHandle())

    args.firstOrNull()?.let { arg ->
        val file = File(arg).absoluteFile
        if (file.isFile) model.open(Place(file.path))
    }

    val place = WindowPlace(File(DesktopDirs.config, "window.properties"))
    application {
        val window = remember { place.restore() }
        var previousPlacement by remember { mutableStateOf(WindowPlacement.Floating) }
        val toggleFullscreen = remember(window) {
            {
                if (window.placement == WindowPlacement.Fullscreen) {
                    window.placement = previousPlacement
                } else {
                    previousPlacement = if (window.placement == WindowPlacement.Maximized) {
                        WindowPlacement.Maximized
                    } else {
                        WindowPlacement.Floating
                    }
                    window.placement = WindowPlacement.Fullscreen
                }
            }
        }
        val title = when (val viewing = model.viewing) {
            is Viewing.Open -> "${viewing.opened.document.name} — Trapezist"
            else -> "Trapezist"
        }
        Window(
            onCloseRequest = {
                model.leave {
                    place.save(window)
                    exitApplication()
                }
            },
            state = window,
            title = title,
            onPreviewKeyEvent = { event ->
                if (event.type == KeyEventType.KeyDown && event.key == Key.F11) {
                    toggleFullscreen()
                    true
                } else {
                    false
                }
            },
        ) {
            val snackbarHostState = remember { SnackbarHostState() }
            LaunchedEffect(snackbarHostState) {
                var current: Job? = null
                for (message in notices) {
                    current?.cancel()
                    snackbarHostState.currentSnackbarData?.dismiss()
                    current = launch {
                        snackbarHostState.showSnackbar(message, duration = SnackbarDuration.Short)
                    }
                }
            }
            TrapezistTheme {
                CompositionLocalProvider(LocalToggleFullscreen provides toggleFullscreen) {
                    Box(
                        Modifier.fillMaxSize().dropFiles { files ->
                            val file = files.firstOrNull() ?: return@dropFiles
                            model.leave { model.open(Place(file.absolutePath)) }
                        },
                    ) {
                        Viewer(model)
                        SnackbarHost(
                            hostState = snackbarHostState,
                            modifier = Modifier.align(Alignment.BottomCenter).padding(16.dp),
                        )
                    }
                }
            }
        }
    }
}
