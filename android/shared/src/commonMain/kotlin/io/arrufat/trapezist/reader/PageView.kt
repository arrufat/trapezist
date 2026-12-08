package io.arrufat.trapezist.reader

import androidx.compose.animation.core.animate
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.rememberScrollableState
import androidx.compose.foundation.gestures.scrollable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import kotlin.math.roundToInt
import kotlinx.coroutines.launch

/** Material's comfortable reading width, and its expanded-layout breakpoint */
internal val ReadingWidth = 840.dp

private const val MaxSearchFromSelection = 100
private const val DoubleTapZoom = 2.5f
private val Whitespace = Regex("\\s+")
private val PageGap = 12.dp

/**
 * The pages, scrolled, zoomed and drawn on, with what floats over them: the fast scroller, the
 * selection and what's being placed or filled. [over] draws above all of it, as the bars.
 */
@Composable
internal fun PageView(
    state: ReaderState,
    top: Dp,
    bottom: Dp,
    modifier: Modifier = Modifier,
    over: @Composable BoxScope.() -> Unit,
) {
    val rows = state.rows
    val list = state.list
    val zoom = state.zoom
    val document = state.document
    val density = LocalDensity.current
    val focusManager = LocalFocusManager.current
    val scope = state.scope
    val zoomSpec = MaterialTheme.motionScheme.defaultSpatialSpec<Float>()
    val canPan by remember { derivedStateOf { zoom.canPan } }
    BoxWithConstraints(
        modifier
            .pinchToZoom(onPinch = { factor, from, to -> zoom.zoomBy(factor, from, to, list) }, onEnd = zoom::settle)
            .drawing(
                document to rows,
                enabled = state.annotating && state.placing == null,
                draws = { type -> state.draws(type == PointerType.Stylus) },
                onDrag = state::drawTo,
                onEnd = state::endDrawing,
                onCancel = state::cancelDrawing,
                onErase = { state.erasing.trySend(it) },
            )
            .scrollable(rememberScrollableState(zoom::panBy), Orientation.Horizontal, enabled = canPan)
            .pointerInput(rows) {
                detectTapGestures(
                    onTap = { at ->
                        focusManager.clearFocus()
                        state.tap(at)
                    },
                    onLongPress = state::selectWord,
                    onDoubleTap = { at ->
                        scope.launch {
                            val target = if (zoom.zoom > 1.01f) 1f else DoubleTapZoom
                            animate(zoom.zoom, target, animationSpec = zoomSpec) { value, _ ->
                                zoom.zoomBy(value / zoom.zoom, at, at, list)
                            }
                            zoom.settle()
                        }
                    },
                )
            },
    ) {
        // Fitting the width, but a comfortable reading width on tablets and in landscape; or
        // whole pages between the bars
        val fitWidth = with(density) {
            val width = minOf(maxWidth - PageGap * 2, if (rows.isDual) ReadingWidth * 2 else ReadingWidth).roundToPx()
            if (state.fitsPage) minOf(width, ((maxHeight - top - bottom).toPx() / rows.tallest).roundToInt()) else width
        }
        zoom.fitWidth = fitWidth
        zoom.margin = with(density) { PageGap.roundToPx() }
        zoom.viewport = constraints.maxWidth
        val viewport = IntSize(constraints.maxWidth, constraints.maxHeight)
        LazyColumn(
            state = list,
            contentPadding = PaddingValues(top = top, bottom = bottom),
            verticalArrangement = Arrangement.spacedBy(PageGap),
            horizontalAlignment = Alignment.CenterHorizontally,
        ) {
            items(rows.rowCount, key = { rows.first(it) }) { row ->
                val pages = rows.pages(row)
                // As wide as the zoom makes them, and panned: read at layout, so a pinch only
                // relays out
                Layout(
                    content = {
                        for (index in pages) {
                            Page(
                                state.opened,
                                index,
                                rows.widthIn(index, fitWidth),
                                zoom.settled,
                                state.dark,
                                viewport,
                                matches = state.search.byPage[index],
                                current = state.search.currentMatch?.takeIf { it.page == index },
                                selected = state.selection?.takeIf { it.page == index }?.rects,
                                sketches = sketchesForPage(state.sketch, state.added, index),
                            )
                        }
                    },
                    modifier = Modifier.fillMaxWidth(),
                ) { measurables, constraints ->
                    val placeables = measurables.mapIndexed { i, it -> it.measure(Constraints.fixedWidth(rows.width(pages.first + i, zoom))) }
                    layout(constraints.maxWidth, placeables.maxOf { it.height }) {
                        placeables.forEachIndexed { i, it -> it.place(rows.left(pages.first + i, zoom), 0) }
                    }
                }
            }
        }

        if (document.pageCount > 3) {
            val map = remember(fitWidth, zoom.settled, rows) {
                ScrollMap(rows, (fitWidth * zoom.settled).roundToInt(), with(density) { PageGap.roundToPx() })
            }
            FastScroller(
                list,
                map,
                top = top,
                bottom = bottom,
                describe = { row -> describe(rows.first(row), state.labels, state.outline) },
            )
        }

        PageOverlays(state, clearTop = top)
        over()
    }
}

/** What floats over a page: the selection, what's picked, a signature placed, a field filled */
@Composable
private fun BoxScope.PageOverlays(state: ReaderState, clearTop: Dp) {
    val rows = state.rows
    val list = state.list
    val zoom = state.zoom
    val document = state.document
    val platform = state.platform
    val scope = state.scope
    state.selection?.let { selected ->
        // What's done with the text ends the selection
        val withText: (suspend (String) -> Unit) -> () -> Unit = { use ->
            {
                scope.launch {
                    document.text(selected)?.let { use(it) }
                    state.selection = null
                }
            }
        }
        PlacedOverlay(selected.page, rows, list, zoom) { placement ->
            SelectionOverlay(
                selected,
                placement,
                clearTop = clearTop,
                dragging = state.dragging,
                onDrag = { end, to -> state.drags.trySend(end to to) },
                onDragging = { state.dragging = it },
                onHighlight = if (document.isPdf) {
                    {
                        state.mark(selected, true)
                        state.selection = null
                    }
                } else {
                    null
                },
                onCopy = withText { platform.copyText(document.name, it) },
                onShare = withText { platform.shareText(it) },
                onSelectPage = { scope.launch { state.selection = document.selectPage(selected.page).takeUnless { it.isEmpty } ?: selected } },
                onSearch = withText {
                    state.search.query = it.replace(Whitespace, " ").trim().take(MaxSearchFromSelection)
                    state.search.active = true
                },
            )
        }
    }

    state.picked?.let { chosen ->
        PlacedOverlay(chosen.page, rows, list, zoom) { placement ->
            MarkupPicker(
                chosen,
                placement,
                clearTop = clearTop,
                onKind = { state.restyle(it, chosen.color, chosen.width) },
                onWidth = { state.restyle(null, chosen.color, it) },
                onColor = { state.restyle(chosen.kind, it, chosen.width) },
                onComment = {
                    state.picked = null
                    state.noting = Noting(chosen.page, chosen.id, chosen.comment, isNote = false)
                },
                onDelete = {
                    state.picked = null
                    state.delete(chosen.page, chosen.id)
                },
            )
        }
    }

    state.placing?.let { put ->
        PlacedOverlay(put.page, rows, list, zoom) { placement ->
            SignaturePlacer(
                put,
                placement,
                state.dark,
                clearTop = clearTop,
                onDone = { state.endPlacing(true) },
                onCancel = { state.endPlacing(false) },
                onDelete = if (put.id != 0) {
                    {
                        state.placing = null
                        state.delete(put.page, put.id)
                    }
                } else {
                    null
                },
            )
        }
    }

    state.filling?.let { field ->
        PlacedOverlay(field.page, rows, list, zoom) { placement ->
            FieldEditor(field, placement, state.dark) { text ->
                // Once, though both the keyboard's Done and losing focus end it
                if (state.filling === field) {
                    state.filling = null
                    if (text != field.annot.contents.orEmpty()) {
                        state.editPage(field.page) { document.fill(field.page, field.annot.id, text) }
                    }
                }
            }
        }
    }
}

/** Isolates scroll/zoom-dependent placement reads from the surrounding page list scope. */
@Composable
private fun BoxScope.PlacedOverlay(
    page: Int,
    rows: Rows,
    list: LazyListState,
    zoom: ZoomState,
    content: @Composable BoxScope.(Placement) -> Unit,
) {
    val placement = placementOf(rows, list, zoom, page) ?: return
    content(placement)
}

private fun sketchesForPage(sketch: Sketch?, added: List<Sketch>, page: Int): List<Sketch> {
    val active = sketch?.takeIf { it.page == page }
    var hasAdded = false
    for (item in added) {
        if (item.page == page) {
            hasAdded = true
            break
        }
    }
    if (active == null && !hasAdded) return emptyList()
    if (!hasAdded) return listOfNotNull(active)
    return buildList {
        for (item in added) if (item.page == page) add(item)
        if (active != null) add(active)
    }
}
