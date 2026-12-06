package io.arrufat.trapezist.reader

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedVisibility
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
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.FloatingToolbarDefaults.VibrantFloatingActionButton
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.IconToggleButton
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
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.data.Position
import kotlin.math.roundToInt
import kotlinx.coroutines.FlowPreview
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.debounce
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch

/** The widest a page is drawn, Material's limit for comfortable reading */
internal val MaxPageWidth = 840.dp

/** Room the floating toolbar takes at the bottom, so the last page can scroll clear of it */
private val ToolbarRoom = 96.dp

/** The most of a selection a search looks for */
private const val MaxSearchFromSelection = 100

/** Where a double tap zooms in to */
private const val DoubleTapZoom = 2.5f

/**
 * The pages, edge to edge, with a title at the top and a floating toolbar at the bottom.
 * Both slide away while scrolling down and come back scrolling up or on a tap.
 */
@Composable
fun Reader(
    opened: Opened,
    onOpen: () -> Unit,
    onMoved: (Position) -> Unit,
    textSize: Float,
    onTextSize: (Float, Position) -> Unit,
) {
    val document = opened.document
    var chrome by rememberSaveable { mutableStateOf(true) }
    // Null follows the system's theme
    var darkChoice by rememberSaveable { mutableStateOf<Boolean?>(null) }
    val dark = darkChoice ?: isSystemInDarkTheme()
    val list = rememberLazyListState(initialFirstVisibleItemIndex = opened.start.page.coerceIn(0, maxOf(document.pageCount - 1, 0)))
    Remembering(list, opened.start, onMoved)
    val page by remember { derivedStateOf { centerPage(list) } }
    val zoom = rememberSaveable(saver = ZoomState.Saver) { ZoomState() }
    val canPan by remember { derivedStateOf { zoom.canPan } }
    val scope = rememberCoroutineScope()
    val zoomSpec = MaterialTheme.motionScheme.defaultSpatialSpec<Float>()
    var panel by rememberSaveable { mutableStateOf(false) }
    var tab by rememberSaveable { mutableStateOf(PanelTab.Contents) }
    var goTo by rememberSaveable { mutableStateOf(false) }
    var sizing by rememberSaveable { mutableStateOf(false) }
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
            with(density) { reveal(list, zoom, document.pageSizes[match.page], match, clearTop.roundToPx(), clearBottom.roundToPx()) }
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
        val panelContent = PanelContent(outline, labels, page, document.pageSizes, opened.thumbnails, dark, search.takeIf { it.active })
        val shownTab = if (tab == PanelTab.Results && !search.active) PanelTab.Contents else tab
        val onResult: (Int) -> Unit = { i -> search.select(i)?.let(showMatch) }
        // Every jump can be gone back from
        val jump: Jump = { target, y ->
            positionOf(list)?.let {
                history += it
                if (history.size > HistoryDepth) history.removeAt(0)
            }
            scope.launch {
                val size = document.pageSizes[target]
                list.scrollToItem(target, (y * zoom.pageWidth / size.width).roundToInt())
            }
        }
        val back = {
            val to = history.removeLastOrNull()
            if (to != null) {
                scope.launch {
                    val size = document.pageSizes[to.page]
                    list.scrollToItem(to.page, (to.offset * zoom.pageWidth * size.height / size.width).roundToInt())
                }
            }
        }
        BackHandler(enabled = history.isNotEmpty()) { back() }
        // Before going back, a search closes, and before it a selection
        BackHandler(enabled = search.active) { search.close() }
        BackHandler(enabled = selection != null) { selection = null }
        Row(Modifier.fillMaxSize()) {
            AnimatedVisibility(
                visible = wide && panel,
                enter = expandHorizontally(MaterialTheme.motionScheme.defaultSpatialSpec()) + fadeIn(),
                exit = shrinkHorizontally(MaterialTheme.motionScheme.fastSpatialSpec()) + fadeOut(),
            ) {
                PanelPane(panelContent, shownTab, onTab = { tab = it }, onJump = jump, onResult = onResult, onClose = { panel = false })
            }
            BoxWithConstraints(
                Modifier
                    .weight(1f)
                    .fillMaxHeight()
                    .nestedScroll(hideOnScroll)
                    .pinchToZoom(onPinch = { factor, from, to -> zoom.zoomBy(factor, from, to, list) }, onEnd = zoom::settle)
                    .scrollable(rememberScrollableState(zoom::panBy), Orientation.Horizontal, enabled = canPan)
                    .pointerInput(Unit) {
                        detectTapGestures(
                            // A link first, else the chrome comes and goes
                            onTap = { at ->
                                focusManager.clearFocus()
                                if (selection != null) {
                                    selection = null
                                    return@detectTapGestures
                                }
                                scope.launch {
                                    val link = linkAt(document, list, zoom, at)
                                    val uri = link?.uri
                                    when {
                                        link == null -> chrome = !chrome
                                        uri == null -> jump(link.page, link.y)
                                        isSafe(uri) -> openUri(context, uri)
                                        else -> confirming = uri
                                    }
                                }
                            },
                            // A word, to select more or less of from there
                            onLongPress = { at ->
                                scope.launch {
                                    val point = pagePointAt(document, list, zoom, at) ?: return@launch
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
                val fitWidth = with(density) { minOf(maxWidth - margin * 2, MaxPageWidth).roundToPx() }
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
                    items(document.pageCount) { index ->
                        // As wide as the zoom makes it, and panned: read at layout, so a pinch only relays out
                        val zoomed = Modifier.fillMaxWidth().layout { measurable, constraints ->
                            val placeable = measurable.measure(Constraints.fixedWidth(zoom.pageWidth))
                            layout(constraints.maxWidth, placeable.height) { placeable.place(zoom.pageLeft, 0) }
                        }
                        Page(
                            opened,
                            index,
                            fitWidth,
                            zoom.settled,
                            dark,
                            viewport,
                            zoomed,
                            matches = search.byPage[index],
                            current = search.currentMatch?.takeIf { it.page == index },
                            selected = selection?.takeIf { it.page == index }?.rects,
                        )
                    }
                }

                if (document.pageCount > 3) {
                    val map = remember(fitWidth, zoom.settled, document) {
                        ScrollMap(document.pageSizes, (fitWidth * zoom.settled).roundToInt(), with(density) { margin.roundToPx() })
                    }
                    FastScroller(
                        list,
                        map,
                        top = bars.calculateTopPadding() + 72.dp,
                        bottom = nav.calculateBottomPadding() + ToolbarRoom,
                        describe = { at -> describe(at, labels, outline) },
                    )
                }

                selection?.let { selected ->
                    val placement = placementOf(document, list, zoom, selected.page) ?: return@let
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
                        onCopy = withText { copyText(context, document.name, it) },
                        onShare = withText { shareText(context, it) },
                        onSelectPage = { scope.launch { selection = document.selectPage(selected.page).takeUnless { it.isEmpty } ?: selected } },
                        onSearch = withText {
                            search.query = it.replace(Regex("\\s+"), " ").trim().take(MaxSearchFromSelection)
                            search.active = true
                        },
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
                    chrome || search.active,
                    title = {
                        if (search.active) {
                            SearchBar(search, document.pageCount, onSubmit = { focusManager.clearFocus() }, titleModifier)
                        } else {
                            TitlePill(document.name, titleModifier.padding(horizontal = 8.dp))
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
                    } else {
                        Toolbar(
                            page = page,
                            label = labels?.getOrNull(page),
                            pageCount = document.pageCount,
                            panel = panel,
                            onPanelChange = { panel = it },
                            onCounter = { goTo = true },
                            onSearch = { search.active = true },
                            onTextSize = if (document.isReflowable) ({ sizing = true }) else null,
                            dark = dark,
                            onDarkChange = { darkChoice = it },
                            onOpen = onOpen,
                            modifier = toolbarModifier,
                        )
                    }
                }
            }
        }
        if (!wide && panel) {
            PanelSheet(panelContent, shownTab, onTab = { tab = it }, onJump = jump, onResult = onResult, onClose = { panel = false })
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
                    onTextSize(size, positionOf(list) ?: Position())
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
 * Scrolls [list] down [start]'s page, which it begins at, the first time only; then reports
 * where reading is as it settles, and when leaving
 */
@OptIn(FlowPreview::class)
@Composable
private fun Remembering(list: LazyListState, start: Position, onMoved: (Position) -> Unit) {
    var placed by rememberSaveable { mutableStateOf(false) }
    val report by rememberUpdatedState(onMoved)
    LaunchedEffect(list) {
        if (!placed) {
            if (start.offset > 0f) {
                val item = snapshotFlow { list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == start.page } }.filterNotNull().first()
                list.scrollToItem(start.page, (item.size * start.offset).roundToInt())
            }
            placed = true
        }
        snapshotFlow { positionOf(list) }.filterNotNull().distinctUntilChanged().debounce(500).collect { report(it) }
    }
    DisposableEffect(list) {
        onDispose { if (placed) positionOf(list)?.let(report) }
    }
}

/** The page at the top of [list] and how far down it the top is; null before layout */
private fun positionOf(list: LazyListState): Position? {
    val first = list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == list.firstVisibleItemIndex } ?: return null
    if (first.size <= 0) return null
    return Position(first.index, (list.firstVisibleItemScrollOffset.toFloat() / first.size).coerceIn(0f, 1f))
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

/** The page under the middle of the viewport */
private fun centerPage(list: LazyListState): Int {
    val info = list.layoutInfo
    val middle = (info.viewportStartOffset + info.viewportEndOffset) / 2
    return info.visibleItemsInfo.firstOrNull { it.offset <= middle && it.offset + it.size > middle }?.index
        ?: list.firstVisibleItemIndex
}

@Composable
private fun TitlePill(title: String, modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier,
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 3.dp,
    ) {
        Text(
            title,
            style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.onSurface,
            maxLines = 1,
            overflow = TextOverflow.MiddleEllipsis,
            modifier = Modifier.padding(horizontal = 20.dp, vertical = 10.dp),
        )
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
    onTextSize: (() -> Unit)?,
    dark: Boolean,
    onDarkChange: (Boolean) -> Unit,
    onOpen: () -> Unit,
    modifier: Modifier = Modifier,
) {
    HorizontalFloatingToolbar(
        expanded = true,
        modifier = modifier,
        colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors(),
        floatingActionButton = {
            VibrantFloatingActionButton(onClick = onOpen) {
                Icon(painterResource(R.drawable.ic_folder_open), contentDescription = stringResource(R.string.open))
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
        if (onTextSize != null) {
            IconButton(onClick = onTextSize) {
                Icon(painterResource(R.drawable.ic_format_size), contentDescription = stringResource(R.string.text_size))
            }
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
    }
}
