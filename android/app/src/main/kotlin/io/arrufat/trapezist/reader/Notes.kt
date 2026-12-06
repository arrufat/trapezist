package io.arrufat.trapezist.reader

import android.text.format.DateUtils
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.Annot
import kotlinx.coroutines.launch
import kotlinx.coroutines.yield

/** Yellow, as the desktop app's notes */
internal val NoteColor = MarkupColors[0]

/**
 * A note opened to read or write, or another annotation's comment: [id] 0 for a note not
 * yet added, its icon's corner at ([x], [y]) on [page]
 */
internal class Noting(
    val page: Int,
    val id: Int,
    val text: String,
    val x: Float = 0f,
    val y: Float = 0f,
    val author: String? = null,
    /** Unix seconds; 0 if unknown */
    val modified: Long = 0,
    val editable: Boolean = true,
    /** A note's own text, else a comment on markup or a drawing */
    val isNote: Boolean = true,
)

internal fun Annot.noting(page: Int, editable: Boolean) =
    Noting(page, id, contents.orEmpty(), x0, y0, author, modified, editable && !readonly, isNote = type == Annot.NOTE)

/** Who wrote a note and when, as far as it says */
@Composable
private fun byline(author: String?, modified: Long): String? {
    val context = LocalContext.current
    val date = modified.takeIf { it > 0 }?.let {
        DateUtils.formatDateTime(context, it * 1000, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_SHOW_TIME or DateUtils.FORMAT_ABBREV_MONTH)
    }
    return listOfNotNull(author?.takeIf { it.isNotBlank() }, date).joinToString(" · ").ifEmpty { null }
}

/**
 * [noting]'s text, to read and change if it's [Noting.editable]: [onSave] with the text when
 * it's done, [onDelete] to delete it
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun NoteSheet(noting: Noting, onSave: (String) -> Unit, onDelete: () -> Unit, onDismiss: () -> Unit) {
    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val scope = rememberCoroutineScope()
    var text by rememberSaveable(noting.page, noting.id) { mutableStateOf(noting.text) }
    val close: (() -> Unit) -> Unit = { then -> scope.launch { sheet.hide() }.invokeOnCompletion { then() } }
    val focus = remember { FocusRequester() }
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = sheet) {
        Column(
            Modifier
                .fillMaxWidth()
                .imePadding()
                .padding(horizontal = 24.dp)
                .padding(bottom = 16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(
                stringResource(
                    when {
                        noting.id == 0 -> R.string.new_note
                        noting.isNote -> R.string.note
                        else -> R.string.comment
                    },
                ),
                style = MaterialTheme.typography.titleLarge,
            )
            byline(noting.author, noting.modified)?.let {
                Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            OutlinedTextField(
                value = text,
                onValueChange = { text = it },
                readOnly = !noting.editable,
                minLines = 3,
                maxLines = 10,
                modifier = Modifier
                    .fillMaxWidth()
                    .focusRequester(focus),
            )
            Row(verticalAlignment = Alignment.CenterVertically) {
                if (noting.id != 0 && noting.editable && noting.isNote) {
                    TextButton(onClick = { close(onDelete) }) { Text(stringResource(R.string.delete)) }
                }
                Spacer(Modifier.weight(1f))
                if (noting.editable) {
                    TextButton(onClick = { close(onDismiss) }) { Text(stringResource(android.R.string.cancel)) }
                    TextButton(
                        onClick = { close { onSave(text) } },
                        enabled = text != noting.text && (text.isNotBlank() || noting.id != 0),
                    ) { Text(stringResource(R.string.save)) }
                } else {
                    TextButton(onClick = { close(onDismiss) }) { Text(stringResource(R.string.close)) }
                }
            }
        }
    }
    // A new note, or nothing written yet, is for writing
    LaunchedEffect(Unit) { if (noting.editable && noting.text.isEmpty()) focus.requestFocus() }
}

/** An annotation on a page, as the Annotations tab lists it */
internal class Listed(val page: Int, val annot: Annot)

/** What the Annotations tab lists: not form fields, links or popups, nor replies */
private fun Annot.isListed() = type != Annot.WIDGET && type != Annot.LINK && type != Annot.POPUP && inReplyTo == 0

/**
 * Every annotation, page by page, found again after each edit; [onOpen] for one tapped
 * on, as reading a note
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotationList(content: PanelContent, annots: suspend (Int) -> List<Annot>, onOpen: (Listed) -> Unit, modifier: Modifier = Modifier) {
    val count = content.sizes.size
    var found by remember { mutableStateOf<List<Listed>?>(null) }
    var scanned by remember { mutableFloatStateOf(1f) }
    LaunchedEffect(content.edits.changes) {
        val next = ArrayList<Listed>()
        for (page in 0 until count) {
            scanned = page / count.toFloat()
            annots(page).filter { it.isListed() }.mapTo(next) { Listed(page, it) }
            // Shows what's found so far the first time, then the old list until it's all found again
            if (found == null && page % 16 == 15) found = next.toList()
            yield()
        }
        found = next
        scanned = 1f
    }
    Box(modifier.fillMaxSize()) {
        val list = found
        if (list != null && list.isEmpty() && scanned >= 1f) {
            Text(
                stringResource(R.string.no_annotations),
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.align(Alignment.Center).padding(24.dp),
            )
        }
        LazyColumn(
            contentPadding = PaddingValues(start = 12.dp, end = 12.dp, top = 8.dp, bottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding() + 16.dp),
            modifier = Modifier.fillMaxSize(),
        ) {
            items(list.orEmpty(), key = { "${it.page}:${it.annot.id}" }) { listed ->
                Item(listed, content.label(listed.page), onClick = { onOpen(listed) })
            }
        }
        if (scanned < 1f) {
            LinearWavyProgressIndicator(progress = { scanned }, modifier = Modifier.fillMaxWidth().align(Alignment.TopCenter))
        }
    }
}

@Composable
private fun Item(listed: Listed, label: String, onClick: () -> Unit) {
    val annot = listed.annot
    val colors = MaterialTheme.colorScheme
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = 56.dp)
            .clip(MaterialTheme.shapes.large)
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        Box(contentAlignment = Alignment.Center) {
            Icon(painterResource(annot.icon), contentDescription = null, tint = colors.onSurfaceVariant)
            if (annot.hasColor) {
                Box(
                    Modifier
                        .align(Alignment.BottomEnd)
                        .size(10.dp)
                        .clip(CircleShape)
                        .background(Color(red = annot.red, green = annot.green, blue = annot.blue)),
                )
            }
        }
        Column(Modifier.weight(1f)) {
            Text(
                annot.contents?.takeIf { it.isNotBlank() } ?: stringResource(annot.kindLabel),
                style = MaterialTheme.typography.bodyLarge,
                maxLines = 3,
                overflow = TextOverflow.Ellipsis,
            )
            byline(annot.author, annot.modified)?.let {
                Text(it, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
        Text(label, style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant, maxLines = 1)
    }
}

private val Annot.icon: Int
    get() = markup?.icon ?: when (type) {
        Annot.NOTE -> R.drawable.ic_sticky_note_2
        Annot.INK -> R.drawable.ic_stylus
        else -> R.drawable.ic_draw
    }

private val Annot.kindLabel: Int
    get() = markup?.label ?: when (type) {
        Annot.NOTE -> R.string.note
        Annot.INK -> R.string.drawing
        Annot.FREE_TEXT -> R.string.text_box
        Annot.STAMP -> R.string.stamp
        else -> R.string.annotation
    }
