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

/** Maximum comfortable single-page reading width and expanded-layout breakpoint. */
internal val ReadingWidth = 840.dp

private const val MaxSearchFromSelection = 100
private const val DoubleTapZoom = 2.5f
private const val SelectionSettles = 150L
private val Whitespace = Regex("\\s+")
private val PageGap = 12.dp
private val FlingToTurn = 400.dp

/**
 * Scrollable or paged document viewport with pinch/wheel zoom, annotation drawing, fast scroller,
 * page overlays, and top-level chrome passed via [over].
 */
@Composable
internal fun PageView(
    session: ReaderSession,
    top: Dp,
    bottom: Dp,
    barsTop: Dp,
    barsBottom: Dp,
    modifier: Modifier = Modifier,
    over: @Composable BoxScope.() -> Unit,
) {
    val nav = session.nav
    val annotations = session.annotations
    val rows = nav.rows
    val list = nav.list
    val zoom = nav.zoom
    val document = session.document
    val density = LocalDensity.current
    val focusManager = LocalFocusManager.current
    val scope = session.scope
    val zoomSpec = MaterialTheme.motionScheme.defaultSpatialSpec<Float>()
    val paged = nav.paged
    val canPan by remember(zoom) { derivedStateOf { zoom.canPan } }
    val canPanDown by remember(rows) { derivedStateOf { nav.paged && zoom.canPanDown(rows.height(list.firstVisibleItemIndex, zoom.fitWidth)) } }
    val panDown = rememberScrollableState { zoom.panDownBy(it, nav.rows.height(list.firstVisibleItemIndex, zoom.fitWidth)) }
    val pagedPan = remember(list, zoom) { PagedPan(list, zoom) }
    BoxWithConstraints(
        modifier
            .pinchToZoom(onPinch = { factor, from, to -> zoom.zoomBy(factor, from, to, list, nav.rows) }, onEnd = zoom::settle)
            .wheelZoom { factor, at ->
                zoom.zoomBy(factor, at, at, list, nav.rows)
                zoom.settle()
            }
            .drawing(
                Triple(document, rows, annotations.tool),
                enabled = annotations.annotating && annotations.placing == null,
                draws = { type -> annotations.draws(type == PointerType.Stylus) },
                onDrag = annotations::drawTo,
                onEnd = annotations::endDrawing,
                onCancel = annotations::cancelDrawing,
                onErase = { annotations.erasing.trySend(it) },
            )
            .scrollable(rememberScrollableState(zoom::panBy), Orientation.Horizontal, enabled = canPan && !paged)
            .scrollable(panDown, Orientation.Vertical, enabled = canPanDown)
            .nestedScroll(pagedPan)
            .pointerInput(rows) {
                detectTapGestures(
                    onTap = { at ->
                        focusManager.clearFocus()
                        session.tap(at)
                    },
                    onLongPress = annotations::selectWord,
                    onDoubleTap = { at ->
                        if (annotations.annotating && annotations.polygonDraft != null) {
                            annotations.finishPolygon()
                            return@detectTapGestures
                        }
                        scope.launch {
                            val target = if (zoom.zoom > 1.01f) 1f else DoubleTapZoom
                            animate(zoom.zoom, target, animationSpec = zoomSpec) { value, _ ->
                                zoom.zoomBy(value / zoom.zoom, at, at, list, nav.rows)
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
                if (nav.fitsPage) minOf(width, ((maxHeight - top - bottom).toPx() / rows.tallest).roundToInt()) else width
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
                            session.opened,
                            index,
                            rows.widthIn(index, fitWidth),
                            zoom.settled,
                            session.dark,
                            viewport,
                            matches = session.search.byPage[index],
                            current = session.search.currentMatch?.takeIf { it.page == index },
                            selected = annotations.selection?.takeIf { it.page == index }?.rects,
                            sketches = sketchesForPage(annotations.sketch, annotations.added, index),
                            draft = annotations.draft?.takeIf { it.page == index },
                            showLinks = session.showLinks,
                            rotation = rows.rotation,
                        )
                    }
                },
                modifier = rowModifier,
            ) { measurables, constraints ->
                val placeables = measurables.mapIndexed { i, it -> it.measure(Constraints.fixedWidth(rows.width(pages.first + i, zoom))) }
                val height = if (paged) constraints.maxHeight else placeables.maxOf { it.height }
                val rowTop = rows.top(row, zoom)
                layout(constraints.maxWidth, height) {
                    placeables.forEachIndexed { i, it -> it.place(rows.left(pages.first + i, zoom), rowTop) }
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
                reverseLayout = nav.rightToLeft,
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

        // Hidden while annotating to avoid colliding with the right annotation toolbar.
        if (!paged && document.pageCount > 3 && !annotations.annotating) {
            val map = remember(fitWidth, zoom.settled, rows) {
                ScrollMap(rows, (fitWidth * zoom.settled).roundToInt(), with(density) { PageGap.roundToPx() })
            }
            FastScroller(
                list,
                map,
                top = top,
                bottom = bottom,
                describe = { rowIndex -> describe(rows.first(rowIndex), session.labels, session.outline) },
            )
        }

        PageOverlays(session, clearTop = top)
        over()
    }
}

@Composable
private fun BoxScope.PageOverlays(session: ReaderSession, clearTop: Dp) {
    val nav = session.nav
    val annotations = session.annotations
    val editor = session.editor
    val rows = nav.rows
    val list = nav.list
    val zoom = nav.zoom
    val document = session.document
    val platform = session.platform
    val scope = session.scope

    annotations.polygonDraft?.let { poly ->
        PlacedOverlay(poly.page, rows, list, zoom) { placement ->
            PolygonOverlay(poly, placement, session.dark)
        }
    }

    annotations.areaSelection?.let { area ->
        val cx = (area.box[0] + area.box[2]) / 2f
        val cy = (area.box[1] + area.box[3]) / 2f
        PlacedOverlay(area.page, rows, list, zoom) { placement ->
            AreaSelectionOverlay(
                area = area,
                placement = placement,
                clearTop = clearTop,
                isPdf = document.isPdf,
                onCopyText = { annotations.copyAreaText(area) },
                onCopyImage = if (platform.copiesImages) ({ annotations.copyAreaImage(area) }) else null,
                onSaveImage = { annotations.saveAreaImage(area) },
                onRedact = { annotations.redactArea(area) },
                onCopyTable = if (area.hasTable) {
                    {
                        editor.copyTableAt(area.page, cx, cy)
                        annotations.areaSelection = null
                    }
                } else {
                    null
                },
                onSaveTableCsv = if (area.hasTable) {
                    {
                        editor.saveTableCsvAt(area.page, cx, cy)
                        annotations.areaSelection = null
                    }
                } else {
                    null
                },
                onDismiss = { annotations.areaSelection = null },
            )
        }
    }

    annotations.imageHit?.let { hit ->
        PlacedOverlay(hit.page, rows, list, zoom) { placement ->
            ImageActionOverlay(
                hit = hit,
                placement = placement,
                clearTop = clearTop,
                onCopyImage = if (platform.copiesImages) ({ annotations.copyEmbeddedImage(hit) }) else null,
                onSaveImage = { annotations.saveEmbeddedImage(hit) },
                onDismiss = { annotations.imageHit = null },
            )
        }
    }

    annotations.selection?.let { selected ->
        val midX = (selected.ax + selected.bx) / 2f
        val midY = (selected.ay + selected.by) / 2f
        val dragging = annotations.dragging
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
        val withText: (suspend (String) -> Unit) -> () -> Unit = { use ->
            {
                scope.launch {
                    document.text(selected)?.let { use(it) }
                    annotations.selection = null
                }
            }
        }
        PlacedOverlay(selected.page, rows, list, zoom) { placement ->
            SelectionOverlay(
                selected,
                placement,
                clearTop = clearTop,
                dragging = annotations.dragging,
                onDrag = { end, to -> annotations.drags.trySend(end to to) },
                onDragging = { annotations.dragging = it },
                onHighlight = if (document.isPdf) {
                    {
                        annotations.mark(selected, true)
                        annotations.selection = null
                    }
                } else {
                    null
                },
                onRedact = if (document.isPdf) {
                    {
                        annotations.redactSelection(selected)
                        annotations.selection = null
                    }
                } else {
                    null
                },
                onAddLink = if (document.isPdf) {
                    {
                        session.modal = ReaderModal.AddLink(selected)
                        annotations.selection = null
                    }
                } else {
                    null
                },
                onCopyTable = if (hasTable) {
                    {
                        editor.copyTableAt(selected.page, midX, midY)
                        annotations.selection = null
                    }
                } else {
                    null
                },
                onSaveTableCsv = if (hasTable) {
                    {
                        editor.saveTableCsvAt(selected.page, midX, midY)
                        annotations.selection = null
                    }
                } else {
                    null
                },
                onCopy = withText { platform.copyText(document.name, it) },
                onShare = withText { platform.shareText(it) },
                onSelectPage = { scope.launch { annotations.selection = document.selectPage(selected.page).takeUnless { it.isEmpty } ?: selected } },
                onSearch = withText {
                    session.search.query = it.replace(Whitespace, " ").trim().take(MaxSearchFromSelection)
                    session.search.active = true
                },
            )
        }
    }

    annotations.picked?.let { chosen ->
        PlacedOverlay(chosen.page, rows, list, zoom) { placement ->
            if (annotations.annotating) {
                if (annotations.placing == null) SelectedAnnotOutline(chosen, placement)
            } else {
                MarkupPicker(
                    chosen,
                    placement,
                    clearTop = clearTop,
                    onKind = { annotations.restyle(it, chosen.color, chosen.width) },
                    onWidth = { annotations.restyle(null, chosen.color, it) },
                    onColor = { annotations.restyle(chosen.kind, it, chosen.width) },
                    onComment = {
                        annotations.picked = null
                        session.modal = ReaderModal.Note(Noting(chosen.page, chosen.id, chosen.comment, isNote = false))
                    },
                    onCopy = {
                        annotations.copyAnnot(chosen.page, chosen.id)
                        annotations.picked = null
                    },
                    onCut = {
                        annotations.cutAnnot(chosen.page, chosen.id)
                        annotations.picked = null
                    },
                    onDelete = {
                        annotations.picked = null
                        editor.deleteAnnot(chosen.page, chosen.id)
                    },
                )
            }
        }
    }

    annotations.selectedField?.let { field ->
        if (annotations.annotating) {
            PlacedOverlay(field.page, rows, list, zoom) { placement ->
                SelectedAnnotOutline(field.annot.picked(field.page), placement)
            }
        }
    }

    annotations.placing?.let { put ->
        PlacedOverlay(put.page, rows, list, zoom) { placement ->
            SignaturePlacer(
                put,
                placement,
                session.dark,
                clearTop = clearTop,
                signatureInk = session.settings.signatureInk,
                onDone = {
                    annotations.endPlacing(true)
                    annotations.picked = null
                },
                onCancel = {
                    annotations.endPlacing(false)
                    annotations.picked = null
                },
                onDelete = if (put.id != 0) {
                    {
                        annotations.placing = null
                        annotations.picked = null
                        editor.deleteAnnot(put.page, put.id)
                    }
                } else {
                    null
                },
            )
        }
    }

    annotations.filling?.let { field ->
        PlacedOverlay(field.page, rows, list, zoom) { placement ->
            FieldEditor(field, placement, session.dark) { text ->
                // Guard against both IME Done and focus loss firing for the same session.
                if (annotations.filling === field) {
                    annotations.filling = null
                    if (text != field.annot.contents.orEmpty()) {
                        editor.editPage(field.page) { document.fill(field.page, field.annot.id, text) }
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
