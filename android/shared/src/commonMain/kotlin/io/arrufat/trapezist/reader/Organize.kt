@file:OptIn(ExperimentalComposeUiApi::class)

package io.arrufat.trapezist.reader

import androidx.compose.animation.core.animateDpAsState
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.FloatingToolbarDefaults.VibrantFloatingActionButton
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.TooltipPosition
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.mutableStateSetOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.snapshots.SnapshotStateSet
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Opened
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.navigationevent.NavigationEventInfo
import androidx.navigationevent.compose.NavigationBackHandler
import androidx.navigationevent.compose.rememberNavigationEventState
import io.arrufat.trapezist.core.Size
import androidx.compose.ui.graphics.ImageBitmap
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Lru
import io.arrufat.trapezist.rememberOpenDocument
import io.arrufat.trapezist.rememberSaveCopy
import io.arrufat.trapezist.resources.*
import kotlinx.io.IOException
import org.jetbrains.compose.resources.getString
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.pluralStringResource
import org.jetbrains.compose.resources.stringResource
import io.arrufat.trapezist.core.Changed
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import sh.calvin.reorderable.ReorderableItem
import sh.calvin.reorderable.rememberReorderableLazyGridState

/**
 * A page as organizing shows it. [id] follows it as it moves, for the grid and its thumbnail;
 * [turn] counts its rotations, so it's drawn again.
 */
private data class PageItem(val id: Long, val size: Size, val turn: Int = 0)

private data class ThumbKey(val id: Long, val turn: Int)

/** Room under the grid for the toolbar */
private val ToolbarRoom = 88.dp

/**
 * Organizing a PDF's pages, full screen: tap to select, hold to drag, then rotate, delete, extract
 * or insert. Every change is one undo step of the document's, as any edit. [onDone] with the page
 * to read from.
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun OrganizePages(opened: Opened, page: Int, dark: Boolean, onDone: (Int) -> Unit) {
    val document = opened.document
    val edits = opened.edits
    val platform = LocalPlatform.current
    val haptics = LocalHapticFeedback.current
    val scope = rememberCoroutineScope()
    val cantEdit = stringResource(Res.string.cant_edit)
    val pagesSaved = stringResource(Res.string.pages_saved)

    val ids = remember { Ids() }
    val items = remember { mutableStateListOf<PageItem>().apply { addAll(document.pageSizes.map { PageItem(ids.next(), it) }) } }
    // By page number across a configuration change, as the ids are new then
    val selected = rememberSaveable(
        saver = Saver<SnapshotStateSet<Long>, IntArray>(
            save = { set -> items.indices.filter { items[it].id in set }.toIntArray() },
            restore = { pages -> mutableStateSetOf<Long>().apply { pages.forEach { p -> items.getOrNull(p)?.let { add(it.id) } } } },
        ),
    ) { mutableStateSetOf() }
    val thumbs = remember { ThumbCache() }
    val editing = remember { Mutex() }
    var busy by remember { mutableStateOf(false) }
    // Bumped as each change begins and ends: a thumbnail drawn across one may show another page
    var generation by remember { mutableIntStateOf(0) }

    /** As the document has them now, all new: after an undo, or anything unexpected */
    fun reset() {
        items.clear()
        items.addAll(document.pageSizes.map { PageItem(ids.next(), it) })
        selected.clear()
        thumbs.clear()
    }

    fun indexOf(id: Long) = items.indexOfFirst { it.id == id }
    fun selectedIndices(): IntArray = items.indices.filter { items[it].id in selected }.toIntArray()

    /** One at a time; a failure says so and starts again from the document */
    fun act(block: suspend () -> Unit) {
        scope.launch {
            editing.withLock {
                busy = true
                generation++
                try {
                    block()
                    if (items.size != document.pageCount) reset()
                } catch (e: IOException) {
                    platform.notify(e.message ?: cantEdit)
                    reset()
                } catch (_: IllegalArgumentException) {
                    platform.notify(cantEdit)
                    reset()
                } catch (_: IndexOutOfBoundsException) {
                    platform.notify(cantEdit)
                    reset()
                } finally {
                    busy = false
                    generation++
                }
            }
        }
    }

    /** [moving], in their order in [before], go before [ahead], or last if null */
    fun move(before: List<PageItem>, moving: Set<Long>, ahead: Long?) = act {
        val pages = before.indices.filter { before[it].id in moving }.toIntArray()
        val at = ahead?.let { id -> before.indexOfFirst { it.id == id } } ?: before.size
        val result = before.filter { it.id !in moving }.toMutableList().apply {
            val group = before.filter { it.id in moving }
            val insertAt = ahead?.let { id -> indexOfFirst { it.id == id } } ?: size
            addAll(insertAt, group)
        }
        if (result.map { it.id } == before.map { it.id }) {
            // Dropped where it was
            items.clear()
            items.addAll(before)
            return@act
        }
        edits.apply(document.movePages(pages, at))
        items.clear()
        items.addAll(result)
    }

    /** A single page one step earlier or later, for screen readers, which can't drag */
    fun step(id: Long, by: Int) {
        val i = indexOf(id)
        val to = i + by
        if (i < 0 || to !in items.indices) return
        val before = items.toList()
        val rest = before.filter { it.id != id }
        // The page that will follow it
        val ahead = rest.getOrNull(to)?.id
        move(before, setOf(id), ahead)
    }

    // A drag moves the page under the finger, and the others selected with it when it's one of them
    var dragStart by remember { mutableStateOf<List<PageItem>?>(null) }
    val grid = rememberLazyGridState()
    val reorder = rememberReorderableLazyGridState(grid) { from, to ->
        val f = indexOf(from.key as Long)
        val t = indexOf(to.key as Long)
        if (f >= 0 && t >= 0) items.add(t, items.removeAt(f))
    }
    val drop: (Long) -> Unit = { id ->
        val before = dragStart
        dragStart = null
        val now = items.toList()
        // Held but not dragged: nothing moves, not even the others selected
        if (before != null && now.map { it.id } != before.map { it.id }) {
            val moving = if (id in selected) selected.toSet() else setOf(id)
            val after = now.drop(now.indexOfFirst { it.id == id } + 1).firstOrNull { it.id !in moving }?.id
            move(before, moving, after)
        }
    }

    val inserter = rememberOpenDocument { place ->
        val at = selectedIndices().maxOrNull()?.plus(1) ?: items.size
        act {
            val count = platform.documents.fetch(place).use { document.insertPages(at, it) }
            edits.apply(Changed(null, pages = true))
            val added = (at until at + count).map { PageItem(ids.next(), document.pageSizes[it]) }
            items.addAll(at, added)
            selected.clear()
            selected.addAll(added.map { it.id })
            grid.animateScrollToItem(at)
        }
    }
    var extracting by remember { mutableStateOf<IntArray?>(null) }
    val extractor = rememberSaveCopy { place ->
        val pages = extracting
        extracting = null
        if (place == null || pages == null) return@rememberSaveCopy
        act {
            document.extractPages(pages).use { platform.documents.write(it, place) }
            platform.notify(pagesSaved)
        }
    }
    val extractName = stringResource(Res.string.extracted_name, document.name)

    val done = { onDone(selectedIndices().firstOrNull() ?: page.coerceIn(0, (items.size - 1).coerceAtLeast(0))) }
    NavigationBackHandler(
        state = rememberNavigationEventState(NavigationEventInfo.None),
        isBackEnabled = true,
        onBackCompleted = { if (selected.isNotEmpty()) selected.clear() else done() },
    )

    val colors = MaterialTheme.colorScheme
    val bar = TopAppBarDefaults.pinnedScrollBehavior()
    Scaffold(
        modifier = Modifier.nestedScroll(bar.nestedScrollConnection),
        containerColor = colors.surfaceContainer,
        topBar = {
            TopAppBar(
                scrollBehavior = bar,
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = colors.surfaceContainer,
                    scrolledContainerColor = colors.surfaceContainerHigh,
                ),
                navigationIcon = {
                    if (selected.isEmpty()) {
                        Tooltip(Res.string.done, TooltipPosition.Below) {
                            IconButton(onClick = done, shapes = IconButtonDefaults.shapes()) {
                                Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = stringResource(Res.string.done))
                            }
                        }
                    } else {
                        Tooltip(Res.string.deselect_all, TooltipPosition.Below) {
                            IconButton(onClick = { selected.clear() }, shapes = IconButtonDefaults.shapes()) {
                                Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.deselect_all))
                            }
                        }
                    }
                },
                title = {
                    if (selected.isEmpty()) {
                        Column {
                            Text(stringResource(Res.string.organize_pages), style = MaterialTheme.typography.titleMedium)
                            Text(
                                stringResource(Res.string.organize_hint),
                                style = MaterialTheme.typography.labelMedium,
                                color = colors.onSurfaceVariant,
                            )
                        }
                    } else {
                        Text(pluralStringResource(Res.plurals.selected_count, selected.size, selected.size), style = MaterialTheme.typography.titleMedium)
                    }
                },
                actions = {
                    if (selected.size == items.size && items.isNotEmpty()) {
                        Tooltip(Res.string.deselect_all, TooltipPosition.Below) {
                            IconButton(onClick = { selected.clear() }, shapes = IconButtonDefaults.shapes()) {
                                Icon(painterResource(Res.drawable.ic_deselect), contentDescription = stringResource(Res.string.deselect_all))
                            }
                        }
                    } else {
                        Tooltip(Res.string.select_all, TooltipPosition.Below) {
                            IconButton(onClick = { selected.addAll(items.map { it.id }) }, shapes = IconButtonDefaults.shapes()) {
                                Icon(painterResource(Res.drawable.ic_select_all), contentDescription = stringResource(Res.string.select_all))
                            }
                        }
                    }
                    Tooltip(Res.string.undo, TooltipPosition.Below) {
                        IconButton(
                            onClick = {
                                act {
                                    edits.apply(document.undo())
                                    reset()
                                }
                            },
                            enabled = edits.canUndo && !busy,
                            shapes = IconButtonDefaults.shapes(),
                        ) {
                            Icon(painterResource(Res.drawable.ic_undo), contentDescription = stringResource(Res.string.undo))
                        }
                    }
                    Tooltip(Res.string.redo, TooltipPosition.Below) {
                        IconButton(
                            onClick = {
                                act {
                                    edits.apply(document.redo())
                                    reset()
                                }
                            },
                            enabled = edits.canRedo && !busy,
                            shapes = IconButtonDefaults.shapes(),
                        ) {
                            Icon(painterResource(Res.drawable.ic_redo), contentDescription = stringResource(Res.string.redo))
                        }
                    }
                },
            )
        },
    ) { padding ->
        val navBottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
        Box(Modifier.fillMaxSize()) {
            LazyVerticalGrid(
                state = grid,
                columns = GridCells.Adaptive(112.dp),
                contentPadding = PaddingValues(
                    start = 12.dp,
                    end = 12.dp,
                    top = padding.calculateTopPadding() + 8.dp,
                    bottom = navBottom + FloatingToolbarDefaults.ScreenOffset + ToolbarRoom,
                ),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier.fillMaxSize(),
            ) {
                items(items, key = { it.id }) { item ->
                    ReorderableItem(reorder, key = item.id) { dragging ->
                        val index = indexOf(item.id)
                        val isSelected = item.id in selected
                        val moveEarlier = stringResource(Res.string.move_earlier)
                        val moveLater = stringResource(Res.string.move_later)
                        val description = stringResource(Res.string.page_n, index + 1)
                        Column(
                            Modifier
                                .clip(MaterialTheme.shapes.medium)
                                .background(if (isSelected) colors.secondaryContainer else Color.Transparent)
                                .longPressDraggableHandle(
                                    enabled = !busy,
                                    onDragStarted = {
                                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                        dragStart = items.toList()
                                    },
                                    onDragStopped = { drop(item.id) },
                                )
                                .clickable(enabled = !busy) { if (!selected.remove(item.id)) selected.add(item.id) }
                                .padding(6.dp)
                                .semantics {
                                    contentDescription = description
                                    this.selected = isSelected
                                    customActions = listOf(
                                        CustomAccessibilityAction(moveEarlier) { step(item.id, -1).let { true } },
                                        CustomAccessibilityAction(moveLater) { step(item.id, 1).let { true } },
                                    )
                                },
                            horizontalAlignment = Alignment.CenterHorizontally,
                        ) {
                            PageThumb(opened, item, index, isSelected, dragging, dark, thumbs, generation.takeIf { !busy }) { generation }
                            Text(
                                "${index + 1}",
                                style = MaterialTheme.typography.labelMedium,
                                color = if (isSelected) colors.onSecondaryContainer else colors.onSurfaceVariant,
                                modifier = Modifier.padding(top = 6.dp),
                            )
                        }
                    }
                }
            }

            val any = selected.isNotEmpty() && !busy
            HorizontalFloatingToolbar(
                expanded = true,
                colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors(),
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(bottom = navBottom + FloatingToolbarDefaults.ScreenOffset),
                floatingActionButton = {
                    Tooltip(Res.string.insert_pages) {
                        VibrantFloatingActionButton(onClick = { if (!busy) inserter() }) {
                            Icon(painterResource(Res.drawable.ic_add), contentDescription = stringResource(Res.string.insert_pages))
                        }
                    }
                },
            ) {
                Tooltip(Res.string.rotate_left) {
                    IconButton(
                        onClick = {
                            val pages = selectedIndices()
                            act {
                                edits.apply(document.rotatePages(pages, -90))
                                for (i in pages) items[i] = items[i].copy(size = document.pageSizes[i], turn = items[i].turn + 1)
                            }
                        },
                        enabled = any,
                        shapes = IconButtonDefaults.shapes(),
                    ) {
                        Icon(painterResource(Res.drawable.ic_rotate_left), contentDescription = stringResource(Res.string.rotate_left))
                    }
                }
                Tooltip(Res.string.rotate_right) {
                    IconButton(
                        onClick = {
                            val pages = selectedIndices()
                            act {
                                edits.apply(document.rotatePages(pages, 90))
                                for (i in pages) items[i] = items[i].copy(size = document.pageSizes[i], turn = items[i].turn + 1)
                            }
                        },
                        enabled = any,
                        shapes = IconButtonDefaults.shapes(),
                    ) {
                        Icon(painterResource(Res.drawable.ic_rotate_right), contentDescription = stringResource(Res.string.rotate_right))
                    }
                }
                Tooltip(Res.string.delete_pages) {
                    IconButton(
                        onClick = {
                            val pages = selectedIndices()
                            val gone = selected.toSet()
                            act {
                                edits.apply(document.deletePages(pages))
                                items.removeAll { it.id in gone }
                                selected.clear()
                            }
                        },
                        // A PDF keeps one page at least
                        enabled = any && selected.size < items.size,
                        shapes = IconButtonDefaults.shapes(),
                    ) {
                        Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.delete_pages))
                    }
                }
                Tooltip(Res.string.insert_blank_page) {
                    IconButton(
                        onClick = {
                            val indices = selectedIndices()
                            val at = indices.maxOrNull()?.plus(1) ?: items.size
                            val refIndex = indices.lastOrNull() ?: page.coerceIn(0, (items.size - 1).coerceAtLeast(0))
                            val refSize = items.getOrNull(refIndex)?.size ?: Size(595.28f, 841.89f)
                            act {
                                edits.apply(document.insertBlankPage(at, refSize.width, refSize.height))
                                val added = PageItem(ids.next(), document.pageSizes[at])
                                items.add(at, added)
                                selected.clear()
                                selected.add(added.id)
                                grid.animateScrollToItem(at)
                            }
                        },
                        enabled = !busy,
                        shapes = IconButtonDefaults.shapes(),
                    ) {
                        Icon(painterResource(Res.drawable.ic_note_add), contentDescription = stringResource(Res.string.insert_blank_page))
                    }
                }
                Tooltip(Res.string.extract_pages) {
                    IconButton(
                        onClick = {
                            extracting = selectedIndices()
                            extractor("$extractName.pdf")
                        },
                        enabled = any,
                        shapes = IconButtonDefaults.shapes(),
                    ) {
                        Icon(painterResource(Res.drawable.ic_file_export), contentDescription = stringResource(Res.string.extract_pages))
                    }
                }
            }
        }
    }
}

/** New ids for pages as they appear */
private class Ids {
    private var last = 0L

    fun next() = ++last
}

/** Thumbnails by page, not by number, so a page moved keeps its own */
private class ThumbCache(budget: Int = 24 * 1024 * 1024) {
    private val cache = Lru<ThumbKey, ImageBitmap>(budget) { it.width * it.height * 4 }

    fun get(key: ThumbKey): ImageBitmap? = cache[key]

    fun put(key: ThumbKey, image: ImageBitmap) {
        cache.put(key, image)
    }

    fun clear() = cache.clear()
}

@Composable
private fun PageThumb(
    opened: Opened,
    item: PageItem,
    index: Int,
    selected: Boolean,
    dragging: Boolean,
    /** Drawn as the reader shows pages */
    dark: Boolean,
    thumbs: ThumbCache,
    /** Null while the pages change, when nothing is drawn */
    generation: Int?,
    /** The generation now, which a change that began meanwhile has bumped */
    current: () -> Int,
) {
    val colors = MaterialTheme.colorScheme
    val key = ThumbKey(item.id, item.turn)
    // Drawn by the number it has now, and kept only if no change began meanwhile: a page moved
    // or a change ended starts it again
    val image by produceState(remember(key) { thumbs.get(key) }, key, index, generation) {
        thumbs.get(key)?.let {
            value = it
            return@produceState
        }
        if (index < 0 || generation == null) return@produceState
        try {
            val drawn = opened.thumbs.thumbnail(index, Thumbnails.Width, Thumbnails.Height, dark)
            if (current() != generation) return@produceState
            thumbs.put(key, drawn)
            value = drawn
        } catch (_: IOException) {
            // Renumbered meanwhile: drawn again with its new number
        } catch (_: IndexOutOfBoundsException) {
        }
    }
    val elevation by animateDpAsState(if (dragging) 8.dp else 0.dp, MaterialTheme.motionScheme.fastSpatialSpec(), label = "lift")
    val shape = MaterialTheme.shapes.small
    Box(
        Modifier
            .fillMaxWidth()
            .aspectRatio(item.size.width / item.size.height)
            .shadow(elevation, shape)
            .clip(shape)
            .background(if (dark) DarkPaper else Color.White)
            .border(if (selected) 3.dp else 1.dp, if (selected) colors.primary else colors.outlineVariant, shape),
    ) {
        image?.let {
            Image(it, contentDescription = null, contentScale = ContentScale.FillBounds, modifier = Modifier.fillMaxSize())
        }
        if (selected) {
            Box(
                Modifier
                    .align(Alignment.TopEnd)
                    .padding(6.dp)
                    .size(24.dp)
                    .clip(CircleShape)
                    .background(colors.primary),
                contentAlignment = Alignment.Center,
            ) {
                Icon(painterResource(Res.drawable.ic_check), contentDescription = null, tint = colors.onPrimary, modifier = Modifier.size(18.dp))
            }
        }
    }
}
