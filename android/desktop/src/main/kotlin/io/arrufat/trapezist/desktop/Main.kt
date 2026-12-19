package io.arrufat.trapezist.desktop

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Window
import androidx.compose.ui.window.application
import androidx.lifecycle.SavedStateHandle
import io.arrufat.trapezist.DesktopDirs
import io.arrufat.trapezist.DesktopPlatform
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.TrapezistTheme
import io.arrufat.trapezist.Viewer
import io.arrufat.trapezist.ViewerModel
import io.arrufat.trapezist.Viewing
import java.io.File
import kotlinx.coroutines.delay

fun main(args: Array<String>) {
    // Packaged app finds libtrapezist.so in its resources dir; Gradle dev runs pass -Dtpz.jni
    System.getProperty("compose.application.resources.dir")?.let { dir ->
        val lib = File(dir, System.mapLibraryName("trapezist"))
        if (lib.isFile) System.setProperty("tpz.jni", lib.absolutePath)
    }

    var notice by mutableStateOf<Pair<Long, String>?>(null)
    val platform = DesktopPlatform(onNotify = { message -> notice = System.nanoTime() to message })
    val model = ViewerModel(platform, SavedStateHandle())

    args.firstOrNull()?.let { arg ->
        val file = File(arg).absoluteFile
        if (file.isFile) model.open(Place(file.path))
    }

    val place = WindowPlace(File(DesktopDirs.config, "window.properties"))
    application {
        val window = remember { place.restore() }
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
        ) {
            TrapezistTheme {
                Box(
                    Modifier.fillMaxSize().dropFiles { files ->
                        val file = files.firstOrNull() ?: return@dropFiles
                        model.leave { model.open(Place(file.absolutePath)) }
                    },
                ) {
                    Viewer(model)
                    val shown = notice
                    LaunchedEffect(shown?.first) {
                        if (shown != null) {
                            delay(2500)
                            if (notice?.first == shown.first) notice = null
                        }
                    }
                    AnimatedVisibility(
                        visible = shown != null,
                        enter = fadeIn(),
                        exit = fadeOut(),
                        modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = 32.dp),
                    ) {
                        if (shown != null) {
                            Surface(
                                shape = RoundedCornerShape(24.dp),
                                color = MaterialTheme.colorScheme.inverseSurface,
                                contentColor = MaterialTheme.colorScheme.inverseOnSurface,
                                shadowElevation = 6.dp,
                            ) {
                                Text(
                                    shown.second,
                                    style = MaterialTheme.typography.bodyMedium,
                                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 12.dp),
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}
