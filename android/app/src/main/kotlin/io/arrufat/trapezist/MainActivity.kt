package io.arrufat.trapezist

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.IOException

/** What the file picker offers: the formats MuPDF opens */
private val documentTypes = arrayOf(
    "application/pdf",
    "application/epub+zip",
    "application/oxps",
    "application/vnd.ms-xpsdocument",
    "application/vnd.comicbook+zip",
    "application/x-cbz",
)

class MainActivity : ComponentActivity() {
    /** A document another app asked to show, at launch or later */
    private var viewed by mutableStateOf<Uri?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        viewed = intent?.data
        setContent {
            MaterialTheme(colorScheme = if (isSystemInDarkTheme()) darkColorScheme() else lightColorScheme()) {
                Viewer(viewed)
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // So a recreated activity shows it too
        setIntent(intent)
        intent.data?.let { viewed = it }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Viewer(viewed: Uri?) {
    // Kept when the activity is recreated, as on rotation; a new process may have lost
    // the read grant, which DocumentView reports
    var uri by rememberSaveable(viewed) { mutableStateOf(viewed) }
    val picker = rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { picked ->
        if (picked != null) uri = picked
    }
    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Trapezist") },
                actions = { TextButton(onClick = { picker.launch(documentTypes) }) { Text("Open") } },
            )
        },
    ) { padding ->
        val current = uri
        if (current == null) {
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.Center) {
                Button(onClick = { picker.launch(documentTypes) }) { Text("Open a document") }
            }
        } else {
            DocumentView(current, padding)
        }
    }
}

/** An open document and its renderer, closed together */
private class Opened(val document: Document) : AutoCloseable {
    val renderer = document.Renderer()

    override fun close() {
        renderer.close()
        document.close()
    }
}

private sealed interface Loading {
    data object Busy : Loading

    class Done(val opened: Opened) : Loading

    class Failed(val message: String) : Loading
}

@Composable
private fun DocumentView(uri: Uri, padding: PaddingValues) {
    val context = LocalContext.current
    val loading by produceState<Loading>(Loading.Busy, uri) {
        value = withContext(Dispatchers.IO) {
            try {
                Loading.Done(Opened(Document.open(context, uri)))
            } catch (e: IOException) {
                Loading.Failed(e.message ?: "Can't open this document")
            } catch (_: SecurityException) {
                Loading.Failed("Trapezist may no longer read this document. Open it again.")
            }
        }
        awaitDispose { (value as? Loading.Done)?.opened?.close() }
    }
    Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.Center) {
        when (val state = loading) {
            Loading.Busy -> CircularProgressIndicator()
            is Loading.Failed -> Text(state.message, Modifier.padding(24.dp))
            is Loading.Done -> Pages(state.opened)
        }
    }
}

@Composable
private fun Pages(opened: Opened) {
    val dark = isSystemInDarkTheme()
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val margin = 8.dp
        val widthPx = constraints.maxWidth - 2 * with(LocalDensity.current) { margin.roundToPx() }
        LazyColumn(
            contentPadding = PaddingValues(margin),
            verticalArrangement = Arrangement.spacedBy(margin),
        ) {
            items(opened.document.pageCount) { page ->
                Page(opened, page, widthPx, dark)
            }
        }
    }
}

/** One page at the column's width; a blank sheet until it's drawn */
@Composable
private fun Page(opened: Opened, page: Int, widthPx: Int, dark: Boolean) {
    val size = opened.document.pageSize(page)
    val bitmap by produceState<ImageBitmap?>(null, page, widthPx, dark) {
        value = try {
            opened.renderer.render(page, widthPx / size.width, dark).asImageBitmap()
        } catch (_: IOException) {
            null
        }
    }
    Box(
        Modifier
            .fillMaxWidth()
            .aspectRatio(size.width / size.height)
            .background(if (dark) Color(0xFF2A2A2A) else Color.White),
    ) {
        bitmap?.let { Image(it, contentDescription = "Page ${page + 1}", Modifier.fillMaxSize()) }
    }
}
