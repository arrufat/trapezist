package io.arrufat.trapezist.reader

import io.arrufat.trapezist.LocalPlatform
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import io.arrufat.trapezist.resources.*
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenuGroup
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.DropdownMenuPopup
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import io.arrufat.trapezist.Tooltip
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.pluralStringResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.data.MarkupColors
import kotlinx.coroutines.yield

/** Yellow, as the desktop app's notes */
internal val NoteColor = MarkupColors[0]

/** Per-annotation context actions offered in [AnnotationList] rows */
internal class AnnotRowActions(
    val onEdit: (Listed) -> Unit,
    val onReply: (Listed) -> Unit,
    val onCopy: (Listed) -> Unit,
    val onCut: (Listed) -> Unit,
    val onDelete: (Listed) -> Unit,
)

internal val LocalAnnotRowActions = staticCompositionLocalOf<AnnotRowActions?> { null }

/**
 * A note or caret opened to read or write, or another annotation's comment: [id] 0 for a note or
 * caret not yet added, its icon's corner at ([x], [y])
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
    /** True when adding or editing an Insertion Mark (Caret) */
    val isCaret: Boolean = false,
    /** Color for a new note or caret */
    val color: Int = NoteColor,
)

internal fun Annot.noting(page: Int) = Noting(
    page, id, contents.orEmpty(), x0, y0, author, modified,
    editable = !readonly,
    isNote = type == Annot.NOTE,
    isCaret = type == Annot.CARET,
    color = color ?: NoteColor,
)

@Composable
private fun byline(author: String?, modified: Long): String? {
    val platform = LocalPlatform.current
    val date = modified.takeIf { it > 0 }?.let { platform.formatDateTime(it) }
    return listOfNotNull(author?.takeIf { it.isNotBlank() }, date).joinToString(" · ").ifEmpty { null }
}

/** What answers annotation [id], replies to replies too, oldest first, as a thread reads */
internal fun threadOf(annots: List<Annot>, id: Int): List<Annot> {
    if (id == 0) return emptyList()
    val ids = hashSetOf(id)
    val thread = ArrayList<Annot>()
    // Replies come after what they answer, but needn't: until no more are found
    do {
        val found = annots.filter { it.inReplyTo in ids && it.id !in ids }
        for (reply in found) ids += reply.id
        thread += found
    } while (found.isNotEmpty())
    return thread.sortedWith(compareBy({ it.modified }, { it.id }))
}

/**
 * A note, caret, or comment, and its thread: [replies] under it, and a field to answer it, which
 * anyone can, as in a shared review. [onSave] gets the text changed, and the reply, each null
 * if there's none.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun NoteSheet(
    noting: Noting,
    replies: List<Annot>,
    onSave: (text: String?, reply: String?) -> Unit,
    onDelete: () -> Unit,
    onDismiss: () -> Unit,
) {
    var text by rememberSaveable(noting.page, noting.id, noting.isCaret) { mutableStateOf(noting.text) }
    var reply by rememberSaveable(noting.page, noting.id, noting.isCaret) { mutableStateOf("") }
    val canReply = noting.id != 0
    val focus = remember { FocusRequester() }
    val title = stringResource(
        when {
            noting.isCaret -> Res.string.new_caret
            noting.id == 0 -> Res.string.new_note
            noting.isNote -> Res.string.note
            else -> Res.string.comment
        },
    )
    ReaderSheet(title, onDismiss, Modifier.imePadding().verticalScroll(rememberScrollState())) { close ->
        byline(noting.author, noting.modified)?.let {
            Text(it, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        OutlinedTextField(
            value = text,
            onValueChange = { text = it },
            readOnly = !noting.editable,
            placeholder = if (noting.isCaret) ({ Text(stringResource(Res.string.caret_hint)) }) else null,
            minLines = 3,
            maxLines = 10,
            modifier = Modifier
                .fillMaxWidth()
                .focusRequester(focus),
        )
        for (answer in replies) Reply(answer)
        if (canReply) {
            OutlinedTextField(
                value = reply,
                onValueChange = { reply = it },
                placeholder = { Text(stringResource(Res.string.reply)) },
                minLines = 1,
                maxLines = 6,
                modifier = Modifier.fillMaxWidth(),
            )
        }
        // A new caret can be saved even with empty text; notes require text or an edit
        val changed = noting.editable && (
            (noting.isCaret && noting.id == 0) ||
                (text != noting.text && (text.isNotBlank() || noting.id != 0))
            )
        val replying = reply.isNotBlank()
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            if (noting.id != 0 && noting.editable && (noting.isNote || noting.isCaret)) {
                TextButton(
                    onClick = { close(onDelete) },
                    shapes = ButtonDefaults.shapes(),
                    colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
                ) { Text(stringResource(Res.string.delete)) }
            }
            Spacer(Modifier.weight(1f))
            if (noting.editable || canReply) {
                TextButton(onClick = { close(onDismiss) }, shapes = ButtonDefaults.shapes()) { Text(stringResource(Res.string.cancel)) }
                Button(
                    onClick = { close { onSave(text.takeIf { changed }, reply.trim().takeIf { replying }) } },
                    enabled = changed || replying,
                    shapes = ButtonDefaults.shapes(),
                ) { Text(stringResource(if (replying && !changed) Res.string.reply else Res.string.save)) }
            } else {
                TextButton(onClick = { close(onDismiss) }, shapes = ButtonDefaults.shapes()) { Text(stringResource(Res.string.close)) }
            }
        }
    }
    // A new note, or nothing written yet, is for writing
    LaunchedEffect(Unit) { if (noting.editable && noting.text.isEmpty()) focus.requestFocus() }
}

/** One answer in a thread: who and when, then what they said */
@Composable
private fun Reply(annot: Annot) {
    Column(
        Modifier
            .fillMaxWidth()
            .clip(MaterialTheme.shapes.medium)
            .background(MaterialTheme.colorScheme.surfaceContainerHigh)
            .padding(horizontal = 16.dp, vertical = 10.dp),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        byline(annot.author, annot.modified)?.let {
            Text(it, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Text(annot.contents.orEmpty(), style = MaterialTheme.typography.bodyMedium)
    }
}

internal class Listed(val page: Int, val annot: Annot, val replyCount: Int = 0)

/** Not form fields, links or popups, nor replies */
private fun Annot.isListed() = type != Annot.WIDGET && type != Annot.LINK && type != Annot.POPUP && inReplyTo == 0

private fun listedWithReplies(page: Int, all: List<Annot>): List<Listed> {
    val listed = all.filter { it.isListed() }
    val replies = all.filter { it.inReplyTo != 0 }.groupBy { it.inReplyTo }
    if (replies.isEmpty()) return listed.map { Listed(page, it) }
    return listed.map { Listed(page, it, replyCount(replies, it.id)) }
}

/** How many of [replies], by what they answer, answer [id], replies to replies too, as [threadOf] finds them */
private fun replyCount(replies: Map<Int, List<Annot>>, id: Int): Int {
    if (id == 0) return 0
    val seen = hashSetOf(id)
    val answered = ArrayDeque(listOf(id))
    var count = 0
    while (answered.isNotEmpty()) {
        for (reply in replies[answered.removeFirst()].orEmpty()) {
            if (seen.add(reply.id)) {
                count++
                answered += reply.id
            }
        }
    }
    return count
}

/** Every annotation, page by page, found again after each edit */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AnnotationList(
    content: PanelContent,
    annots: suspend (Int) -> List<Annot>,
    onOpen: (Listed) -> Unit,
    modifier: Modifier = Modifier,
) {
    val rowActions = LocalAnnotRowActions.current
    val count = content.sizes.size
    var found by remember { mutableStateOf<List<Listed>?>(null) }
    var scanned by remember { mutableFloatStateOf(1f) }
    var complete by remember { mutableStateOf(false) }
    var lastChange by remember { mutableIntStateOf(-1) }
    LaunchedEffect(content.edits.changes) {
        val currentChange = content.edits.changes
        val existing = found
        val changedPage = content.edits.lastChangedPage
        if (complete && existing != null && changedPage != null && currentChange == lastChange + 1) {
            val updated = listedWithReplies(changedPage, annots(changedPage))
            val next = ArrayList<Listed>(existing.size + updated.size)
            var inserted = false
            for (item in existing) {
                if (item.page == changedPage) continue
                if (!inserted && item.page > changedPage) {
                    next.addAll(updated)
                    inserted = true
                }
                next.add(item)
            }
            if (!inserted) next.addAll(updated)
            found = next
            lastChange = currentChange
            return@LaunchedEffect
        }
        complete = false
        val next = ArrayList<Listed>()
        for (page in 0 until count) {
            if (page % 16 == 0) scanned = page / count.toFloat()
            next.addAll(listedWithReplies(page, annots(page)))
            if (found == null && page % 16 == 15) found = next.toList()
            yield()
        }
        found = next
        scanned = 1f
        complete = true
        lastChange = currentChange
    }
    Box(modifier.fillMaxSize()) {
        val list = found
        if (list != null && list.isEmpty() && scanned >= 1f) {
            PanelEmptyState(Res.string.no_annotations, icon = Res.drawable.ic_draw)
        }
        LazyColumn(
            contentPadding = panelListPadding(top = 8.dp, extraBottom = 16.dp),
            modifier = Modifier.fillMaxSize(),
        ) {
            items(list.orEmpty(), key = { "${it.page}:${it.annot.id}" }) { listed ->
                Item(listed, content.label(listed.page), onClick = { onOpen(listed) }, actions = rowActions)
            }
        }
        if (scanned < 1f) {
            LinearWavyProgressIndicator(progress = { scanned }, modifier = Modifier.fillMaxWidth().align(Alignment.TopCenter))
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Item(listed: Listed, label: String, onClick: () -> Unit, actions: AnnotRowActions?) {
    val annot = listed.annot
    val colors = MaterialTheme.colorScheme
    val haptics = LocalHapticFeedback.current
    var menu by remember { mutableStateOf(false) }
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = 56.dp)
            .clip(MaterialTheme.shapes.large)
            .combinedClickable(
                onClick = onClick,
                onLongClick = actions?.let {
                    {
                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        menu = true
                    }
                },
            )
            .padding(start = 8.dp, end = 4.dp, top = 8.dp, bottom = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        // Color accent bar
        Box(
            Modifier
                .width(4.dp)
                .height(36.dp)
                .clip(CircleShape)
                .background(annot.color?.let { Color(it) } ?: colors.outlineVariant),
        )
        Icon(painterResource(annot.icon), contentDescription = null, tint = colors.onSurfaceVariant)
        Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(
                annot.contents?.takeIf { it.isNotBlank() } ?: stringResource(annot.kindLabel),
                style = MaterialTheme.typography.bodyLarge,
                maxLines = 3,
                overflow = TextOverflow.Ellipsis,
            )
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                byline(annot.author, annot.modified)?.let {
                    Text(
                        it,
                        style = MaterialTheme.typography.bodySmall,
                        color = colors.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        modifier = Modifier.weight(1f, fill = false),
                    )
                }
                if (listed.replyCount > 0) {
                    Surface(
                        shape = CircleShape,
                        color = colors.secondaryContainer,
                        contentColor = colors.onSecondaryContainer,
                    ) {
                        Text(
                            pluralStringResource(Res.plurals.reply_count, listed.replyCount, listed.replyCount),
                            style = MaterialTheme.typography.labelSmall,
                            modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                        )
                    }
                }
            }
        }
        Text(label, style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant, maxLines = 1)
        if (actions != null) {
            Box {
                Tooltip(Res.string.more_options, enabled = !menu) {
                    IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more_options))
                    }
                }
                AnnotRowMenu(
                    expanded = menu,
                    readonly = annot.readonly,
                    onEdit = {
                        menu = false
                        actions.onEdit(listed)
                    },
                    onReply = {
                        menu = false
                        actions.onReply(listed)
                    },
                    onCopy = {
                        menu = false
                        actions.onCopy(listed)
                    },
                    onCut = {
                        menu = false
                        actions.onCut(listed)
                    },
                    onDelete = {
                        menu = false
                        actions.onDelete(listed)
                    },
                    onDismiss = { menu = false },
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun AnnotRowMenu(
    expanded: Boolean,
    readonly: Boolean,
    onEdit: () -> Unit,
    onReply: () -> Unit,
    onCopy: () -> Unit,
    onCut: () -> Unit,
    onDelete: () -> Unit,
    onDismiss: () -> Unit,
) {
    DropdownMenuPopup(expanded = expanded, onDismissRequest = onDismiss) {
        val groupCount = if (readonly) 2 else 3
        DropdownMenuGroup(shapes = MenuDefaults.groupShape(0, groupCount)) {
            DropdownMenuItem(
                text = { Text(stringResource(Res.string.edit)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_draw), contentDescription = null) },
                onClick = onEdit,
            )
            DropdownMenuItem(
                text = { Text(stringResource(Res.string.reply)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_add_comment), contentDescription = null) },
                onClick = onReply,
            )
        }
        Spacer(Modifier.height(MenuDefaults.GroupSpacing))
        DropdownMenuGroup(shapes = MenuDefaults.groupShape(1, groupCount)) {
            DropdownMenuItem(
                text = { Text(stringResource(Res.string.copy)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_content_copy), contentDescription = null) },
                onClick = onCopy,
            )
            if (!readonly) {
                DropdownMenuItem(
                    text = { Text(stringResource(Res.string.cut)) },
                    leadingIcon = { Icon(painterResource(Res.drawable.ic_content_cut), contentDescription = null) },
                    onClick = onCut,
                )
            }
        }
        if (!readonly) {
            Spacer(Modifier.height(MenuDefaults.GroupSpacing))
            DropdownMenuGroup(shapes = MenuDefaults.groupShape(2, groupCount)) {
                DropdownMenuItem(
                    text = { Text(stringResource(Res.string.delete), color = MaterialTheme.colorScheme.error) },
                    leadingIcon = { Icon(painterResource(Res.drawable.ic_delete), contentDescription = null, tint = MaterialTheme.colorScheme.error) },
                    onClick = onDelete,
                )
            }
        }
    }
}

private val Annot.icon: DrawableResource
    get() = markup?.icon ?: when (type) {
        Annot.NOTE -> Res.drawable.ic_sticky_note_2
        Annot.CARET -> Res.drawable.ic_caret
        Annot.INK -> Res.drawable.ic_stylus
        Annot.FREE_TEXT -> Res.drawable.ic_title
        Annot.REDACT -> Res.drawable.ic_redact
        Annot.FILE_ATTACHMENT -> Res.drawable.ic_attach_file
        Annot.LINE -> Res.drawable.ic_arrow_outward
        Annot.SQUARE -> Res.drawable.ic_rectangle
        Annot.CIRCLE -> Res.drawable.ic_circle
        Annot.POLYGON, Annot.POLYLINE -> Res.drawable.ic_polygon
        Annot.STAMP -> Res.drawable.ic_add_photo_alternate
        else -> Res.drawable.ic_draw
    }

private val Annot.kindLabel: StringResource
    get() = markup?.label ?: when (type) {
        Annot.NOTE -> Res.string.note
        Annot.CARET -> Res.string.caret_tool
        Annot.INK -> Res.string.drawing
        Annot.FREE_TEXT -> Res.string.text_box
        Annot.STAMP -> Res.string.stamp
        Annot.REDACT -> Res.string.redact
        Annot.FILE_ATTACHMENT -> Res.string.attachment
        Annot.LINE -> Res.string.arrow
        Annot.SQUARE -> Res.string.rectangle
        Annot.CIRCLE -> Res.string.ellipse
        Annot.POLYGON, Annot.POLYLINE -> Res.string.polygon
        else -> Res.string.annotation
    }
