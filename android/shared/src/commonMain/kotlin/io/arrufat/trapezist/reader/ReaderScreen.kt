@file:OptIn(ExperimentalComposeUiApi::class)

package io.arrufat.trapezist.reader

import io.arrufat.trapezist.SearchOnOpen
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.ime
import io.arrufat.trapezist.navigationBarsAlways
import androidx.compose.foundation.layout.padding
import io.arrufat.trapezist.statusBarsAlways
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.foundation.focusable
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.backhandler.BackHandler
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.ImmersiveBars
import io.arrufat.trapezist.KeepScreenOn
import io.arrufat.trapezist.rememberPickImage
import io.arrufat.trapezist.rememberPrint
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.WindowLayout
import io.arrufat.trapezist.rememberWindowLayout
import io.arrufat.trapezist.data.Fit
import io.arrufat.trapezist.data.Flow
import androidx.compose.runtime.snapshotFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.drop
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.Spreads
import io.arrufat.trapezist.resources.*
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.jetbrains.compose.resources.stringResource

/** Room the floating toolbar takes, so the last page can scroll clear of it */
private val ToolbarRoom = 96.dp

/** How long the page shows after a turn, the bars away */
private const val PillTime = 1500L

/** Between a tablet's bars and the pages */
private val TabletMargin = 16.dp

/** How far up the back pill goes to clear the floating toolbar */
private val ToolbarClearance = 80.dp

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
    /** Sends the document to another app; null where it can't */
    onShare: (() -> Unit)?,
    onMoved: (Position) -> Unit,
    /** Lays a book out again with its text changed so, from where reading is */
    onBookLayout: ((Settings) -> Settings, Position) -> Unit,
    onOrganize: (page: Int) -> Unit,
    /**
     * The pages themselves changed, as an undo of organizing them: read them anew from there,
     * annotating on with the tool given
     */
    onPagesChanged: (Position, Tool?) -> Unit,
    /** The last tool run's, shown in the tools sheet */
    toolProgress: ToolProgress? = null,
    /** Runs copy-writing, export, merge, split, compare and signing tools; null where unavailable */
    toolsHost: ToolsHost? = null,
    onToolsClosed: () -> Unit = {},
    /** Text to look for at once, found in the document from Home */
    searchOnOpen: SearchOnOpen? = null,
    onSearchStarted: () -> Unit = {},
) {
    val document = opened.document
    val density = LocalDensity.current
    val window = rememberWindowLayout()
    // A pane beside the pages on a tablet wide enough, else a sheet over them
    val wide = window.isTablet && window.isExpanded
    val portrait = remember(document) { Rows.mostlyPortrait(document.pageSizes) }
    // Two pages side by side when asked and there's the room; automatically only on a tablet
    // in landscape, as a book open on a desk
    val dual = when (settings.spreads) {
        Spreads.Auto -> window.isTablet && window.isLandscape && portrait
        Spreads.Single -> false
        Spreads.Pairs -> window.isMediumWidth
    }
    val coverAlone = settings.coverAlone
    val rightToLeft = settings.rightToLeft
    // The view turned, as the desktop's Rotate: for this reading only, the document unchanged
    var rotation by rememberSaveable(document) { mutableIntStateOf(0) }
    val rows = remember(document, dual, coverAlone, rightToLeft, rotation) { Rows(document.pageSizes, dual, coverAlone, rightToLeft, rotation) }
    val pagesChanged by rememberUpdatedState(onPagesChanged)
    val organizeAt by rememberUpdatedState(onOrganize)
    val updateSettings by rememberUpdatedState(onUpdateSettings)
    val actions = remember {
        ReaderActions(
            onUpdateSettings = { updateSettings(it) },
            onOrganize = { organizeAt(it) },
            onPagesChanged = { at, tool -> pagesChanged(at, tool) },
        )
    }
    val state = rememberReaderState(opened, settings, rows, actions)
    // As the desktop app: fitting the width of mostly landscape pages fits them whole
    state.rotateBy = { by -> rotation = quarterTurns(rotation + by) }
    state.fitsPage = settings.fit == Fit.Page || !portrait
    val paged = flowOf(settings, document.isReflowable, window) == Flow.Paged
    state.paged = paged
    state.rightToLeft = rightToLeft
    // The same row, from its start, when the pages start or stop being swiped
    var wasPaged by rememberSaveable { mutableStateOf(paged) }
    LaunchedEffect(paged) {
        if (wasPaged != paged) {
            state.zoom.toTop()
            state.list.scrollToItem(rows.rowOf(state.anchor.page))
        }
        wasPaged = paged
    }
    // Each page turned to shows from its top
    LaunchedEffect(state.list, paged) {
        if (paged) snapshotFlow { state.list.firstVisibleItemIndex }.drop(1).collect { state.zoom.toTop() }
    }
    val list = state.list
    val search = state.search
    Remembering(list, rows, { state.anchor }, onAnchor = { state.anchor = it }, onMoved)
    val hideOnScroll = remember(state) {
        object : NestedScrollConnection {
            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (consumed.y < -4f) state.chrome = false else if (consumed.y > 4f) state.chrome = true
                return Offset.Zero
            }
        }
    }
    // A pane that no longer fits closes, rather than coming back as a sheet over the pages
    var wasWide by rememberSaveable { mutableStateOf(wide) }
    LaunchedEffect(wide) {
        if (wasWide && !wide) state.panel = false
        wasWide = wide
    }

    // On phones the system bars go with the reader's own; the pages keep their room all the same,
    // so nothing jumps as they come and go
    ImmersiveBars(hidden = window.isPhone && !state.chromeVisible)
    if (settings.keepScreenOn) KeepScreenOn()
    val bars = WindowInsets.statusBarsAlways.asPaddingValues()
    val navBottom = WindowInsets.navigationBarsAlways.asPaddingValues().calculateBottomPadding()
    // The keyboard while searching, else the navigation bar
    val bottomInset = maxOf(navBottom, WindowInsets.ime.asPaddingValues().calculateBottomPadding())
    // As on the desktop, a tablet's bars stay, its top bar above the pages; a phone's float over
    // them, the pages starting and ending clear of them
    val tablet = window.isTablet
    state.keepsChrome = tablet
    val clearTop = if (tablet) TabletMargin else bars.calculateTopPadding() + 64.dp
    val listBottom = navBottom + if (tablet) TabletMargin else ToolbarRoom
    with(density) {
        state.clearTop = clearTop.roundToPx()
        state.clearBottom = (bottomInset + if (tablet && !search.showsToolbar) TabletMargin else ToolbarRoom).roundToPx()
    }
    LaunchedEffect(searchOnOpen) {
        val start = searchOnOpen ?: return@LaunchedEffect
        search.options = start.options
        search.query = start.query
        search.active = true
        onSearchStarted()
    }
    // Typing pauses before each search; the page being read is searched first
    LaunchedEffect(search.active, search.query, search.options) {
        search.reset(pending = search.active && search.query.isNotBlank())
        if (!search.active || search.query.isBlank()) return@LaunchedEffect
        delay(300)
        search.scan(document, state.currentPage.value) { state.showMatch(it) }
    }

    BackHandler(enabled = state.history.isNotEmpty()) { state.back() }
    // Before going back: what's open closes, innermost first
    BackHandler(enabled = state.canDismiss) { state.dismiss() }

    // Keys reach the reader through focus: kept on the pages whenever nothing's typed into
    val keys = remember { FocusRequester() }
    val typing = search.active || state.goTo || state.display || state.noting != null || state.signing || state.signingPad
    LaunchedEffect(typing) { if (!typing) keys.requestFocus() }
    val panel = state.panelContent()
    Column(
        Modifier
            .fillMaxSize()
            .focusRequester(keys)
            .onKeyEvent { state.onKey(it, onOpen, onSave, onBack) }
            .focusable(),
    ) {
        if (tablet) TabletBar(state, opened, onBack, onOpen, onSave, onSaveCopy)
        // The top bar took the status bar's room, so the pane doesn't again
        Row(Modifier.weight(1f).consumeWindowInsets(if (tablet) WindowInsets.statusBarsAlways else WindowInsets(0))) {
            AnimatedVisibility(
                visible = wide && state.panel,
                enter = expandHorizontally(MaterialTheme.motionScheme.defaultSpatialSpec()) + fadeIn(MaterialTheme.motionScheme.defaultEffectsSpec()),
                exit = shrinkHorizontally(MaterialTheme.motionScheme.fastSpatialSpec()) + fadeOut(MaterialTheme.motionScheme.fastEffectsSpec()),
            ) {
                PanelPane(
                    panel,
                    state.shownTab,
                    onTab = { state.tab = it },
                    onJump = state.jump,
                    onResult = state::showResult,
                    onAnnot = state::openAnnot,
                    onClose = { state.panel = false },
                )
            }
            PageView(
                state,
                top = clearTop,
                bottom = listBottom,
                barsTop = if (tablet) 0.dp else bars.calculateTopPadding(),
                barsBottom = navBottom,
                modifier = Modifier
                    .weight(1f)
                    .fillMaxHeight()
                    .then(if (tablet) Modifier else Modifier.nestedScroll(hideOnScroll)),
            ) {
                if (tablet) {
                    TabletOverlays(state, settings, bottomInset, onUpdateSettings)
                } else {
                    PhoneChrome(state, opened, settings, bottomInset, bars.calculateTopPadding(), onBack, onOpen, onSave, onSaveCopy, onUpdateSettings)
                }
            }
        }
    }
    val cantReadPicture = stringResource(Res.string.cant_read_picture)
    val pickPicture = rememberPickImage { image -> if (image != null) state.placePicture(image) else state.platform.notify(cantReadPicture) }
    SideEffect {
        state.canRunTools = toolsHost != null
        state.share = onShare
        state.pickPicture = pickPicture
    }
    if (state.cropSheet) CropSheet(document, state.currentPage.value, state.cropBusy, onCrop = state::crop, onDismiss = { if (!state.cropBusy) state.cropSheet = false })
    if (state.confirmingRedactions) ApplyRedactionsDialog(onApply = state::applyRedactions, onDismiss = { state.confirmingRedactions = false })
    ReaderDialogs(state, settings, panel, window, sheetPanel = !wide && state.panel, onUpdateSettings) { change ->
        onBookLayout(change, positionOf(list, rows) ?: Position())
    }
    if (state.tools && toolsHost != null) {
        val readerTools = remember(state, settings.ocrLanguage) {
            ReaderToolsCallbacks(
                onCropMargins = { state.cropSheet = true },
                onJump = { page, y -> state.jump(page, y) },
                onNumberPages = state::setPageNumbering,
                onRemoveNumbering = state::removePageNumbering,
                onRecognizeText = state::recognizeText,
                onRemoveRecognizedText = state::removeRecognizedText,
                ocrLanguage = settings.ocrLanguage,
            )
        }
        ToolsSheet(
            opened = state.opened,
            currentPage = state.currentPage.value,
            progress = toolProgress,
            host = toolsHost,
            reader = readerTools,
            onDismiss = {
                state.tools = false
                onToolsClosed()
            },
        )
    }
}

/** The bars over the pages, and what floats with them: the note sheet, the back pill */
@Composable
private fun androidx.compose.foundation.layout.BoxScope.PhoneChrome(
    state: ReaderState,
    opened: Opened,
    settings: Settings,
    bottomInset: androidx.compose.ui.unit.Dp,
    statusBar: androidx.compose.ui.unit.Dp,
    onBack: () -> Unit,
    onOpen: () -> Unit,
    onSave: () -> Unit,
    onSaveCopy: () -> Unit,
    onUpdateSettings: ((Settings) -> Settings) -> Unit,
) {
    val document = opened.document
    val search = state.search
    val focusManager = LocalFocusManager.current
    Noting(state)
    Writing(state)
    state.naming?.let { naming ->
        BookmarkNameDialog(naming, onDone = { state.nameBookmark(naming, it) }, onDismiss = { state.naming = null })
    }

    val chromeVisible = state.chromeVisible
    StatusBarScrim(statusBar, chromeVisible)
    // Searching shows none until there's something to look for
    val bottomToolbar = chromeVisible && (state.chromeMode != ChromeMode.Searching || search.showsToolbar)

    val backPillBottom by animateDpAsState(
        bottomInset + FloatingToolbarDefaults.ScreenOffset + if (bottomToolbar) ToolbarClearance else 0.dp,
        MaterialTheme.motionScheme.defaultSpatialSpec(),
        label = "backPillBottom",
    )
    val labels = state.labels
    BackPill(
        label = state.history.lastOrNull()?.let { labels?.getOrNull(it.page) ?: stringResource(Res.string.page_short, it.page + 1) },
        bottom = backPillBottom,
        onBack = state::back,
        onForget = { state.history.clear() },
    )

    // The page a moment after each turn while the bars are away
    var pill by remember { mutableStateOf(false) }
    LaunchedEffect(state) {
        snapshotFlow { state.currentPage.value }.drop(1).collectLatest {
            pill = true
            delay(PillTime)
            pill = false
        }
    }
    // Above the way back, when there's one
    val pillBottom by animateDpAsState(
        if (state.history.isEmpty()) bottomInset + 16.dp else backPillBottom + ToolbarClearance,
        MaterialTheme.motionScheme.defaultSpatialSpec(),
        label = "pagePillBottom",
    )
    PagePill(
        text = {
            val page = state.currentPage.value
            pageText(page, labels?.getOrNull(page), document.pageCount)
        },
        visible = { pill && !chromeVisible },
        bottom = pillBottom,
        onClick = { state.goTo = true },
    )

    val toolbarModifier = Modifier.padding(bottom = bottomInset + FloatingToolbarDefaults.ScreenOffset)
    val motion = MaterialTheme.motionScheme
    Chrome(
        chromeVisible,
        title = {
            AnimatedContent(
                targetState = state.chromeMode,
                transitionSpec = { fadeIn(motion.fastEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) },
                contentAlignment = Alignment.TopCenter,
                label = "topChrome",
            ) { mode ->
                when (mode) {
                    ChromeMode.Searching -> SearchTopBar(search, document.pageCount, onSubmit = { focusManager.clearFocus() })
                    ChromeMode.Annotating -> AnnotateTopBar(
                        tool = state.tool,
                        settings = settings,
                        edits = opened.edits,
                        canUndo = state.canUndo,
                        canRedo = state.canRedo,
                        onUndo = { state.undoOrRedo(false) },
                        onRedo = { state.undoOrRedo(true) },
                        onSave = onSave,
                    )
                    ChromeMode.Reading -> ReaderTopBar(document.name, state.chapter.value, opened.edits, onBack, onSave)
                }
            }
        },
    ) {
        AnimatedContent(
            targetState = state.chromeMode,
            transitionSpec = { fadeIn(motion.fastEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) },
            contentAlignment = Alignment.BottomCenter,
            label = "bottomChrome",
        ) { mode ->
            when (mode) {
                ChromeMode.Searching -> ShownSearchToolbar(
                    search,
                    results = state.panel && state.shownTab == PanelTab.Results,
                    onPrevious = { state.stepMatch(-1) },
                    onNext = { state.stepMatch(1) },
                    onResultsChange = {
                        if (it) state.tab = PanelTab.Results
                        state.panel = it
                    },
                    toolbarModifier = toolbarModifier,
                )
                ChromeMode.Annotating -> AnnotateToolbar(
                    tool = state.tool,
                    onTool = {
                        state.settle()
                        state.tool = it
                    },
                    settings = settings,
                    onUpdateSettings = onUpdateSettings,
                    onSign = {
                        state.settle()
                        state.signing = true
                    }.takeIf { state.platform.signatures != null },
                    onPicture = state.pickPicture,
                    onApplyRedactions = state::askToApplyRedactions,
                    onDone = state::stopAnnotating,
                    modifier = toolbarModifier,
                )
                ChromeMode.Reading -> {
                    val page = state.currentPage.value
                    Toolbar(
                        page = page,
                        label = labels?.getOrNull(page),
                        pageCount = document.pageCount,
                        panel = state.panel,
                        onPanelChange = { state.panel = it },
                        onCounter = { state.goTo = true },
                        onSearch = { search.active = true },
                        onDisplay = { state.display = true },
                        onAnnotate = if (document.isPdf) ({ state.annotating = true }) else null,
                        menu = menuActions(state, onOpen, onSaveCopy),
                        modifier = toolbarModifier,
                    )
                }
            }
        }
    }
}

/** A note being written, in a sheet */
@Composable
private fun Noting(state: ReaderState) {
    val document = state.document
    val note = state.noting ?: return
    val revision = state.opened.edits.revision(note.page)
    val replies by produceState(emptyList<Annot>(), note.page, note.id, revision) {
        value = threadOf(document.annots(note.page), note.id)
    }
    NoteSheet(
        note,
        replies,
        onSave = { text, reply ->
            state.noting = null
            state.editPage(note.page) {
                if (text != null) {
                    if (note.id == 0) {
                        document.addNote(note.page, note.x, note.y, NoteColor, text)
                    } else {
                        document.setContents(note.page, note.id, text)
                    }
                }
                if (reply != null) document.addReply(note.page, note.id, reply)
            }
        },
        onDelete = {
            state.noting = null
            state.delete(note.page, note.id)
        },
        onDismiss = { state.noting = null },
    )
}

@Composable
private fun Writing(state: ReaderState) {
    val document = state.document
    val writing = state.writing ?: return
    TextSheet(
        writing,
        onSave = { text, font, size, color ->
            state.writing = null
            state.actions?.onUpdateSettings?.invoke { it.copy(freeTextFont = font, freeTextSize = size, freeTextColor = color) }
            state.editPage(writing.page) {
                when {
                    writing.id == 0 -> document.addFreeText(writing.page, writing.x, writing.y, text, font, size, color)
                    text.isBlank() -> document.deleteAnnot(writing.page, writing.id)
                    else -> document.updateFreeText(writing.page, writing.id, text, font, size, color)
                }
            }
        },
        onDelete = {
            state.writing = null
            state.delete(writing.page, writing.id)
        },
        onDismiss = { state.writing = null },
    )
}

/** A tablet's top bar: the desktop's header bar, or the search's or annotating's in its place */
@Composable
private fun TabletBar(
    state: ReaderState,
    opened: Opened,
    onBack: () -> Unit,
    onOpen: () -> Unit,
    onSave: () -> Unit,
    onSaveCopy: () -> Unit,
) {
    val document = opened.document
    val search = state.search
    val focusManager = LocalFocusManager.current
    val motion = MaterialTheme.motionScheme
    AnimatedContent(
        targetState = state.chromeMode,
        transitionSpec = { fadeIn(motion.fastEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) },
        label = "tabletBar",
    ) { mode ->
        when (mode) {
            ChromeMode.Searching -> SearchTopBar(search, document.pageCount, onSubmit = { focusManager.clearFocus() })
            ChromeMode.Annotating -> AnnotateTopBar(
                tool = state.tool,
                settings = state.settings,
                edits = opened.edits,
                canUndo = state.canUndo,
                canRedo = state.canRedo,
                onUndo = { state.undoOrRedo(false) },
                onRedo = { state.undoOrRedo(true) },
                onSave = onSave,
            )
            ChromeMode.Reading -> {
                val page = state.currentPage.value
                TabletTopBar(
                    title = document.name,
                    chapter = state.chapter.value,
                    edits = opened.edits,
                    page = pageText(page, state.labels?.getOrNull(page), document.pageCount),
                    sidebar = state.panel,
                    onSidebar = { state.panel = it },
                    onBack = onBack,
                    onSave = onSave,
                    onCounter = { state.goTo = true },
                    onZoom = { state.zoomStep(it) },
                    onSearch = { search.active = true },
                    onDisplay = { state.display = true },
                    onAnnotate = if (document.isPdf) ({ state.annotating = true }) else null,
                    menu = menuActions(state, onOpen, onSaveCopy),
                )
            }
        }
    }
}

/**
 * What floats over a tablet's pages: the search's steps at the bottom, the annotating tools down
 * the end edge, the back pill and the note sheet
 */
@Composable
private fun androidx.compose.foundation.layout.BoxScope.TabletOverlays(
    state: ReaderState,
    settings: Settings,
    bottomInset: androidx.compose.ui.unit.Dp,
    onUpdateSettings: ((Settings) -> Settings) -> Unit,
) {
    val search = state.search
    val motion = MaterialTheme.motionScheme
    Noting(state)
    Writing(state)
    state.naming?.let { naming ->
        BookmarkNameDialog(naming, onDone = { state.nameBookmark(naming, it) }, onDismiss = { state.naming = null })
    }
    val labels = state.labels
    BackPill(
        label = state.history.lastOrNull()?.let { labels?.getOrNull(it.page) ?: stringResource(Res.string.page_short, it.page + 1) },
        bottom = bottomInset + FloatingToolbarDefaults.ScreenOffset + if (search.showsToolbar) ToolbarClearance else 0.dp,
        onBack = state::back,
        onForget = { state.history.clear() },
    )
    ShownSearchToolbar(
        search,
        results = state.panel && state.shownTab == PanelTab.Results,
        onPrevious = { state.stepMatch(-1) },
        onNext = { state.stepMatch(1) },
        onResultsChange = {
            if (it) state.tab = PanelTab.Results
            state.panel = it
        },
        toolbarModifier = Modifier.padding(bottom = bottomInset + FloatingToolbarDefaults.ScreenOffset),
        modifier = Modifier.align(Alignment.BottomCenter),
    )
    AnimatedVisibility(
        visible = state.annotating,
        modifier = Modifier.align(Alignment.CenterEnd),
        enter = slideInHorizontally(motion.defaultSpatialSpec()) { it } + fadeIn(motion.defaultEffectsSpec()),
        exit = slideOutHorizontally(motion.fastSpatialSpec()) { it } + fadeOut(motion.fastEffectsSpec()),
    ) {
        AnnotateToolbar(
            tool = state.tool,
            onTool = {
                state.settle()
                state.tool = it
            },
            settings = settings,
            onUpdateSettings = onUpdateSettings,
            onSign = {
                state.settle()
                state.signing = true
            }.takeIf { state.platform.signatures != null },
            onPicture = state.pickPicture,
            onApplyRedactions = state::askToApplyRedactions,
            onDone = state::stopAnnotating,
            modifier = Modifier.padding(end = FloatingToolbarDefaults.ScreenOffset),
            vertical = true,
        )
    }
}

/** The sheets and dialogs a reader opens over everything */
@Composable
private fun ReaderDialogs(
    state: ReaderState,
    settings: Settings,
    panel: PanelContent,
    window: WindowLayout,
    sheetPanel: Boolean,
    onSettings: ((Settings) -> Settings) -> Unit,
    onBookLayout: ((Settings) -> Settings) -> Unit,
) {
    val document = state.document
    val signatures = state.platform.signatures
    if (state.signing && signatures != null) {
        SignatureSheet(
            signatures,
            onPick = {
                state.signing = false
                state.placeSignature(it)
            },
            onDraw = {
                state.signing = false
                state.signingPad = true
            },
            onDismiss = { state.signing = false },
        )
    }
    if (state.signingPad && signatures != null) {
        val cantSave = stringResource(Res.string.cant_save_signature)
        SignaturePad(
            onSave = { picture ->
                state.signingPad = false
                state.scope.launch {
                    val signature = signatures.save(picture)
                    if (signature != null) state.placeSignature(signature) else state.platform.notify(cantSave)
                }
            },
            onDismiss = { state.signingPad = false },
        )
    }
    if (sheetPanel) {
        PanelSheet(
            panel,
            state.shownTab,
            onTab = { state.tab = it },
            onJump = state.jump,
            onResult = state::showResult,
            onAnnot = state::openAnnot,
            onClose = { state.panel = false },
        )
    }
    state.confirming?.let { uri ->
        ConfirmLink(
            uri,
            onOpen = {
                state.confirming = null
                state.openLink(uri)
            },
            onDismiss = { state.confirming = null },
        )
    }
    if (state.display) {
        DisplaySheet(
            settings,
            dark = state.dark,
            window = window,
            dual = state.rows.isDual,
            flow = flowOf(settings, document.isReflowable, window),
            onFlow = { flow -> onSettings { if (document.isReflowable) it.copy(bookFlow = flow) else it.copy(pdfFlow = flow) } },
            onSettings = onSettings,
            showLinks = state.showLinks.takeUnless { document.isReflowable },
            onShowLinks = { state.showLinks = it },
            onRotate = if (document.isReflowable) null else state.rotateBy,
            onBookLayout = if (document.isReflowable) {
                { change ->
                    state.display = false
                    onBookLayout(change)
                }
            } else {
                null
            },
            onDismiss = { state.display = false },
        )
    }
    if (state.properties) {
        PropertiesSheet(state.opened, onSave = state::setProperties.takeIf { document.isPdf }, onDismiss = { state.properties = false })
    }
    if (state.goTo) {
        GoToPage(
            document.pageCount,
            state.labels,
            onGo = {
                state.goTo = false
                state.jump(it, 0f)
            },
            onDismiss = { state.goTo = false },
        )
    }
}

/** The more menu's actions, as the document allows them */
@Composable
private fun menuActions(state: ReaderState, onOpen: () -> Unit, onSaveCopy: () -> Unit): MenuActions {
    val document = state.document
    val pdf = document.isPdf
    return MenuActions(
        open = onOpen,
        saveCopy = onSaveCopy.takeIf { pdf },
        share = state.share,
        organize = state.organize,
        crop = if (pdf) ({ state.cropSheet = true }) else null,
        print = rememberPrint()?.let { print -> { print(document) } },
        tools = if (state.canRunTools) ({ state.tools = true }) else null,
        properties = { state.properties = true },
    )
}

/** PDFs scroll unless asked; books turn page by page on phones */
internal fun flowOf(settings: Settings, reflowable: Boolean, window: WindowLayout): Flow =
    if (reflowable) settings.bookFlow ?: if (window.isPhone) Flow.Paged else Flow.Continuous else settings.pdfFlow
