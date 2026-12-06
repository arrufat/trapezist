package io.arrufat.trapezist.reader

import android.widget.Toast
import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.animate
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.Orientation
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.rememberScrollableState
import androidx.compose.foundation.gestures.scrollable
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.FloatingToolbarDefaults.VibrantFloatingActionButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.PointerType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Signatures
import java.io.File
import java.io.IOException
import kotlin.math.roundToInt
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** The widest a page is drawn, Material's limit for comfortable reading */
internal val MaxPageWidth = 840.dp

/** Room the floating toolbar takes at the bottom, so the last page can scroll clear of it */
private val ToolbarRoom = 96.dp

/** The most of a selection a search looks for */
private const val MaxSearchFromSelection = 100

/** Where a double tap zooms in to */
private const val DoubleTapZoom = 2.5f

/** A note's icon's size, in points, as the core makes it */
private const val NoteIcon = 20f

/** How long the pen rests before its strokes become a drawing, in milliseconds */
private const val PenRest = 1000L

/** How long a drawing just added stays drawn over its page, until the page shows it */
private const val SketchFade = 600L

/**
 * The pages, edge to edge, with a title at the top and a floating toolbar at the bottom.
 * Both slide away while scrolling down and come back scrolling up or on a tap.
 */
@Composable
fun Reader(
    opened: Opened,
    onOpen: () -> Unit,
    onSave: () -> Unit,
    onSaveCopy: () -> Unit,
    onMoved: (Position) -> Unit,
    textSize: Float,
    onTextSize: (Float, Position) -> Unit,
    spreads: Spreads,
    onSpreads: (Spreads) -> Unit,
) {
    val document = opened.document
    var chrome by rememberSaveable { mutableStateOf(true) }
    // Null follows the system's theme
    var darkChoice by rememberSaveable { mutableStateOf<Boolean?>(null) }
    val dark = darkChoice ?: isSystemInDarkTheme()
    // Two pages to a row in landscape on a wide screen, or as chosen
    val window = LocalWindowInfo.current.containerSize
    val portrait = remember(document) { Rows.mostlyPortrait(document.pageSizes) }
    val dual = when (spreads) {
        Spreads.Auto -> portrait && window.width > window.height && with(LocalDensity.current) { window.width.toDp() } >= 840.dp
        Spreads.Single -> false
        Spreads.Pairs, Spreads.Cover -> true
    }
    val rows = remember(document, dual, spreads) { Rows(document.pageSizes, dual, coverAlone = spreads != Spreads.Pairs) }
    // Where reading is, as a page, so it's kept when the rows, the list's items, change
    var anchor by rememberSaveable(stateSaver = PositionSaver) { mutableStateOf(opened.start) }
    val list = remember { LazyListState(rows.rowOf(anchor.page)) }
    Remembering(list, rows, anchor, onAnchor = { anchor = it }, onMoved)
    val page by remember(rows) { derivedStateOf { centerPage(list, rows) } }
    val zoom = rememberSaveable(saver = ZoomState.Saver) { ZoomState() }
    val canPan by remember { derivedStateOf { zoom.canPan } }
    val scope = rememberCoroutineScope()
    val zoomSpec = MaterialTheme.motionScheme.defaultSpatialSpec<Float>()
    var panel by rememberSaveable { mutableStateOf(false) }
    var tab by rememberSaveable { mutableStateOf(PanelTab.Contents) }
    var goTo by rememberSaveable { mutableStateOf(false) }
    var sizing by rememberSaveable { mutableStateOf(false) }
    var menu by remember { mutableStateOf(false) }
    val history = rememberSaveable(saver = HistorySaver) { mutableStateListOf() }
    // A link to something other than the web or mail, waiting to be confirmed
    var confirming by rememberSaveable { mutableStateOf<String?>(null) }
    val context = LocalContext.current
    val search = rememberSaveable(saver = SearchState.Saver) { SearchState() }
    var selection by remember { mutableStateOf<Selection?>(null) }
    // Where a handle is dragged to, the latest only
    val drags = remember { Channel<Pair<Boolean, Offset>>(Channel.CONFLATED) }
    var dragging by remember { mutableStateOf(false) }
    val haptics = LocalHapticFeedback.current
    // Annotating: the tool, what the marker makes and how the pen draws, and what's chosen to change
    var annotating by rememberSaveable { mutableStateOf(false) }
    var tool by rememberSaveable { mutableStateOf(Tool.Marker) }
    val styles = rememberSaveable(saver = Styles.Saver) { Styles() }
    var picked by remember { mutableStateOf<Picked?>(null) }
    var noting by remember { mutableStateOf<Noting?>(null) }
    // A text field being filled in
    var filling by remember { mutableStateOf<Listed?>(null) }
    // A signature being put on a page or moved, and the kept ones being chosen from or one drawn
    var placing by remember { mutableStateOf<Placing?>(null) }
    var signing by rememberSaveable { mutableStateOf(false) }
    var padding by rememberSaveable { mutableStateOf(false) }
    val signatures = remember { Signatures(context) }
    // Once a stylus has drawn, fingers only scroll and zoom: a palm resting on the screen draws nothing
    var stylusSeen by rememberSaveable { mutableStateOf(false) }
    // One edit at a time, so each sees the ids the last one left
    val editing = remember { Mutex() }
    val cantEdit = stringResource(R.string.cant_edit)
    val edit: (suspend () -> Unit) -> Unit = { block ->
        scope.launch {
            try {
                editing.withLock { block() }
            } catch (e: IOException) {
                Toast.makeText(context, e.message ?: cantEdit, Toast.LENGTH_SHORT).show()
            }
        }
    }
    // Marks [selected] as the marker would; [pick] to show what it can become after
    val mark: (Selection, Boolean) -> Unit = { selected, pick ->
        val kind = styles.markKind
        val color = styles.markColor
        edit {
            val id = document.addMarkup(selected.page, kind, selected.rects, color)
            opened.edits.apply(document, Changed(selected.page), opened.thumbnails)
            if (pick) picked = Picked(selected.page, id, kind, color, 0f, selected.rects)
        }
    }
    // What's picked made another kind, color or width; the marker or the pen then makes the same
    val restyle: (Markup?, Int, Float) -> Unit = { kind, color, width ->
        if (kind != null) {
            styles.markKind = kind
            styles.markColor = color
        } else {
            styles.penColor = color
            styles.penWidth = width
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
            opened.edits.apply(document, Changed(was.page), opened.thumbnails)
            picked = Picked(was.page, id, kind, color, width, was.rects)
        }
    }
    // Strokes drawn since the pen last rested, and those added and not yet drawn by the page
    var sketch by remember { mutableStateOf<Sketch?>(null) }
    val added = remember { mutableStateListOf<Sketch>() }
    var resting by remember { mutableStateOf<Job?>(null) }
    // Where the page a stroke began on was when it did: the pages don't move while it's drawn
    var strokeOn by remember { mutableStateOf<Placement?>(null) }
    val addSketch: () -> Unit = {
        resting?.cancel()
        val done = sketch?.takeUnless { it.isEmpty }
        sketch = null
        if (done != null) {
            added += done
            edit {
                try {
                    document.addInk(done.page, done.counts(), done.points(), done.width, done.color)
                    opened.edits.apply(document, Changed(done.page), opened.thumbnails)
                } finally {
                    // Until the page is drawn again with it
                    scope.launch {
                        delay(SketchFade)
                        added -= done
                    }
                }
            }
        }
    }
    // The signature put where it was moved to, if [keep], else left as it was
    val endPlacing: (Boolean) -> Unit = { keep ->
        val done = placing
        placing = null
        if (keep && done != null && (done.id == 0 || done.moved)) {
            edit {
                val (x0, y0, x1, y1) = done.box
                if (done.id == 0) {
                    document.addSignature(done.page, done.file!!.path, x0, y0, x1 - x0, y1 - y0)
                } else {
                    document.reframe(done.page, done.id, done.from, done.box)
                }
                opened.edits.apply(document, Changed(done.page), opened.thumbnails)
            }
        }
    }
    val undoOrRedo: (Boolean) -> Unit = { redo ->
        picked = null
        placing = null
        selection = null
        val drawn = sketch
        if (!redo && drawn != null && !drawn.isEmpty) {
            // The last stroke, not yet a drawing
            drawn.strokes.removeAt(drawn.strokes.lastIndex)
            if (drawn.isEmpty) sketch = null
        } else {
            edit { opened.edits.apply(document, if (redo) document.redo() else document.undo(), opened.thumbnails) }
        }
    }
    val stopAnnotating = {
        addSketch()
        endPlacing(true)
        annotating = false
        picked = null
    }
    // A kept signature put in the middle of the page in view, a third of its width at most
    val placeSignature: (File) -> Unit = { file ->
        scope.launch {
            val aspect = aspectOf(file).takeIf { it > 0 } ?: return@launch
            val viewport = list.layoutInfo.viewportSize
            val center = pagePointAt(rows, list, zoom, Offset(viewport.width / 2f, viewport.height / 2f))
            val on = center?.page ?: page
            val size = document.pageSizes[on]
            val width = minOf(size.width / 3, size.height / 6 * aspect)
            val height = width / aspect
            val x = ((center?.x ?: (size.width / 2)) - width / 2).coerceIn(0f, size.width - width)
            val y = ((center?.y ?: (size.height / 2)) - height / 2).coerceIn(0f, size.height - height)
            endPlacing(true)
            placing = Placing(on, 0, file, floatArrayOf(x, y, x + width, y + height), aspect, size)
        }
    }
    // Where the marker was drawn from and to, the latest only
    val marking = remember { Channel<Pair<Offset, Offset>>(Channel.CONFLATED) }
    var marked by remember { mutableStateOf<Pair<Offset, Offset>?>(null) }
    LaunchedEffect(document, rows) {
        marking.receiveAsFlow().collectLatest { (from, to) -> selection = markedText(document, rows, list, zoom, from, to) }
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

    val density = LocalDensity.current
    val bars = WindowInsets.statusBars.asPaddingValues()
    // The keyboard, while searching, else the navigation bar
    val bottomInset = maxOf(
        WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding(),
        WindowInsets.ime.asPaddingValues().calculateBottomPadding(),
    )
    // Clear of the title and the toolbar
    val clearTop = bars.calculateTopPadding() + 72.dp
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
        search.scan(document, page) { showFirst(it) }
    }

    // At expanded widths the panel is a pane beside the pages, else a sheet over them
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val wide = maxWidth >= 840.dp
        val panelContent = PanelContent(outline, labels, page, document.pageSizes, opened.thumbnails, opened.edits, dark, search.takeIf { it.active }, document::annots.takeIf { document.isPdf })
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
        // A note is opened too
        val onAnnot: (Listed) -> Unit = { listed ->
            // Clear of the title above it
            jump(listed.page, maxOf(0f, listed.annot.y0 - 72f))
            if (listed.annot.type == Annot.NOTE) noting = listed.annot.noting(listed.page, editable = true)
        }
        BackHandler(enabled = history.isNotEmpty()) { back() }
        // Before going back, annotating ends, a search closes, and before them a selection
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
                PanelPane(panelContent, shownTab, onTab = { tab = it }, onJump = jump, onResult = onResult, onAnnot = onAnnot, onClose = { panel = false })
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
                                if (strokeOn == null) {
                                    val start = pagePointAt(rows, list, zoom, from) ?: return@drawing
                                    val was = sketch
                                    if (was != null && (was.page != start.page || was.color != styles.penColor || was.width != styles.penWidth)) addSketch()
                                    resting?.cancel()
                                    strokeOn = placementOf(rows, list, zoom, start.page) ?: return@drawing
                                    sketch = sketch ?: Sketch(start.page, styles.penColor, styles.penWidth)
                                    sketch!!.stroke += strokeOn!!.toPoints(from)
                                }
                                sketch?.stroke?.add(strokeOn!!.toPoints(to))
                            } else {
                                marked = from to to
                                marking.trySend(from to to)
                            }
                        },
                        onEnd = {
                            if (tool == Tool.Pen) {
                                strokeOn = null
                                sketch?.lift()
                                resting = scope.launch {
                                    delay(PenRest)
                                    addSketch()
                                }
                                return@drawing
                            }
                            val (from, to) = marked ?: return@drawing
                            marked = null
                            scope.launch {
                                val selected = markedText(document, rows, list, zoom, from, to)
                                selection = null
                                if (selected != null) mark(selected, false)
                            }
                        },
                        onCancel = {
                            strokeOn = null
                            sketch?.let {
                                it.stroke.clear()
                                if (it.isEmpty) sketch = null
                            }
                            marked = null
                            selection = null
                        },
                        onErase = { at ->
                            edit {
                                val hit = annotAt(document, rows, list, zoom, at)?.takeIf { it.annot.type == Annot.INK } ?: return@edit
                                document.deleteAnnot(hit.page, hit.annot.id)
                                opened.edits.apply(document, Changed(hit.page), opened.thumbnails)
                            }
                        },
                    )
                    .scrollable(rememberScrollableState(zoom::panBy), Orientation.Horizontal, enabled = canPan)
                    .pointerInput(rows) {
                        detectTapGestures(
                            // A link first, else the chrome comes and goes
                            onTap = { at ->
                                focusManager.clearFocus()
                                if (selection != null || picked != null || filling != null || placing != null) {
                                    // A field being filled in is done, losing focus, and a signature put where it was moved
                                    selection = null
                                    picked = null
                                    endPlacing(true)
                                    return@detectTapGestures
                                }
                                scope.launch {
                                    // A form field first
                                    val field = fieldAt(document, rows, list, zoom, at)
                                    if (field != null) {
                                        if (field.annot.widget == Annot.WIDGET_TEXT) {
                                            revealField(list, rows, zoom, field)
                                            filling = field
                                        } else {
                                            edit {
                                                document.toggle(field.page, field.annot.id)
                                                // A radio button's group may be on other pages too
                                                val changed = Changed(field.page.takeIf { field.annot.widget == Annot.WIDGET_CHECKBOX })
                                                opened.edits.apply(document, changed, opened.thumbnails)
                                            }
                                        }
                                        return@launch
                                    }
                                    if (annotating && tool == Tool.Note) {
                                        // A note opened, else a new one, its icon centered where it's tapped
                                        val point = pagePointAt(rows, list, zoom, at) ?: return@launch
                                        val hit = annotAt(document, rows, list, zoom, at)?.takeIf { it.annot.type == Annot.NOTE }
                                        noting = hit?.annot?.noting(hit.page, editable = true)
                                            ?: Noting(point.page, 0, "", point.x - NoteIcon / 2, point.y - NoteIcon / 2)
                                        return@launch
                                    }
                                    val link = linkAt(document, rows, list, zoom, at)
                                    val uri = link?.uri
                                    when {
                                        link == null -> {
                                            // A note to read, markup or a drawing to change, else the chrome comes and goes
                                            val hit = annotAt(document, rows, list, zoom, at)
                                            when {
                                                hit == null -> chrome = !chrome
                                                hit.annot.type == Annot.NOTE -> noting = hit.annot.noting(hit.page, editable = true)
                                                hit.annot.type == Annot.STAMP -> hit.annot.let {
                                                    val box = floatArrayOf(it.x0, it.y0, it.x1, it.y1)
                                                    placing = Placing(hit.page, it.id, null, box, (it.x1 - it.x0) / (it.y1 - it.y0), document.pageSizes[hit.page])
                                                }
                                                else -> picked = hit.annot.picked(hit.page)
                                            }
                                        }
                                        uri == null -> jump(link.page, link.y)
                                        isSafe(uri) -> openUri(context, uri)
                                        else -> confirming = uri
                                    }
                                }
                            },
                            // A word, to select more or less of from there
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
                val fitWidth = with(density) { minOf(maxWidth - margin * 2, if (rows.isDual) MaxPageWidth * 2 else MaxPageWidth).roundToPx() }
                zoom.fitWidth = fitWidth
                zoom.margin = with(density) { margin.roundToPx() }
                zoom.viewport = constraints.maxWidth
                val viewport = IntSize(constraints.maxWidth, constraints.maxHeight)
                val nav = WindowInsets.navigationBars.asPaddingValues()
                LazyColumn(
                    state = list,
                    contentPadding = PaddingValues(
                        top = bars.calculateTopPadding() + 72.dp,
                        bottom = nav.calculateBottomPadding() + ToolbarRoom,
                    ),
                    verticalArrangement = Arrangement.spacedBy(margin),
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    items(rows.rowCount) { row ->
                        val pages = rows.pages(row)
                        // As wide as the zoom makes them, and panned: read at layout, so a pinch only relays out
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
                                        sketches = (added + listOfNotNull(sketch)).filter { it.page == index },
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
                        top = bars.calculateTopPadding() + 72.dp,
                        bottom = nav.calculateBottomPadding() + ToolbarRoom,
                        describe = { row -> describe(rows.first(row), labels, outline) },
                    )
                }

                selection?.let { selected ->
                    val placement = placementOf(rows, list, zoom, selected.page) ?: return@let
                    // What's done with the text ends the selection
                    val withText: (suspend (String) -> Unit) -> () -> Unit = { use ->
                        {
                            scope.launch {
                                document.text(selected)?.let { use(it) }
                                selection = null
                            }
                        }
                    }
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
                        onCopy = withText { copyText(context, document.name, it) },
                        onShare = withText { shareText(context, it) },
                        onSelectPage = { scope.launch { selection = document.selectPage(selected.page).takeUnless { it.isEmpty } ?: selected } },
                        onSearch = withText {
                            search.query = it.replace(Regex("\\s+"), " ").trim().take(MaxSearchFromSelection)
                            search.active = true
                        },
                    )
                }

                picked?.let { chosen ->
                    val placement = placementOf(rows, list, zoom, chosen.page) ?: return@let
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
                            edit {
                                document.deleteAnnot(chosen.page, chosen.id)
                                opened.edits.apply(document, Changed(chosen.page), opened.thumbnails)
                            }
                        },
                    )
                }

                placing?.let { put ->
                    val placement = placementOf(rows, list, zoom, put.page) ?: return@let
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
                                edit {
                                    document.deleteAnnot(put.page, put.id)
                                    opened.edits.apply(document, Changed(put.page), opened.thumbnails)
                                }
                            }
                        } else {
                            null
                        },
                    )
                }

                filling?.let { field ->
                    val placement = placementOf(rows, list, zoom, field.page) ?: return@let
                    FieldEditor(field, placement, dark) { text ->
                        // Once, though both the keyboard's Done and losing focus end it
                        if (filling === field) {
                            filling = null
                            if (text != field.annot.contents.orEmpty()) {
                                edit {
                                    document.fill(field.page, field.annot.id, text)
                                    opened.edits.apply(document, Changed(field.page), opened.thumbnails)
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
                            edit {
                                if (note.id == 0) {
                                    document.addNote(note.page, note.x, note.y, NoteColor, text)
                                } else {
                                    document.setContents(note.page, note.id, text)
                                }
                                opened.edits.apply(document, Changed(note.page), opened.thumbnails)
                            }
                        },
                        onDelete = {
                            noting = null
                            edit {
                                document.deleteAnnot(note.page, note.id)
                                opened.edits.apply(document, Changed(note.page), opened.thumbnails)
                            }
                        },
                        onDismiss = { noting = null },
                    )
                }

                StatusBarScrim(bars.calculateTopPadding())

                BackPill(
                    label = history.lastOrNull()?.let { labels?.getOrNull(it.page) ?: stringResource(R.string.page_short, it.page + 1) },
                    bottom = bottomInset + FloatingToolbarDefaults.ScreenOffset + 80.dp,
                    onBack = back,
                    onForget = { history.clear() },
                )

                val titleModifier = Modifier.padding(top = bars.calculateTopPadding() + 12.dp, start = 16.dp, end = 16.dp)
                val toolbarModifier = Modifier.padding(bottom = bottomInset + FloatingToolbarDefaults.ScreenOffset)
                // Kept in view while searching
                Chrome(
                    chrome || search.active || annotating,
                    title = {
                        if (search.active) {
                            SearchBar(search, document.pageCount, onSubmit = { focusManager.clearFocus() }, titleModifier)
                        } else {
                            TitlePill(document.name, opened.edits, onSave, titleModifier.padding(horizontal = 8.dp))
                        }
                    },
                ) {
                    if (search.active) {
                        SearchToolbar(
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
                    } else if (annotating) {
                        AnnotateToolbar(
                            tool = tool,
                            onTool = {
                                addSketch()
                                endPlacing(true)
                                tool = it
                            },
                            styles = styles,
                            canUndo = opened.edits.canUndo || sketch?.isEmpty == false,
                            canRedo = opened.edits.canRedo && sketch == null,
                            onUndo = { undoOrRedo(false) },
                            onRedo = { undoOrRedo(true) },
                            onSign = {
                                addSketch()
                                endPlacing(true)
                                signing = true
                            },
                            onDone = stopAnnotating,
                            modifier = toolbarModifier,
                        )
                    } else {
                        Toolbar(
                            page = page,
                            label = labels?.getOrNull(page),
                            pageCount = document.pageCount,
                            panel = panel,
                            onPanelChange = { panel = it },
                            onCounter = { goTo = true },
                            onSearch = { search.active = true },
                            menu = menu,
                            onMenuChange = { menu = it },
                            onTextSize = if (document.isReflowable) ({ sizing = true }) else null,
                            onSaveCopy = if (document.isPdf) onSaveCopy else null,
                            spreads = spreads,
                            onSpreads = onSpreads,
                            dark = dark,
                            onDarkChange = { darkChoice = it },
                            onOpen = onOpen,
                            onAnnotate = if (document.isPdf) ({ annotating = true }) else null,
                            modifier = toolbarModifier,
                        )
                    }
                }
            }
        }
        if (signing) {
            SignatureSheet(
                signatures,
                onPick = {
                    signing = false
                    placeSignature(it)
                },
                onDraw = {
                    signing = false
                    padding = true
                },
                onDismiss = { signing = false },
            )
        }
        if (padding) {
            val cantSave = stringResource(R.string.cant_save_signature)
            SignaturePad(
                onSave = { picture ->
                    padding = false
                    scope.launch {
                        val file = signatures.save(picture)
                        if (file != null) placeSignature(file) else Toast.makeText(context, cantSave, Toast.LENGTH_SHORT).show()
                    }
                },
                onDismiss = { padding = false },
            )
        }
        if (!wide && panel) {
            PanelSheet(panelContent, shownTab, onTab = { tab = it }, onJump = jump, onResult = onResult, onAnnot = onAnnot, onClose = { panel = false })
        }
        confirming?.let { uri ->
            ConfirmLink(
                uri,
                onOpen = {
                    confirming = null
                    openUri(context, uri)
                },
                onDismiss = { confirming = null },
            )
        }
        if (sizing) {
            TextSizeSheet(
                textSize,
                onSize = { size ->
                    sizing = false
                    onTextSize(size, positionOf(list, rows) ?: Position())
                },
                onDismiss = { sizing = false },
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
}

/**
 * Scrolls [list] to [anchor], when it begins and whenever its [rows] change; then follows
 * where reading is with [onAnchor], and reports it with [onMoved] as it settles, and when
 * leaving
 */
@OptIn(FlowPreview::class)
@Composable
private fun Remembering(list: LazyListState, rows: Rows, anchor: Position, onAnchor: (Position) -> Unit, onMoved: (Position) -> Unit) {
    val report by rememberUpdatedState(onMoved)
    val currentRows by rememberUpdatedState(rows)
    LaunchedEffect(rows) {
        val row = rows.rowOf(anchor.page)
        if (list.firstVisibleItemIndex != row) list.scrollToItem(row)
        if (anchor.offset > 0f) {
            val item = snapshotFlow { list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == row } }.filterNotNull().first()
            list.scrollToItem(row, (item.size * anchor.offset).roundToInt())
        }
        snapshotFlow { positionOf(list, rows) }.filterNotNull().distinctUntilChanged().onEach(onAnchor).debounce(500).collect { report(it) }
    }
    DisposableEffect(list) {
        onDispose { positionOf(list, currentRows)?.let(report) }
    }
}

/** Saves a [Position] as its page and offset */
private val PositionSaver = listSaver<Position, Float>(
    save = { listOf(it.page.toFloat(), it.offset) },
    restore = { Position(it[0].toInt(), it[1]) },
)

/** The first page of the row at the top of [list] and how far down it the top is; null before layout */
private fun positionOf(list: LazyListState, rows: Rows): Position? {
    val first = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == list.firstVisibleItemIndex } ?: return null
    if (first.size <= 0) return null
    return Position(rows.first(first.index), (list.firstVisibleItemScrollOffset.toFloat() / first.size).coerceIn(0f, 1f))
}

/**
 * [title] at the top and [toolbar] at the bottom, sliding in and out. A function of its
 * own, so only the pages' Box scope is about: the panel's Row would claim AnimatedVisibility.
 */
@Composable
private fun BoxScope.Chrome(visible: Boolean, title: @Composable () -> Unit, toolbar: @Composable () -> Unit) {
    AnimatedVisibility(
        visible = visible,
        modifier = Modifier.align(Alignment.TopCenter),
        enter = slideInVertically(MaterialTheme.motionScheme.defaultSpatialSpec()) { -it } + fadeIn(),
        exit = slideOutVertically(MaterialTheme.motionScheme.fastSpatialSpec()) { -it } + fadeOut(),
    ) {
        title()
    }
    AnimatedVisibility(
        visible = visible,
        modifier = Modifier.align(Alignment.BottomCenter),
        enter = slideInVertically(MaterialTheme.motionScheme.defaultSpatialSpec()) { it } + fadeIn(),
        exit = slideOutVertically(MaterialTheme.motionScheme.fastSpatialSpec()) { it } + fadeOut(),
    ) {
        toolbar()
    }
}

/** Keeps the status bar's icons legible over pages of any color */
@Composable
private fun StatusBarScrim(height: Dp) {
    val ground = MaterialTheme.colorScheme.surfaceContainer
    Box(
        Modifier
            .fillMaxWidth()
            .height(height + 16.dp)
            .background(Brush.verticalGradient(0.6f to ground, 1f to ground.copy(alpha = 0f))),
    )
}

/** What the fast scroller's bubble says of [page]: its label, and the section it's in */
private fun describe(page: Int, labels: List<String?>?, outline: List<OutlineItem>?): String {
    val label = labels?.getOrNull(page) ?: (page + 1).toString()
    val section = outline?.lastOrNull { it.page in 0..page }?.title
    return if (section != null) "$label · $section" else label
}

private val SpreadLabels = listOf(
    Spreads.Auto to R.string.pages_auto,
    Spreads.Single to R.string.pages_single,
    Spreads.Pairs to R.string.pages_pairs,
    Spreads.Cover to R.string.pages_cover,
)

/** The first page of the row under the middle of the viewport */
private fun centerPage(list: LazyListState, rows: Rows): Int {
    val info = list.layoutInfo
    val middle = (info.viewportStartOffset + info.viewportEndOffset) / 2
    val row = info.visibleItemsInfo.firstOrNull { it.offset <= middle && it.offset + it.size > middle }?.index
        ?: list.firstVisibleItemIndex
    return rows.first(row)
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun TitlePill(title: String, edits: Edits, onSave: () -> Unit, modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier,
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 3.dp,
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.animateContentSize()) {
            if (edits.unsaved) {
                // A dot for what's not saved yet, and a way to save it
                val unsaved = stringResource(R.string.unsaved)
                Box(
                    Modifier
                        .padding(start = 18.dp)
                        .size(8.dp)
                        .clip(CircleShape)
                        .background(MaterialTheme.colorScheme.primary)
                        .semantics { contentDescription = unsaved },
                )
            }
            Text(
                title,
                style = MaterialTheme.typography.titleMedium,
                color = MaterialTheme.colorScheme.onSurface,
                maxLines = 1,
                overflow = TextOverflow.MiddleEllipsis,
                modifier = Modifier
                    .weight(1f, fill = false)
                    .padding(start = if (edits.unsaved) 10.dp else 20.dp, end = if (edits.unsaved) 8.dp else 20.dp, top = 10.dp, bottom = 10.dp),
            )
            if (edits.unsaved) {
                FilledTonalButton(
                    onClick = onSave,
                    enabled = !edits.saving,
                    contentPadding = PaddingValues(horizontal = 16.dp),
                    modifier = Modifier.padding(end = 4.dp).heightIn(min = 40.dp),
                ) {
                    if (edits.saving) {
                        LoadingIndicator(Modifier.size(24.dp))
                    } else {
                        Text(stringResource(R.string.save))
                    }
                }
            }
        }
    }
}

@Composable
private fun Toolbar(
    page: Int,
    label: String?,
    pageCount: Int,
    panel: Boolean,
    onPanelChange: (Boolean) -> Unit,
    onCounter: () -> Unit,
    onSearch: () -> Unit,
    menu: Boolean,
    onMenuChange: (Boolean) -> Unit,
    onTextSize: (() -> Unit)?,
    onSaveCopy: (() -> Unit)?,
    spreads: Spreads,
    onSpreads: (Spreads) -> Unit,
    dark: Boolean,
    onDarkChange: (Boolean) -> Unit,
    onOpen: () -> Unit,
    onAnnotate: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    HorizontalFloatingToolbar(
        expanded = true,
        modifier = modifier,
        colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors(),
        // Annotating PDFs; opening another document then moves to the menu
        floatingActionButton = {
            if (onAnnotate != null) {
                VibrantFloatingActionButton(onClick = onAnnotate) {
                    Icon(painterResource(R.drawable.ic_draw), contentDescription = stringResource(R.string.annotate))
                }
            } else {
                VibrantFloatingActionButton(onClick = onOpen) {
                    Icon(painterResource(R.drawable.ic_folder_open), contentDescription = stringResource(R.string.open))
                }
            }
        },
    ) {
        IconToggleButton(
            checked = panel,
            onCheckedChange = onPanelChange,
            shapes = IconButtonDefaults.toggleableShapes(),
            colors = IconButtonDefaults.iconToggleButtonVibrantColors(
                checkedContainerColor = MaterialTheme.colorScheme.onPrimaryContainer,
                checkedContentColor = MaterialTheme.colorScheme.primaryContainer,
            ),
        ) {
            Icon(painterResource(R.drawable.ic_toc), contentDescription = stringResource(R.string.contents))
        }
        // Tapped, it asks which page to go to
        TextButton(
            onClick = onCounter,
            shapes = ButtonDefaults.shapes(),
            colors = ButtonDefaults.textButtonColors(contentColor = LocalContentColor.current),
        ) {
            Text(
                // A label that says more than the number, as "iv", comes first
                if (label != null && label != (page + 1).toString()) {
                    stringResource(R.string.label_page_of, label, page + 1, pageCount)
                } else {
                    stringResource(R.string.page_of, page + 1, pageCount)
                },
                style = MaterialTheme.typography.labelLarge,
            )
        }
        IconButton(onClick = onSearch) {
            Icon(painterResource(R.drawable.ic_search), contentDescription = stringResource(R.string.search))
        }
        IconToggleButton(
            checked = dark,
            onCheckedChange = onDarkChange,
            shapes = IconButtonDefaults.toggleableShapes(),
            // Filled in the toolbar's colors, inverted, so "on" reads at a glance
            colors = IconButtonDefaults.iconToggleButtonVibrantColors(
                checkedContainerColor = MaterialTheme.colorScheme.onPrimaryContainer,
                checkedContentColor = MaterialTheme.colorScheme.primaryContainer,
            ),
        ) {
            Icon(painterResource(R.drawable.ic_contrast), contentDescription = stringResource(R.string.dark_pages))
        }
        Box {
            IconButton(onClick = { onMenuChange(true) }) {
                Icon(painterResource(R.drawable.ic_more_vert), contentDescription = stringResource(R.string.more_options))
            }
            DropdownMenu(expanded = menu, onDismissRequest = { onMenuChange(false) }) {
                if (onAnnotate != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.open)) },
                        leadingIcon = { Icon(painterResource(R.drawable.ic_folder_open), contentDescription = null) },
                        onClick = {
                            onMenuChange(false)
                            onOpen()
                        },
                    )
                }
                if (onTextSize != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.text_size)) },
                        leadingIcon = { Icon(painterResource(R.drawable.ic_format_size), contentDescription = null) },
                        onClick = {
                            onMenuChange(false)
                            onTextSize()
                        },
                    )
                    HorizontalDivider()
                }
                if (onSaveCopy != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.save_copy)) },
                        leadingIcon = { Icon(painterResource(R.drawable.ic_save_as), contentDescription = null) },
                        onClick = {
                            onMenuChange(false)
                            onSaveCopy()
                        },
                    )
                    HorizontalDivider()
                }
                for ((choice, label) in SpreadLabels) {
                    DropdownMenuItem(
                        text = { Text(stringResource(label)) },
                        leadingIcon = {
                            if (choice == spreads) Icon(painterResource(R.drawable.ic_check), contentDescription = null)
                        },
                        onClick = {
                            onMenuChange(false)
                            onSpreads(choice)
                        },
                    )
                }
            }
        }
    }
}
