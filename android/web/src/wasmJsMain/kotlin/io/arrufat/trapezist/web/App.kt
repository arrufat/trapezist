package io.arrufat.trapezist.web

import androidx.compose.foundation.Image
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialExpressiveTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MotionScheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch

/** Pages wider than this on a wide window look stretched */
private val MaxPageWidth = 900.dp

/** Rendered pages kept for scrolling back */
private const val KEPT_PAGES = 16

/** How long a page took, by step: the worker's render and its trip back, the copy into Kotlin, the Skia image */
class PageTiming(val page: Int, val width: Int, val height: Int, val renderMs: Double, val copyMs: Double, val imageMs: Double)

private class Opened(val name: String, val document: Document, val openMs: Double)

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun App() {
    TrapezistTheme {
        val scope = rememberCoroutineScope()
        var bridge by remember { mutableStateOf<Trapezist?>(null) }
        var startMs by remember { mutableStateOf(0.0) }
        var opened by remember { mutableStateOf<Opened?>(null) }
        var status by remember { mutableStateOf("Starting the document core…") }
        val timings = remember { mutableStateListOf<PageTiming>() }

        suspend fun open(name: String, bytes: JsAny) {
            val tpz = bridge ?: return
            status = "Opening $name…"
            try {
                val t = now()
                val document = tpz.open(bytes, name)
                opened?.document?.close()
                timings.clear()
                opened = Opened(name, document, now() - t)
                status = "${document.pageCount} pages"
            } catch (e: TrapezistException) {
                status = if (e.status == "needs_password") "$name needs a password" else "Couldn't open $name: ${e.message}"
            }
        }

        LaunchedEffect(Unit) {
            val t = now()
            bridge = try {
                loadSkiko()
                Trapezist.start()
            } catch (e: TrapezistException) {
                status = "The document core didn't start: ${e.message}"
                return@LaunchedEffect
            }
            startMs = now() - t
            status = "Open a PDF, EPUB or comic book"
            urlParameter("file")?.let { url -> open(url.substringAfterLast('/'), fetchFile(url)) }
        }

        // For tests: the timings, once the first pages are drawn
        val report = urlParameter("report")
        val doc = opened
        LaunchedEffect(doc, timings.size) {
            if (report == null || doc == null) return@LaunchedEffect
            if (timings.size < minOf(3, doc.document.pageCount)) return@LaunchedEffect
            postReport(report, reportJson(bridge?.version, startMs, doc, timings))
        }

        Scaffold(
            topBar = {
                TopAppBar(
                    title = { Text(opened?.name ?: "Trapezist") },
                    actions = {
                        Button(
                            onClick = { scope.launch { pickFile()?.let { open(it.name, it.bytes) } } },
                            enabled = bridge != null,
                            modifier = Modifier.padding(end = 8.dp),
                        ) { Text("Open") }
                    },
                )
            },
            bottomBar = {
                val last = timings.lastOrNull()
                val detail = if (last == null) "" else {
                    " · page ${last.page + 1} ${last.width}×${last.height}: render ${last.renderMs.ms()}, copy ${last.copyMs.ms()}, image ${last.imageMs.ms()}"
                }
                Text(
                    status + (opened?.let { " · opened in ${it.openMs.ms()}" } ?: "") + detail,
                    style = MaterialTheme.typography.bodySmall,
                    modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
                )
            },
        ) { padding ->
            Box(Modifier.padding(padding).fillMaxSize(), contentAlignment = Alignment.Center) {
                val current = opened
                when {
                    current != null -> Pages(current.document, onRendered = { timings.add(it) })
                    bridge == null -> LoadingIndicator()
                    else -> Text("Open a PDF, EPUB or comic book", style = MaterialTheme.typography.titleMedium)
                }
            }
        }
    }
}

/** Every page down a column, each drawn when it comes into view at the column's width in pixels */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Pages(document: Document, onRendered: (PageTiming) -> Unit) {
    val kept = remember(document) { LinkedHashMap<Pair<Int, Int>, ImageBitmap>() }
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val width = if (maxWidth < MaxPageWidth) maxWidth else MaxPageWidth
        val widthPx = with(LocalDensity.current) { width.roundToPx() }
        LazyColumn(
            Modifier.fillMaxSize(),
            contentPadding = PaddingValues(vertical = 16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            items(document.pageCount) { page ->
                val (w, h) = document.pageSizes[page]
                val key = page to widthPx
                var image by remember(key) { mutableStateOf(kept[key]) }
                LaunchedEffect(key) {
                    if (image != null) return@LaunchedEffect
                    val t = now()
                    val rendered = document.renderPage(page, widthPx / w)
                    val rendering = now() - t
                    val (made, imageMs) = timed { rendered.toImageBitmap() }
                    val (bitmap, copyMs) = made
                    kept[key] = bitmap
                    while (kept.size > KEPT_PAGES) kept.remove(kept.keys.first())
                    image = bitmap
                    onRendered(PageTiming(page, rendered.width, rendered.height, rendering, copyMs, imageMs - copyMs))
                }
                Surface(
                    Modifier.width(width).aspectRatio(w / h),
                    color = Color.White,
                    shadowElevation = 2.dp,
                ) {
                    val bitmap = image
                    if (bitmap == null) {
                        Box(contentAlignment = Alignment.Center) { LoadingIndicator() }
                    } else {
                        Image(bitmap, "Page ${page + 1}", Modifier.fillMaxSize(), contentScale = ContentScale.FillBounds)
                    }
                }
            }
        }
    }
}

private inline fun <T> timed(block: () -> T): Pair<T, Double> {
    val t = now()
    val result = block()
    return result to now() - t
}

private fun Double.ms(): String = "${(this * 10).toInt() / 10.0} ms"

private fun reportJson(version: String?, startMs: Double, opened: Opened, timings: List<PageTiming>): String {
    val pages = timings.joinToString(",") {
        """{"page":${it.page},"width":${it.width},"height":${it.height},"renderMs":${it.renderMs},"copyMs":${it.copyMs},"imageMs":${it.imageMs}}"""
    }
    return """{"version":"$version","startMs":$startMs,"openMs":${opened.openMs},"pageCount":${opened.document.pageCount},"pages":[$pages]}"""
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun TrapezistTheme(content: @Composable () -> Unit) {
    // No wallpaper colors to take on the web: Material's own
    MaterialExpressiveTheme(
        colorScheme = if (isSystemInDarkTheme()) darkColorScheme() else lightColorScheme(),
        motionScheme = MotionScheme.expressive(),
        content = content,
    )
}
