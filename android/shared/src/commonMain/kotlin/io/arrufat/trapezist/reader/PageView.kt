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
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.input.nestedscroll.nestedScroll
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
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.io.IOException

/** Material's comfortable reading width, and its expanded-layout breakpoint */
internal val ReadingWidth = 840.dp

private const val MaxSearchFromSelection = 100
private const val DoubleTapZoom = 2.5f

/** How long a text selection stays put before its table is looked for, in milliseconds */
private const val SelectionSettles = 150L
private val Whitespace = Regex("\\s+")
private val PageGap = 12.dp

/** How fast a fling must be to turn a page, rather than settle on the one mostly in view */
private val FlingToTurn = 400.dp

/**
 * The pages, scrolled, zoomed and drawn on, with what floats over them: the fast scroller (hidden
 * while annotating so it never collides with the right annotation toolbar), the selection and
 * active overlays. [over] draws above all of it, as the bars.
 */
@Composable
internal fun PageView(
    state: ReaderState,
    top: Dp,
    bottom: Dp,
    /** Paged, what the system bars take, for the pages to show whole between them */
    barsTop: Dp,
    barsBottom: Dp,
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
    val paged = zoom.paged
    val canPan by remember { derivedStateOf { zoom.canPan } }
    val canPanDown by remember(rows) { derivedStateOf { zoom.paged && zoom.canPanDown(rows.height(list.firstVisibleItemIndex, zoom.fitWidth)) } }
    val panDown = rememberScrollableState { zoom.panDownBy(it, rows.height(list.firstVisibleItemIndex, zoom.fitWidth)) }
    val pagedPan = remember(list, zoom) { PagedPan(list, zoom) }
    BoxWithConstraints(
        modifier
            .pinchToZoom(onPinch = { factor, from, to -> zoom.zoomBy(factor, from, to, list, rows) }, onEnd = zoom::settle)
            .wheelZoom { factor, at ->
                zoom.zoomBy(factor, at, at, list, rows)
                zoom.settle()
            }
            .drawing(
                Triple(document, rows, state.tool),
                enabled = state.annotating && state.placing == null,
                draws = { type -> state.draws(type == PointerType.Stylus) },
                onDrag = state::drawTo,
                onEnd = state::endDrawing,
                onCancel = state::cancelDrawing,
                onErase = { state.erasing.trySend(it) },
            )
            .scrollable(rememberScrollableState(zoom::panBy), Orientation.Horizontal, enabled = canPan && !paged)
            .scrollable(panDown, Orientation.Vertical, enabled = canPanDown)
            .nestedScroll(pagedPan)
            .pointerInput(rows) {
                detectTapGestures(
                    onTap = { at ->
                        focusManager.clearFocus()
                        state.tap(at)
                    },
                    onLongPress = state::selectWord,
                    onDoubleTap = { at ->
                        if (state.annotating && state.polygonDraft != null) {
                            state.finishPolygon()
                            return@detectTapGestures
                        }
                        scope.launch {
                            val target = if (zoom.zoom > 1.01f) 1f else DoubleTapZoom
                            animate(zoom.zoom, target, animationSpec = zoomSpec) { value, _ ->
                                zoom.zoomBy(value / zoom.zoom, at, at, list, rows)
                            }
                            zoom.settle()
                        }
                    },
                )
            },
    ) {
        val fitWidth = with(density) {
            if (paged) {
                val area = maxHeight - barsTop - barsBottom - PageGap * 2
                minOf(constraints.maxWidth - PageGap.roundToPx() * 2, (area.toPx() / rows.tallest).roundToInt())
            } else {
                val width = minOf(maxWidth - PageGap * 2, if (rows.isDual) ReadingWidth * 2 else ReadingWidth).roundToPx()
                if (state.fitsPage) minOf(width, ((maxHeight - top - bottom).toPx() / rows.tallest).roundToInt()) else width
            }
        }
        zoom.fitWidth = fitWidth
        zoom.margin = with(density) { PageGap.roundToPx() }
        zoom.viewport = constraints.maxWidth
        with(density) {
            zoom.areaTop = barsTop.roundToPx()
            zoom.area = constraints.maxHeight - zoom.areaTop - barsBottom.roundToPx()
        }
        val viewport = IntSize(constraints.maxWidth, constraints.maxHeight)
        val row: @Composable (Int, Modifier) -> Unit = { row, rowModifier ->
            val pages = rows.pages(row)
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
                            draft = state.draft?.takeIf { it.page == index },
                            showLinks = state.showLinks,
                            rotation = rows.rotation,
                        )
                    }
                },
                modifier = rowModifier,
            ) { measurables, constraints ->
                val placeables = measurables.mapIndexed { i, it -> it.measure(Constraints.fixedWidth(rows.width(pages.first + i, zoom))) }
                val height = if (paged) constraints.maxHeight else placeables.maxOf { it.height }
                val top = rows.top(row, zoom)
                layout(constraints.maxWidth, height) {
                    placeables.forEachIndexed { i, it -> it.place(rows.left(pages.first + i, zoom), top) }
                }
            }
        }
        if (paged) {
            val spec = MaterialTheme.motionScheme.defaultSpatialSpec<Float>()
            val threshold = with(density) { FlingToTurn.toPx() }
            val fling = remember(list, spec, threshold) { PageFling(list, spec, threshold) }
            LazyRow(
                state = list,
                flingBehavior = fling,
                reverseLayout = state.rightToLeft,
                horizontalArrangement = Arrangement.spacedBy(PageGap),
            ) {
                items(rows.rowCount, key = { rows.first(it) }) { index ->
                    row(index, Modifier.fillParentMaxSize().clipToBounds())
                }
            }
        } else {
            LazyColumn(
                state = list,
                contentPadding = PaddingValues(top = top, bottom = bottom),
                verticalArrangement = Arrangement.spacedBy(PageGap),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                items(rows.rowCount, key = { rows.first(it) }) { index ->
                    row(index, Modifier.fillMaxWidth())
                }
            }
        }

        // Hide FastScroller whenever annotating so it never collides with the right VerticalFloatingToolbar
        if (!paged && document.pageCount > 3 && !state.annotating) {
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

/** What floats over a page: selection, polygon draft, area selection, image hit, picked annot, signature, form field */
@Composable
private fun BoxScope.PageOverlays(state: ReaderState, clearTop: Dp) {
    val rows = state.rows
    val list = state.list
    val zoom = state.zoom
    val document = state.document
    val platform = state.platform
    val scope = state.scope

    state.polygonDraft?.let { poly ->
        PlacedOverlay(poly.page, rows, list, zoom) { placement ->
            PolygonOverlay(poly, placement, state.dark)
        }
    }

    state.areaSelection?.let { area ->
        val cx = (area.box[0] + area.box[2]) / 2f
        val cy = (area.box[1] + area.box[3]) / 2f
        PlacedOverlay(area.page, rows, list, zoom) { placement ->
            AreaSelectionOverlay(
                area = area,
                placement = placement,
                clearTop = clearTop,
                isPdf = document.isPdf,
                onCopyText = { state.copyAreaText(area) },
                onCopyImage = if (platform.copiesImages) ({ state.copyAreaImage(area) }) else null,
                onSaveImage = { state.saveAreaImage(area) },
                onRedact = { state.redactArea(area) },
                onCopyTable = if (area.hasTable) {
                    {
                        state.copyTableAt(area.page, cx, cy)
                        state.areaSelection = null
                    }
                } else {
                    null
                },
                onSaveTableCsv = if (area.hasTable) {
                    {
                        state.saveTableCsvAt(area.page, cx, cy)
                        state.areaSelection = null
                    }
                } else {
                    null
                },
                onDismiss = { state.areaSelection = null },
            )
        }
    }

    state.imageHit?.let { hit ->
        PlacedOverlay(hit.page, rows, list, zoom) { placement ->
            ImageActionOverlay(
                hit = hit,
                placement = placement,
                clearTop = clearTop,
                onCopyImage = if (platform.copiesImages) ({ state.copyEmbeddedImage(hit) }) else null,
                onSaveImage = { state.saveEmbeddedImage(hit) },
                onDismiss = { state.imageHit = null },
            )
        }
    }

    state.selection?.let { selected ->
        val midX = (selected.ax + selected.bx) / 2f
        val midY = (selected.ay + selected.by) / 2f
        // Looked for once the selection settles, not on every move of a handle or the marker
        val dragging = state.dragging
        val hasTable by produceState(false, document, selected.page, midX, midY, dragging) {
            if (dragging) return@produceState
            delay(SelectionSettles)
            value = if (document.isPdf) {
                try {
                    !document.tableAt(selected.page, midX, midY, csv = false).isNullOrBlank()
                } catch (_: IOException) {
                    false
                }
            } else {
                false
            }
        }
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
                onRedact = if (document.isPdf) {
                    {
                        state.redactSelection(selected)
                        state.selection = null
                    }
                } else {
                    null
                },
                onAddLink = if (document.isPdf) {
                    {
                        state.linkingSelection = selected
                        state.selection = null
                    }
                } else {
                    null
                },
                onCopyTable = if (hasTable) {
                    {
                        state.copyTableAt(selected.page, midX, midY)
                        state.selection = null
                    }
                } else {
                    null
                },
                onSaveTableCsv = if (hasTable) {
                    {
                        state.saveTableCsvAt(selected.page, midX, midY)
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
            if (state.annotating) {
                // While annotating, options live in AnnotateOptionsBar; draw a clean selection outline
                if (state.placing == null) SelectedAnnotOutline(chosen, placement)
            } else {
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
                    onCopy = {
                        state.copyAnnot(chosen.page, chosen.id)
                        state.picked = null
                    },
                    onCut = {
                        state.cutAnnot(chosen.page, chosen.id)
                        state.picked = null
                    },
                    onDelete = {
                        state.picked = null
                        state.delete(chosen.page, chosen.id)
                    },
                )
            }
        }
    }

    state.selectedField?.let { field ->
        if (state.annotating) {
            PlacedOverlay(field.page, rows, list, zoom) { placement ->
                SelectedAnnotOutline(field.annot.picked(field.page), placement)
            }
        }
    }

    state.placing?.let { put ->
        PlacedOverlay(put.page, rows, list, zoom) { placement ->
            SignaturePlacer(
                put,
                placement,
                state.dark,
                clearTop = clearTop,
                signatureInk = state.settings.signatureInk,
                onDone = {
                    state.endPlacing(true)
                    state.picked = null
                },
                onCancel = {
                    state.endPlacing(false)
                    state.picked = null
                },
                onDelete = if (put.id != 0) {
                    {
                        state.placing = null
                        state.picked = null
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
