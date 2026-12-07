@file:OptIn(ExperimentalComposeUiApi::class)

package io.arrufat.trapezist.reader

import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.core.Signature
import kotlinx.io.IOException
import io.arrufat.trapezist.resources.*
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.backhandler.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.rememberScrollableState
import androidx.compose.foundation.gestures.scrollable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalWindowInfo
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.Spreads
import kotlin.math.roundToInt
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Material's comfortable reading width, and its expanded-layout breakpoint */
private val WideBreakpoint = 840.dp

/** Room the floating toolbar takes, so the last page can scroll clear of it */
private val ToolbarRoom = 96.dp
private const val MaxSearchFromSelection = 100
private const val DoubleTapZoom = 2.5f

/** A note's icon's size in points, as the core makes it */
private const val NoteIcon = 20f
/** How long the pen rests before its strokes become a drawing, in milliseconds */
private const val PenRest = 1000L

/** How long a drawing just added stays over its page, until the page shows it */
private const val SketchFade = 600L
private val Whitespace = Regex("\\s+")

private class DrawSession(
    var resting: Job? = null,
    var strokeOn: Placement? = null,
    var marked: Pair<Offset, Offset>? = null,
)

/**
 * The pages edge to edge, a title at the top and a floating toolbar at the bottom; both slide away
 * scrolling down and come back scrolling up or on a tap
 */
@Composable
fun Reader(
    opened: Opened,
    settings: Settings,
    onUpdateSettings: ((Settings) -> Settings) -> Unit,
    onBack: () -> Unit,
    onOpen: () -> Unit,
    onSave: () -> Unit,
    onSaveCopy: () -> Unit,
    onMoved: (Position) -> Unit,
    onTextSize: (Float, Position) -> Unit,
    onSpreads: (Spreads) -> Unit,
    onOrganize: (page: Int) -> Unit,
    /**
     * The pages themselves changed, as an undo of organizing them: read them anew from there,
     * annotating on with the tool given
     */
    onPagesChanged: (Position, Tool?) -> Unit,
) {
    val document = opened.document
    var chrome by rememberSaveable { mutableStateOf(true) }
    // Null follows the system's theme
    var darkChoice by rememberSaveable { mutableStateOf<Boolean?>(null) }
    val dark = darkChoice ?: isSystemInDarkTheme()
    val density = LocalDensity.current
    val window = LocalWindowInfo.current.containerSize
    val wide = with(density) { window.width.toDp() } >= WideBreakpoint
    val portrait = remember(document) { Rows.mostlyPortrait(document.pageSizes) }
    val spreads = settings.spreads
    val dual = when (spreads) {
        Spreads.Auto -> portrait && window.width > window.height && wide
        Spreads.Single -> false
        Spreads.Pairs, Spreads.Cover -> true
    }
    val rows = remember(document, dual, spreads) { Rows(document.pageSizes, dual, coverAlone = spreads != Spreads.Pairs) }
    // Where reading is, as a page, so it's kept when the rows change
    var anchor by rememberSaveable(stateSaver = PositionSaver) { mutableStateOf(opened.start) }
    val list = remember { LazyListState(rows.rowOf(anchor.page)) }
    Remembering(list, rows, { anchor }, onAnchor = { anchor = it }, onMoved)
    val currentPage = remember(rows) { derivedStateOf { centerPage(list, rows) } }
    val zoom = rememberSaveable(saver = ZoomState.Saver) { ZoomState() }
    val canPan by remember { derivedStateOf { zoom.canPan } }
    val scope = rememberCoroutineScope()
    val zoomSpec = MaterialTheme.motionScheme.defaultSpatialSpec<Float>()
    var panel by rememberSaveable { mutableStateOf(false) }
    var tab by rememberSaveable { mutableStateOf(PanelTab.Contents) }
    var goTo by rememberSaveable { mutableStateOf(false) }
    var display by rememberSaveable { mutableStateOf(false) }
    val history = rememberSaveable(saver = HistorySaver) { mutableStateListOf() }
    // A link to something other than the web or mail, waiting to be confirmed
    var confirming by rememberSaveable { mutableStateOf<String?>(null) }
    val platform = LocalPlatform.current
    val noApp = stringResource(Res.string.no_app_for_link)
    val search = rememberSaveable(saver = SearchState.Saver) { SearchState() }
    var selection by remember { mutableStateOf<Selection?>(null) }
    // Where a handle is dragged to, the latest only
    val drags = remember { Channel<Pair<Boolean, Offset>>(Channel.CONFLATED) }
    var dragging by remember { mutableStateOf(false) }
    val haptics = LocalHapticFeedback.current
    val resumed = remember(opened) { opened.annotating.also { opened.annotating = null } }
    var annotating by rememberSaveable { mutableStateOf(resumed != null) }
    var tool by rememberSaveable { mutableStateOf(resumed ?: Tool.Marker) }
    var picked by remember { mutableStateOf<Picked?>(null) }
    var noting by remember { mutableStateOf<Noting?>(null) }
    var filling by remember { mutableStateOf<Listed?>(null) }
    var placing by remember { mutableStateOf<Placing?>(null) }
    var signing by rememberSaveable { mutableStateOf(false) }
    var signingPad by rememberSaveable { mutableStateOf(false) }
    val signatures = platform.signatures
    // Once a stylus has drawn, fingers only scroll and zoom: a resting palm draws nothing
    var stylusSeen by rememberSaveable { mutableStateOf(false) }
    // One edit at a time, so each sees the ids the last one left
    val editing = remember { Mutex() }
    val cantEdit = stringResource(Res.string.cant_edit)
    val edit: (suspend () -> Unit) -> Unit = { block ->
        scope.launch {
            try {
                editing.withLock { block() }
            } catch (e: IOException) {
                platform.notify(e.message ?: cantEdit)
            }
        }
    }
    val editPage: (Int, suspend () -> Unit) -> Unit = { page, block ->
        edit {
            block()
            opened.edits.apply(Changed(page))
        }
    }
    val currentSettings by rememberUpdatedState(settings)
    val delete: (Int, Int) -> Unit = { page, id -> editPage(page) { document.deleteAnnot(page, id) } }
    // Marks [selected] as the marker would; [pick] to show what it can become after
    val mark: (Selection, Boolean) -> Unit = { selected, pick ->
        val kind = currentSettings.markKind
        val color = currentSettings.markColor
        editPage(selected.page) {
            val id = document.addMarkup(selected.page, kind, selected.rects, color)
            if (pick) picked = Picked(selected.page, id, kind, color, 0f, selected.rects)
        }
    }
    // What's picked made another kind, color or width; the marker or pen then makes the same
    val restyle: (Markup?, Int, Float) -> Unit = { kind, color, width ->
        if (kind != null) {
            onUpdateSettings { it.copy(markKind = kind, markColor = color) }
        } else {
            onUpdateSettings { it.copy(penColor = color, penWidth = width) }
        }
        edit {
            val was = picked ?: return@edit
            val id = when {
                kind != null -> document.remark(was.page, was.id, kind, color)
                color != was.color || width != was.width -> {
                    document.restyle(was.page, was.id, color.takeIf { it != was.color }, if (width != was.width) width else 0f)
                    was.id
                }
                else -> return@edit
            }
            opened.edits.apply(Changed(was.page))
            picked = Picked(was.page, id, kind, color, width, was.rects)
        }
    }
    // Strokes since the pen last rested, and those added but not yet drawn by the page
    var sketch by remember { mutableStateOf<Sketch?>(null) }
    val added = remember { mutableStateListOf<Sketch>() }
    val drawSession = remember { DrawSession() }
    val addSketch: () -> Unit = {
        drawSession.resting?.cancel()
        val done = sketch?.takeUnless { it.isEmpty }
        sketch = null
        if (done != null) {
            added += done
            edit {
                try {
                    document.addInk(done.page, done.counts(), done.points(), done.width, done.color)
                    opened.edits.apply(Changed(done.page))
                } finally {
                    scope.launch {
                        delay(SketchFade)
                        added -= done
                    }
                }
            }
        }
    }
    val endPlacing: (Boolean) -> Unit = { keep ->
        val done = placing
        placing = null
        if (keep && done != null && (done.id == 0 || done.moved)) {
            editPage(done.page) {
                val (x0, y0, x1, y1) = done.box
                if (done.id == 0) {
                    document.addSignature(done.page, done.signature!!, x0, y0, x1 - x0, y1 - y0)
                } else {
                    document.reframe(done.page, done.id, done.from, done.box)
                }
            }
        }
    }
    val undoOrRedo: (Boolean) -> Unit = { redo ->
        picked = null
        placing = null
        selection = null
        val drawn = sketch
        if (!redo && drawn != null && !drawn.isEmpty) {
            drawn.removeLast()
            if (drawn.isEmpty) sketch = null
        } else {
            edit {
                val changed = if (redo) document.redo() else document.undo()
                opened.edits.apply(changed)
                if (changed.pages) onPagesChanged(positionOf(list, rows) ?: Position(), tool.takeIf { annotating })
            }
        }
    }
    // Keeps the drawing in progress and puts the signature being placed where it is
    val settle = {
        addSketch()
        endPlacing(true)
    }
    val organize: (() -> Unit)? = if (document.isPdf) {
        {
            settle()
            // Once what settling began is in the document: leaving would cancel it
            scope.launch {
                editing.withLock {}
                onOrganize(currentPage.value)
            }
        }
    } else {
        null
    }
    val stopAnnotating = {
        settle()
        annotating = false
        picked = null
    }
    // A kept signature in the middle of the page in view, a third of its width at most
    val placeSignature: (Signature) -> Unit = { signature ->
        scope.launch {
            val aspect = signatures?.let { aspectOf(it, signature) }?.takeIf { it > 0 } ?: return@launch
            val viewport = list.layoutInfo.viewportSize
            val center = pagePointAt(rows, list, zoom, Offset(viewport.width / 2f, viewport.height / 2f))
            val on = center?.page ?: currentPage.value
            val size = document.pageSizes[on]
            val width = minOf(size.width / 3, size.height / 6 * aspect)
            val height = width / aspect
            val x = ((center?.x ?: (size.width / 2)) - width / 2).coerceIn(0f, size.width - width)
            val y = ((center?.y ?: (size.height / 2)) - height / 2).coerceIn(0f, size.height - height)
            endPlacing(true)
            placing = Placing(on, 0, signature, floatArrayOf(x, y, x + width, y + height), aspect, size)
        }
    }
    val marking = remember { Channel<Pair<Offset, Offset>>(Channel.CONFLATED) }
    val erasing = remember { Channel<Offset>(Channel.UNLIMITED) }
    LaunchedEffect(document, rows) {
        marking.receiveAsFlow().collectLatest { (from, to) -> selection = markedText(document, rows, list, zoom, from, to) }
    }
    LaunchedEffect(document, rows) {
        erasing.receiveAsFlow().collect { at ->
            editing.withLock {
                val hit = annotAt(document, rows, list, zoom, at, density.density)?.takeIf { it.annot.type == Annot.INK } ?: return@withLock
                try {
                    document.deleteAnnot(hit.page, hit.annot.id)
                    opened.edits.apply(Changed(hit.page))
                } catch (e: IOException) {
                    platform.notify(e.message ?: cantEdit)
                }
            }
        }
    }
    LaunchedEffect(document) {
        drags.receiveAsFlow().collectLatest { (end, to) ->
            val was = selection ?: return@collectLatest
            val moved = if (end) {
                document.select(was.page, was.ax, was.ay, to.x, to.y)
            } else {
                document.select(was.page, to.x, to.y, was.bx, was.by)
            }
            if (!moved.isEmpty && selection != null) {
                if (moved.rects.size != was.rects.size || moved.rects.first() != was.rects.first() || moved.rects.last() != was.rects.last()) {
                    haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                }
                selection = moved
            }
        }
    }
    val focusManager = LocalFocusManager.current
    val outline by produceState<List<OutlineItem>?>(null, document) { value = document.outline() }
    val labels by produceState<List<String?>?>(null, document) { value = document.pageLabels() }
    val hideOnScroll = remember {
        object : NestedScrollConnection {
            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (consumed.y < -4f) chrome = false else if (consumed.y > 4f) chrome = true
                return Offset.Zero
            }
        }
    }

    val bars = WindowInsets.statusBars.asPaddingValues()
    val navBottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()
    // The keyboard while searching, else the navigation bar
    val bottomInset = maxOf(navBottom, WindowInsets.ime.asPaddingValues().calculateBottomPadding())
    val clearTop = bars.calculateTopPadding() + 64.dp
    val listBottom = navBottom + ToolbarRoom
    val clearBottom = bottomInset + ToolbarRoom
    val showMatch: (SearchMatch) -> Unit = { match ->
        scope.launch {
            with(density) { reveal(list, zoom, rows, match, clearTop.roundToPx(), clearBottom.roundToPx()) }
        }
    }
    val showFirst by rememberUpdatedState(showMatch)
    // Typing pauses before each search; the page being read is searched first
    LaunchedEffect(search.active, search.query, search.options) {
        search.reset()
        if (!search.active || search.query.isBlank()) return@LaunchedEffect
        delay(300)
        search.scan(document, currentPage.value) { showFirst(it) }
    }

    val shownTab = if (tab == PanelTab.Results && !search.active) PanelTab.Contents else tab
    val onResult: (Int) -> Unit = { i -> search.select(i)?.let(showMatch) }
    // Every jump can be gone back from
    val jump: Jump = { target, y ->
        positionOf(list, rows)?.let {
            history += it
            if (history.size > HistoryDepth) history.removeAt(0)
        }
        scope.launch {
            list.scrollToItem(rows.rowOf(target), (y * rows.scale(target, zoom)).roundToInt())
        }
    }
    val back = {
        val to = history.removeLastOrNull()
        if (to != null) {
            scope.launch {
                val row = rows.rowOf(to.page)
                list.scrollToItem(row, (to.offset * rows.height(row, zoom.pageWidth)).roundToInt())
            }
        }
    }
    val onAnnot: (Listed) -> Unit = { listed ->
        // Clear of the title above it
        jump(listed.page, maxOf(0f, listed.annot.y0 - 72f))
        if (listed.annot.type == Annot.NOTE) noting = listed.annot.noting(listed.page)
    }

    suspend fun handleTap(at: Offset) {
        val point = pagePointAt(rows, list, zoom, at)
        if (point == null) {
            chrome = !chrome
            return
        }
        val annots = if (document.isPdf) document.annots(point.page) else emptyList()
        // A form field first, then the note tool, a link, an annotation, else the chrome comes and
        // goes
        val field = if (document.isPdf) fieldAt(annots, point) else null
        if (field != null) {
            if (field.annot.widget == Annot.WIDGET_TEXT) {
                revealField(list, rows, zoom, field)
                filling = field
            } else {
                edit {
                    document.toggle(field.page, field.annot.id)
                    // Radio groups can span multiple pages
                    val changed = Changed(field.page.takeIf { field.annot.widget == Annot.WIDGET_CHECKBOX })
                    opened.edits.apply(changed)
                }
            }
            return
        }
        if (annotating && tool == Tool.Note) {
            val hit = annotAt(annots, point, density.density)?.takeIf { it.annot.type == Annot.NOTE }
            // A note opened, else a new one centered where it's tapped
            noting = hit?.annot?.noting(hit.page)
                ?: Noting(point.page, 0, "", point.x - NoteIcon / 2, point.y - NoteIcon / 2)
            return
        }
        val link = linkAt(document, point)
        if (link != null) {
            val uri = link.uri
            when {
                uri == null -> jump(link.page, link.y)
                isSafe(uri) -> openUri(platform, uri, noApp)
                else -> confirming = uri
            }
            return
        }
        val hit = if (document.isPdf) annotAt(annots, point, density.density) else null
        when {
            hit == null -> chrome = !chrome
            hit.annot.type == Annot.NOTE -> noting = hit.annot.noting(hit.page)
            hit.annot.type == Annot.STAMP -> hit.annot.let {
                placing = Placing(hit.page, it.id, null, it.rect, (it.x1 - it.x0) / (it.y1 - it.y0), document.pageSizes[hit.page])
            }
            else -> picked = hit.annot.picked(hit.page)
        }
    }

    BackHandler(enabled = history.isNotEmpty()) { back() }
    // Before going back: a selection clears, then a search closes, then annotating ends
    BackHandler(enabled = annotating) { stopAnnotating() }
    BackHandler(enabled = search.active) { search.close() }
    BackHandler(enabled = picked != null) { picked = null }
    BackHandler(enabled = placing != null) { endPlacing(false) }
    BackHandler(enabled = selection != null) { selection = null }

    Row(Modifier.fillMaxSize()) {
        AnimatedVisibility(
            visible = wide && panel,
            enter = expandHorizontally(MaterialTheme.motionScheme.defaultSpatialSpec()) + fadeIn(),
            exit = shrinkHorizontally(MaterialTheme.motionScheme.fastSpatialSpec()) + fadeOut(),
        ) {
            PanelPane(
                PanelContent(outline, labels, currentPage.value, document.pageSizes, opened.thumbnails, opened.edits, dark, search.takeIf { it.active }, document::annots.takeIf { document.isPdf }, organize),
                shownTab,
                onTab = { tab = it },
                onJump = jump,
                onResult = onResult,
                onAnnot = onAnnot,
                onClose = { panel = false },
            )
        }
        BoxWithConstraints(
            Modifier
                .weight(1f)
                .fillMaxHeight()
                .nestedScroll(hideOnScroll)
                .pinchToZoom(onPinch = { factor, from, to -> zoom.zoomBy(factor, from, to, list) }, onEnd = zoom::settle)
                .drawing(
                    document to rows,
                    enabled = annotating && placing == null,
                    draws = { type ->
                        if (type == PointerType.Stylus) stylusSeen = true
                        (tool == Tool.Marker || tool == Tool.Pen) && (type == PointerType.Stylus || !stylusSeen)
                    },
                    onDrag = { from, to ->
                        if (tool == Tool.Pen) {
                            var on = drawSession.strokeOn
                            if (on == null) {
                                val start = pagePointAt(rows, list, zoom, from) ?: return@drawing
                                val penColor = currentSettings.penColor
                                val penWidth = currentSettings.penWidth
                                val was = sketch
                                if (was != null && (was.page != start.page || was.color != penColor || was.width != penWidth)) addSketch()
                                drawSession.resting?.cancel()
                                on = placementOf(rows, list, zoom, start.page) ?: return@drawing
                                drawSession.strokeOn = on
                                val active = sketch ?: Sketch(start.page, penColor, penWidth).also { sketch = it }
                                active.stroke += on.toPoints(from)
                            }
                            sketch?.stroke?.add(on.toPoints(to))
                        } else {
                            drawSession.marked = from to to
                            marking.trySend(from to to)
                        }
                    },
                    onEnd = {
                        if (tool == Tool.Pen) {
                            drawSession.strokeOn = null
                            sketch?.lift()
                            drawSession.resting = scope.launch {
                                delay(PenRest)
                                addSketch()
                            }
                            return@drawing
                        }
                        val (from, to) = drawSession.marked ?: return@drawing
                        drawSession.marked = null
                        scope.launch {
                            val selected = markedText(document, rows, list, zoom, from, to)
                            selection = null
                            if (selected != null) mark(selected, false)
                        }
                    },
                    onCancel = {
                        drawSession.strokeOn = null
                        sketch?.let {
                            it.stroke.clear()
                            if (it.isEmpty) sketch = null
                        }
                        drawSession.marked = null
                        selection = null
                    },
                    onErase = { erasing.trySend(it) },
                )
                .scrollable(rememberScrollableState(zoom::panBy), Orientation.Horizontal, enabled = canPan)
                .pointerInput(rows) {
                    detectTapGestures(
                        onTap = { at ->
                            focusManager.clearFocus()
                            // A field being filled is done, losing focus, and a signature is put
                            // where it was moved
                            if (selection != null || picked != null || filling != null || placing != null) {
                                selection = null
                                picked = null
                                endPlacing(true)
                                return@detectTapGestures
                            }
                            scope.launch { handleTap(at) }
                        },
                        onLongPress = { at ->
                            scope.launch {
                                val point = pagePointAt(rows, list, zoom, at) ?: return@launch
                                val word = document.selectWord(point.page, point.x, point.y)
                                if (word != null && !word.isEmpty) {
                                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                    selection = word
                                }
                            }
                        },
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
            val margin = 12.dp
            // Fitting the width, but a comfortable reading width on tablets and in landscape
            val fitWidth = with(density) { minOf(maxWidth - margin * 2, if (rows.isDual) WideBreakpoint * 2 else WideBreakpoint).roundToPx() }
            zoom.fitWidth = fitWidth
            zoom.margin = with(density) { margin.roundToPx() }
            zoom.viewport = constraints.maxWidth
            val viewport = IntSize(constraints.maxWidth, constraints.maxHeight)
            LazyColumn(
                state = list,
                contentPadding = PaddingValues(top = clearTop, bottom = listBottom),
                verticalArrangement = Arrangement.spacedBy(margin),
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
                                    opened,
                                    index,
                                    rows.widthIn(index, fitWidth),
                                    zoom.settled,
                                    dark,
                                    viewport,
                                    matches = search.byPage[index],
                                    current = search.currentMatch?.takeIf { it.page == index },
                                    selected = selection?.takeIf { it.page == index }?.rects,
                                    sketches = sketchesForPage(sketch, added, index),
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
                    ScrollMap(rows, (fitWidth * zoom.settled).roundToInt(), with(density) { margin.roundToPx() })
                }
                FastScroller(
                    list,
                    map,
                    top = clearTop,
                    bottom = listBottom,
                    describe = { row -> describe(rows.first(row), labels, outline) },
                )
            }

            selection?.let { selected ->
                // What's done with the text ends the selection
                val withText: (suspend (String) -> Unit) -> () -> Unit = { use ->
                    {
                        scope.launch {
                            document.text(selected)?.let { use(it) }
                            selection = null
                        }
                    }
                }
                PlacedOverlay(selected.page, rows, list, zoom) { placement ->
                    SelectionOverlay(
                        selected,
                        placement,
                        clearTop = clearTop,
                        dragging = dragging,
                        onDrag = { end, to -> drags.trySend(end to to) },
                        onDragging = { dragging = it },
                        onHighlight = if (document.isPdf) {
                            {
                                mark(selected, true)
                                selection = null
                            }
                        } else {
                            null
                        },
                        onCopy = withText { platform.copyText(document.name, it) },
                        onShare = withText { platform.shareText(it) },
                        onSelectPage = { scope.launch { selection = document.selectPage(selected.page).takeUnless { it.isEmpty } ?: selected } },
                        onSearch = withText {
                            search.query = it.replace(Whitespace, " ").trim().take(MaxSearchFromSelection)
                            search.active = true
                        },
                    )
                }
            }

            picked?.let { chosen ->
                PlacedOverlay(chosen.page, rows, list, zoom) { placement ->
                    MarkupPicker(
                        chosen,
                        placement,
                        clearTop = clearTop,
                        onKind = { restyle(it, chosen.color, chosen.width) },
                        onWidth = { restyle(null, chosen.color, it) },
                        onColor = { restyle(chosen.kind, it, chosen.width) },
                        onComment = {
                            picked = null
                            noting = Noting(chosen.page, chosen.id, chosen.comment, isNote = false)
                        },
                        onDelete = {
                            picked = null
                            delete(chosen.page, chosen.id)
                        },
                    )
                }
            }

            placing?.let { put ->
                PlacedOverlay(put.page, rows, list, zoom) { placement ->
                    SignaturePlacer(
                        put,
                        placement,
                        dark,
                        clearTop = clearTop,
                        onDone = { endPlacing(true) },
                        onCancel = { endPlacing(false) },
                        onDelete = if (put.id != 0) {
                            {
                                placing = null
                                delete(put.page, put.id)
                            }
                        } else {
                            null
                        },
                    )
                }
            }

            filling?.let { field ->
                PlacedOverlay(field.page, rows, list, zoom) { placement ->
                    FieldEditor(field, placement, dark) { text ->
                        // Once, though both the keyboard's Done and losing focus end it
                        if (filling === field) {
                            filling = null
                            if (text != field.annot.contents.orEmpty()) {
                                editPage(field.page) { document.fill(field.page, field.annot.id, text) }
                            }
                        }
                    }
                }
            }

            noting?.let { note ->
                NoteSheet(
                    note,
                    onSave = { text ->
                        noting = null
                        editPage(note.page) {
                            if (note.id == 0) {
                                document.addNote(note.page, note.x, note.y, NoteColor, text)
                            } else {
                                document.setContents(note.page, note.id, text)
                            }
                        }
                    },
                    onDelete = {
                        noting = null
                        delete(note.page, note.id)
                    },
                    onDismiss = { noting = null },
                )
            }

            StatusBarScrim(bars.calculateTopPadding())

            val chromeVisible = chrome || search.active || annotating
            val backPillBottom by animateDpAsState(
                bottomInset + FloatingToolbarDefaults.ScreenOffset + if (chromeVisible) 80.dp else 0.dp,
                MaterialTheme.motionScheme.defaultSpatialSpec(),
                label = "backPillBottom",
            )
            BackPill(
                label = history.lastOrNull()?.let { labels?.getOrNull(it.page) ?: stringResource(Res.string.page_short, it.page + 1) },
                bottom = backPillBottom,
                onBack = back,
                onForget = { history.clear() },
            )

            val toolbarModifier = Modifier.padding(bottom = bottomInset + FloatingToolbarDefaults.ScreenOffset)
            val motion = MaterialTheme.motionScheme
            val chromeMode = when {
                search.active -> 1
                annotating -> 2
                else -> 0
            }
            Chrome(
                // Kept in view while searching or annotating
                chromeVisible,
                title = {
                    AnimatedContent(
                        targetState = chromeMode,
                        transitionSpec = { fadeIn(motion.fastEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) },
                        contentAlignment = Alignment.TopCenter,
                        label = "topChrome",
                    ) { activeMode ->
                        when (activeMode) {
                            1 -> SearchTopBar(search, document.pageCount, onSubmit = { focusManager.clearFocus() })
                            2 -> AnnotateTopBar(
                                tool = tool,
                                settings = settings,
                                edits = opened.edits,
                                canUndo = opened.edits.canUndo || sketch?.isEmpty == false,
                                canRedo = opened.edits.canRedo && sketch == null,
                                onUndo = { undoOrRedo(false) },
                                onRedo = { undoOrRedo(true) },
                                onSave = onSave,
                            )
                            else -> ReaderTopBar(document.name, opened.edits, onBack, onSave)
                        }
                    }
                },
            ) {
                AnimatedContent(
                    targetState = chromeMode,
                    transitionSpec = { fadeIn(motion.fastEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) },
                    contentAlignment = Alignment.BottomCenter,
                    label = "bottomChrome",
                ) { activeMode ->
                    when (activeMode) {
                        1 -> SearchToolbar(
                            search,
                            results = panel && shownTab == PanelTab.Results,
                            onPrevious = { search.step(-1)?.let(showMatch) },
                            onNext = { search.step(1)?.let(showMatch) },
                            onResultsChange = {
                                if (it) tab = PanelTab.Results
                                panel = it
                            },
                            modifier = toolbarModifier,
                        )
                        2 -> AnnotateToolbar(
                            tool = tool,
                            onTool = {
                                settle()
                                tool = it
                            },
                            settings = settings,
                            onUpdateSettings = onUpdateSettings,
                            onSign = {
                                settle()
                                signing = true
                            }.takeIf { signatures != null },
                            onDone = stopAnnotating,
                            modifier = toolbarModifier,
                        )
                        else -> {
                            val page = currentPage.value
                            Toolbar(
                                page = page,
                                label = labels?.getOrNull(page),
                                pageCount = document.pageCount,
                                panel = panel,
                                onPanelChange = { panel = it },
                                onCounter = { goTo = true },
                                onSearch = { search.active = true },
                                onDisplay = { display = true },
                                onSaveCopy = if (document.isPdf) onSaveCopy else null,
                                onOrganize = organize,
                                onOpen = onOpen,
                                onAnnotate = if (document.isPdf) ({ annotating = true }) else null,
                                modifier = toolbarModifier,
                            )
                        }
                    }
                }
            }
        }
    }
    if (signing && signatures != null) {
        SignatureSheet(
            signatures,
            onPick = {
                signing = false
                placeSignature(it)
            },
            onDraw = {
                signing = false
                signingPad = true
            },
            onDismiss = { signing = false },
        )
    }
    if (signingPad && signatures != null) {
        val cantSave = stringResource(Res.string.cant_save_signature)
        SignaturePad(
            onSave = { picture ->
                signingPad = false
                scope.launch {
                    val signature = signatures.save(picture)
                    if (signature != null) placeSignature(signature) else platform.notify(cantSave)
                }
            },
            onDismiss = { signingPad = false },
        )
    }
    if (!wide && panel) {
        PanelSheet(
            PanelContent(outline, labels, currentPage.value, document.pageSizes, opened.thumbnails, opened.edits, dark, search.takeIf { it.active }, document::annots.takeIf { document.isPdf }, organize),
            shownTab,
            onTab = { tab = it },
            onJump = jump,
            onResult = onResult,
            onAnnot = onAnnot,
            onClose = { panel = false },
        )
    }
    confirming?.let { uri ->
        ConfirmLink(
            uri,
            onOpen = {
                confirming = null
                openUri(platform, uri, noApp)
            },
            onDismiss = { confirming = null },
        )
    }
    if (display) {
        DisplaySheet(
            dark = dark,
            onDarkChange = { darkChoice = it },
            spreads = spreads,
            onSpreads = onSpreads,
            textSize = if (document.isReflowable) settings.textSize else null,
            onTextSize = if (document.isReflowable) {
                { size ->
                    display = false
                    onTextSize(size, positionOf(list, rows) ?: Position())
                }
            } else {
                null
            },
            onDismiss = { display = false },
        )
    }
    if (goTo) {
        GoToPage(
            document.pageCount,
            labels,
            onGo = {
                goTo = false
                jump(it, 0f)
            },
            onDismiss = { goTo = false },
        )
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
