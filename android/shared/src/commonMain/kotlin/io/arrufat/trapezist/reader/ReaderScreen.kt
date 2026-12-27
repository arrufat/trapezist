@file:OptIn(ExperimentalComposeUiApi::class)

package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.slideInHorizontally
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutHorizontally
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.focusable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.consumeWindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.key.onKeyEvent
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.navigationevent.NavigationEventInfo
import androidx.navigationevent.compose.NavigationBackHandler
import androidx.navigationevent.compose.rememberNavigationEventState
import io.arrufat.trapezist.ImmersiveBars
import io.arrufat.trapezist.KeepScreenOn
import io.arrufat.trapezist.LocalToggleFullscreen
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.ViewerHost
import io.arrufat.trapezist.WindowLayout
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.InstalledFont
import io.arrufat.trapezist.data.Fit
import io.arrufat.trapezist.data.Flow
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.Spreads
import io.arrufat.trapezist.navigationBarsAlways
import io.arrufat.trapezist.rememberOpenDocument
import io.arrufat.trapezist.rememberPickFile
import io.arrufat.trapezist.rememberPickImage
import io.arrufat.trapezist.rememberPrint
import io.arrufat.trapezist.rememberSaveBytes
import io.arrufat.trapezist.rememberSaveCopy
import io.arrufat.trapezist.rememberWindowLayout
import io.arrufat.trapezist.resources.*
import io.arrufat.trapezist.statusBarsAlways
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlin.math.abs
import org.jetbrains.compose.resources.stringResource

private val ToolbarRoom = 96.dp
private const val PillTime = 1500L
private val TabletMargin = 16.dp
private val ToolbarClearance = 80.dp
private val RightToolbarClearance = 88.dp

/**
 * Full-screen document reader supporting continuous and paged layouts, search, annotation tools,
 * side panel, and PDF tools coordinated through [host].
 */
@Composable
fun Reader(
    opened: Opened,
    settings: Settings,
    host: ViewerHost,
) {
    val document = opened.document
    val density = LocalDensity.current
    val window = rememberWindowLayout()
    val tablet = window.isTablet
    val wide = tablet && window.isExpanded
    val portrait = remember(document) { Rows.mostlyPortrait(document.pageSizes) }
    val dual = when (settings.spreads) {
        Spreads.Auto -> tablet && window.isLandscape && portrait
        Spreads.Single -> false
        Spreads.Pairs -> window.isMediumWidth
    }
    val rightToLeft = settings.rightToLeft
    var rotation by rememberSaveable(document) { mutableIntStateOf(0) }
    val rows = remember(document, dual, settings.coverAlone, rightToLeft, rotation) {
        Rows(document.pageSizes, dual, settings.coverAlone, rightToLeft, rotation)
    }
    val fitsPage = settings.fit == Fit.Page || !portrait
    val paged = flowOf(settings, document.isReflowable, window) == Flow.Paged

    val statusBar = WindowInsets.statusBarsAlways.asPaddingValues().calculateTopPadding()
    val navBottom = WindowInsets.navigationBarsAlways.asPaddingValues().calculateBottomPadding()
    val bottomInset = maxOf(navBottom, WindowInsets.ime.asPaddingValues().calculateBottomPadding())
    val clearTop = if (tablet) TabletMargin else statusBar + 64.dp
    val listBottom = navBottom + if (tablet) TabletMargin else ToolbarRoom

    val clearTopPx = with(density) { clearTop.roundToPx() }
    val clearBottomTabletPx = with(density) { (bottomInset + TabletMargin).roundToPx() }
    val clearBottomToolbarPx = with(density) { (bottomInset + ToolbarRoom).roundToPx() }

    val session = rememberReaderSession(
        opened = opened,
        settings = settings,
        rows = rows,
        host = host,
        fitsPage = fitsPage,
        paged = paged,
        rightToLeft = rightToLeft,
        tablet = tablet,
        clearTopPx = clearTopPx,
        clearBottomTabletPx = clearBottomTabletPx,
        clearBottomToolbarPx = clearBottomToolbarPx,
        onRotateBy = { by -> rotation = quarterTurns(rotation + by) },
    )
    val nav = session.nav
    val annotations = session.annotations
    val editor = session.editor
    val search = session.search
    val list = nav.list

    var wasPaged by rememberSaveable { mutableStateOf(paged) }
    LaunchedEffect(paged) {
        if (wasPaged != paged) {
            nav.zoom.toTop()
            list.scrollToItem(rows.rowOf(nav.anchor.page))
        }
        wasPaged = paged
    }
    LaunchedEffect(list, paged) {
        if (paged) snapshotFlow { list.firstVisibleItemIndex }.drop(1).collect { nav.zoom.toTop() }
    }
    Remembering(list, rows, { nav.anchor }, onAnchor = { nav.anchor = it }, host.onMoved)

    val hideOnScroll = remember(session) {
        object : NestedScrollConnection {
            override fun onPostScroll(consumed: Offset, available: Offset, source: NestedScrollSource): Offset {
                if (consumed.y < -4f) session.chrome = false else if (consumed.y > 4f) session.chrome = true
                return Offset.Zero
            }
        }
    }

    var wasWide by rememberSaveable { mutableStateOf(wide) }
    LaunchedEffect(wide) {
        if (wasWide && !wide) session.panel = false
        wasWide = wide
    }

    ImmersiveBars(hidden = window.isPhone && !session.chromeVisible)
    if (settings.keepScreenOn) KeepScreenOn()

    val searchOnOpen = host.searchOnOpen()
    LaunchedEffect(searchOnOpen) {
        val start = searchOnOpen ?: return@LaunchedEffect
        search.options = start.options
        search.query = start.query
        search.active = true
        host.onSearchStarted()
    }
    LaunchedEffect(search.active, search.query, search.options) {
        search.reset(pending = search.active && search.query.isNotBlank())
        if (!search.active || search.query.isBlank()) return@LaunchedEffect
        delay(300)
        search.scan(document, nav.currentPage.value) { nav.showMatch(it) }
    }

    NavigationBackHandler(
        state = rememberNavigationEventState(NavigationEventInfo.None),
        isBackEnabled = nav.history.isNotEmpty(),
        onBackCompleted = nav::back,
    )
    NavigationBackHandler(
        state = rememberNavigationEventState(NavigationEventInfo.None),
        isBackEnabled = session.canDismiss,
        onBackCompleted = { session.dismiss() },
    )

    val keys = remember { FocusRequester() }
    val typing = search.active || session.modal?.blocksKeyboard == true
    LaunchedEffect(typing) { if (!typing) keys.requestFocus() }

    val toggleFullscreen = LocalToggleFullscreen.current
    val importFormFile = rememberPickFile(
        listOf("application/vnd.fdf", "application/vnd.adobe.xfdf", "application/xml", "text/xml", "*/*"),
    ) { picked ->
        if (picked != null) host.onImportFormData?.invoke(picked.bytes)
    }
    var extractingPage by remember { mutableStateOf<Int?>(null) }
    val extractPageSaver = rememberSaveCopy { target ->
        val page = extractingPage
        extractingPage = null
        if (target != null && page != null) editor.extractSinglePage(page, target)
    }
    var insertingAt by remember { mutableStateOf<Int?>(null) }
    val insertPagesPicker = rememberOpenDocument { source ->
        val at = insertingAt
        insertingAt = null
        if (at != null) editor.insertPagesFromPlace(at, source)
    }

    val cantReadPicture = stringResource(Res.string.cant_read_picture)
    val pickPicture = rememberPickImage { image ->
        if (image != null) {
            annotations.placePicture(image)
        } else {
            annotations.changingStampImage = null
            session.platform.notify(cantReadPicture)
        }
    }
    val pickAttachment = rememberPickFile(listOf("*/*")) { picked ->
        if (picked != null) {
            annotations.settle()
            annotations.pendingAttachment = picked
        }
    }
    val savedMessage = stringResource(Res.string.saved)
    val saveBytes = rememberSaveBytes { ok ->
        if (ok) session.platform.notify(savedMessage)
    }
    SideEffect {
        session.pickers.pickPicture = pickPicture
        session.pickers.pickAttachment = pickAttachment
        session.pickers.saveBytes = saveBytes
    }

    val onExportFormAction: (() -> Unit)? = if (host.onExportFormData != null && session.hasFormFields) {
        { session.modal = ReaderModal.ExportFormData }
    } else {
        null
    }
    val onImportFormAction: (() -> Unit)? = if (host.onImportFormData != null && session.hasFormFields) {
        importFormFile
    } else {
        null
    }

    val annotRowActions = remember(session) {
        AnnotRowActions(
            onEdit = annotations::openAnnot,
            onReply = annotations::replyToAnnot,
            onCopy = { annotations.copyAnnot(it.page, it.annot.id) },
            onCut = { annotations.cutAnnot(it.page, it.annot.id) },
            onDelete = { editor.deleteAnnot(it.page, it.annot.id) },
        )
    }
    val panel = session.panelContent(
        onRemoveLatestSignature = host.onRemoveLatestSignature,
        onExtractPage = { page ->
            extractingPage = page
            extractPageSaver("${document.name}-p${page + 1}.pdf")
        },
        onInsertPagesAt = { at ->
            insertingAt = at
            insertPagesPicker()
        },
    )
    val menu = menuActions(session, host, onExportFormAction, onImportFormAction, isTablet = tablet)

    // Restore Compare tool when document reloads after saving changes to compare.
    LaunchedEffect(host.toolsHost) {
        if (host.toolsHost?.compared() != null) session.modal = ReaderModal.Tools(ToolsTarget(ToolId.CompareFiles))
    }

    CompositionLocalProvider(LocalAnnotRowActions provides annotRowActions) {
        Column(
            Modifier
                .fillMaxSize()
                .focusRequester(keys)
                .onKeyEvent { session.onKey(it, host.onOpen, host.onSave, host.onBack, toggleFullscreen) }
                .focusable(),
        ) {
            if (tablet) {
                AnimatedVisibility(
                    visible = session.chromeVisible,
                    enter = expandVertically(MaterialTheme.motionScheme.defaultSpatialSpec()) + fadeIn(MaterialTheme.motionScheme.defaultEffectsSpec()),
                    exit = shrinkVertically(MaterialTheme.motionScheme.fastSpatialSpec()) + fadeOut(MaterialTheme.motionScheme.fastEffectsSpec()),
                ) {
                    TabletBar(session, host.onBack, host.onSave, menu)
                }
            }
            Row(Modifier.weight(1f).consumeWindowInsets(if (tablet && session.chromeVisible) WindowInsets.statusBarsAlways else WindowInsets(0))) {
                AnimatedVisibility(
                    visible = wide && session.panel,
                    enter = expandHorizontally(MaterialTheme.motionScheme.defaultSpatialSpec()) + fadeIn(MaterialTheme.motionScheme.defaultEffectsSpec()),
                    exit = shrinkHorizontally(MaterialTheme.motionScheme.fastSpatialSpec()) + fadeOut(MaterialTheme.motionScheme.fastEffectsSpec()),
                ) {
                    PanelPane(
                        panel,
                        session.shownTab,
                        onTab = { session.tab = it },
                        onJump = nav.jump,
                        onResult = session::showResult,
                        onAnnot = annotations::openAnnot,
                        onClose = { session.panel = false },
                    )
                }
                PageView(
                    session,
                    top = clearTop,
                    bottom = listBottom,
                    barsTop = if (tablet) 0.dp else statusBar,
                    barsBottom = navBottom,
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxHeight()
                        .then(if (tablet) Modifier else Modifier.nestedScroll(hideOnScroll)),
                ) {
                    val bottomBarClearance = if (tablet) {
                        if (search.showsToolbar) ToolbarClearance else 0.dp
                    } else if (!session.chromeVisible) {
                        0.dp
                    } else {
                        when (session.chromeMode) {
                            ChromeMode.Searching -> if (search.showsToolbar) ToolbarClearance else 0.dp
                            ChromeMode.Annotating -> if (annotations.activeOptionsKind != null) ToolbarClearance * 2 else ToolbarClearance
                            ChromeMode.Reading -> ToolbarClearance
                        }
                    }
                    val backPillBottom by animateDpAsState(
                        bottomInset + FloatingToolbarDefaults.ScreenOffset + bottomBarClearance,
                        MaterialTheme.motionScheme.defaultSpatialSpec(),
                        label = "backPillBottom",
                    )
                    val labels = session.labels
                    BackPill(
                        label = nav.history.lastOrNull()?.let { labels?.getOrNull(it.page) ?: stringResource(Res.string.page_short, it.page + 1) },
                        forwardLabel = nav.forwardHistory.lastOrNull()?.let { labels?.getOrNull(it.page) ?: stringResource(Res.string.page_short, it.page + 1) },
                        bottom = backPillBottom,
                        onBack = nav::back,
                        onForward = nav::forward,
                        onForget = nav::clearHistory,
                    )
                    if (tablet) {
                        ReaderSearchToolbar(
                            session = session,
                            toolbarModifier = Modifier.padding(bottom = bottomInset + FloatingToolbarDefaults.ScreenOffset),
                            modifier = Modifier.align(Alignment.BottomCenter),
                        )
                    } else {
                        PhoneChrome(
                            session = session,
                            bottomInset = bottomInset,
                            backPillBottom = backPillBottom,
                            statusBar = statusBar,
                            onBack = host.onBack,
                            onSave = host.onSave,
                            menu = menu,
                        )
                    }
                    AnnotationOverlays(
                        session = session,
                        tablet = tablet,
                        statusBar = statusBar,
                        bottomInset = bottomInset,
                    )
                }
            }
        }
        ReaderModals(
            session = session,
            host = host,
            panel = panel,
            window = window,
            sheetPanel = !wide && session.panel,
        )
    }
}

@Composable
private fun ReaderAnnotateTopBar(session: ReaderSession, tablet: Boolean, onSave: () -> Unit) {
    val annotations = session.annotations
    AnnotateTopBar(
        tool = annotations.tool,
        settings = session.settings,
        edits = session.opened.edits,
        canUndo = annotations.canUndo,
        canRedo = annotations.canRedo,
        canPaste = annotations.annotClip != null,
        onUndo = { annotations.undoOrRedo(false) },
        onRedo = { annotations.undoOrRedo(true) },
        onPaste = annotations::pasteAnnot,
        onAttachFile = { session.pickers.pickAttachment() },
        pendingAttachmentName = annotations.pendingAttachment?.name,
        onCancelAttachment = { annotations.pendingAttachment = null },
        onDone = if (tablet) null else annotations::stopAnnotating,
        showOverflowAttach = true,
        onSave = onSave,
    )
}

@Composable
private fun ReaderSearchToolbar(
    session: ReaderSession,
    toolbarModifier: Modifier,
    modifier: Modifier = Modifier,
) {
    ShownSearchToolbar(
        search = session.search,
        results = session.panel && session.shownTab == PanelTab.Results,
        onPrevious = { session.stepMatch(-1) },
        onNext = { session.stepMatch(1) },
        onResultsChange = {
            if (it) session.tab = PanelTab.Results
            session.panel = it
        },
        toolbarModifier = toolbarModifier,
        modifier = modifier,
    )
}

@Composable
private fun BoxScope.AnnotationOverlays(
    session: ReaderSession,
    tablet: Boolean,
    statusBar: Dp,
    bottomInset: Dp,
) {
    val annotations = session.annotations
    val settings = session.settings
    val motion = MaterialTheme.motionScheme
    val onSign: (() -> Unit)? = {
        annotations.settle()
        session.modal = ReaderModal.SignaturePicker
    }.takeIf { session.platform.signatures != null }
    val onPicture = {
        annotations.changingStampImage = null
        session.pickers.pickPicture()
    }

    if (tablet) {
        AnnotateOptionsBar(
            visible = annotations.annotating,
            kind = annotations.activeOptionsKind,
            tool = annotations.tool,
            settings = settings,
            picked = annotations.picked,
            selectedField = annotations.selectedField,
            polygonCorners = annotations.polygonDraft?.corners?.size ?: 0,
            fromTop = true,
            session = annotations,
            modifier = Modifier
                .align(Alignment.TopCenter)
                .padding(top = 12.dp, start = 16.dp, end = RightToolbarClearance),
        )
        AnimatedVisibility(
            visible = annotations.annotating,
            modifier = Modifier
                .align(Alignment.CenterEnd)
                .padding(top = 12.dp, bottom = bottomInset + 12.dp, end = FloatingToolbarDefaults.ScreenOffset),
            enter = slideInHorizontally(motion.defaultSpatialSpec()) { it } + fadeIn(motion.defaultEffectsSpec()),
            exit = slideOutHorizontally(motion.fastSpatialSpec()) { it } + fadeOut(motion.fastEffectsSpec()),
        ) {
            AnnotateMainToolbar(
                tool = annotations.tool,
                onTool = annotations::switchTool,
                settings = settings,
                onSign = onSign,
                onPicture = onPicture,
                onDone = annotations::stopAnnotating,
            )
        }
    } else {
        BoxWithConstraints(
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .padding(bottom = bottomInset + FloatingToolbarDefaults.ScreenOffset, start = 12.dp, end = 12.dp),
            contentAlignment = Alignment.BottomCenter,
        ) {
            val expandedBar = maxWidth >= 700.dp
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                AnnotateOptionsBar(
                    visible = annotations.annotating,
                    kind = annotations.activeOptionsKind,
                    tool = annotations.tool,
                    settings = settings,
                    picked = annotations.picked,
                    selectedField = annotations.selectedField,
                    polygonCorners = annotations.polygonDraft?.corners?.size ?: 0,
                    fromTop = false,
                    session = annotations,
                    showShapeKinds = expandedBar,
                )
                AnimatedVisibility(
                    visible = annotations.annotating,
                    enter = slideInVertically(motion.defaultSpatialSpec()) { it } + fadeIn(motion.defaultEffectsSpec()),
                    exit = slideOutVertically(motion.fastSpatialSpec()) { it } + fadeOut(motion.fastEffectsSpec()),
                ) {
                    PhoneAnnotateToolbar(
                        tool = annotations.tool,
                        onTool = annotations::switchTool,
                        settings = settings,
                        onSign = onSign,
                        onPicture = onPicture,
                        onShapeKind = annotations::setShapeKind,
                        expanded = expandedBar,
                    )
                }
            }
        }
    }
}

@Composable
private fun BoxScope.PhoneChrome(
    session: ReaderSession,
    bottomInset: Dp,
    backPillBottom: Dp,
    statusBar: Dp,
    onBack: () -> Unit,
    onSave: () -> Unit,
    menu: MenuActions,
) {
    val document = session.document
    val nav = session.nav
    val search = session.search
    val labels = session.labels
    val focusManager = LocalFocusManager.current
    val chromeVisible = session.chromeVisible
    var showMoreSheet by rememberSaveable { mutableStateOf(false) }

    StatusBarScrim(statusBar, chromeVisible)

    var pill by remember { mutableStateOf(false) }
    LaunchedEffect(session) {
        snapshotFlow { nav.currentPage.value }.drop(1).collectLatest {
            pill = true
            delay(PillTime)
            pill = false
        }
    }
    val pillBottom by animateDpAsState(
        if (nav.history.isEmpty() && nav.forwardHistory.isEmpty()) bottomInset + 16.dp else backPillBottom + ToolbarClearance,
        MaterialTheme.motionScheme.defaultSpatialSpec(),
        label = "pagePillBottom",
    )
    PagePill(
        text = {
            val page = nav.currentPage.value
            pageText(page, labels?.getOrNull(page), document.pageCount)
        },
        visible = { pill && !chromeVisible },
        bottom = pillBottom,
        onClick = { session.modal = ReaderModal.GoToPage },
    )

    val toolbarModifier = Modifier.padding(bottom = bottomInset + FloatingToolbarDefaults.ScreenOffset)
    val motion = MaterialTheme.motionScheme
    Chrome(
        chromeVisible,
        title = {
            AnimatedContent(
                targetState = session.chromeMode,
                transitionSpec = { fadeIn(motion.fastEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) },
                contentAlignment = Alignment.TopCenter,
                label = "topChrome",
            ) { mode ->
                when (mode) {
                    ChromeMode.Searching -> SearchTopBar(search, document.pageCount, onSubmit = { focusManager.clearFocus() })
                    ChromeMode.Annotating -> ReaderAnnotateTopBar(session, tablet = false, onSave = onSave)
                    ChromeMode.Reading -> ReaderTopBar(document.name, nav.chapter.value, session.opened.edits, onBack, onSave)
                }
            }
        },
    ) {
        AnimatedContent(
            targetState = session.chromeMode,
            transitionSpec = { fadeIn(motion.fastEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) },
            contentAlignment = Alignment.BottomCenter,
            label = "bottomChrome",
        ) { mode ->
            when (mode) {
                ChromeMode.Searching -> ReaderSearchToolbar(session, toolbarModifier)
                ChromeMode.Annotating -> {}
                ChromeMode.Reading -> {
                    val page = nav.currentPage.value
                    Toolbar(
                        page = page,
                        label = labels?.getOrNull(page),
                        pageCount = document.pageCount,
                        panel = session.panel,
                        onPanelChange = { session.panel = it },
                        onCounter = { session.modal = ReaderModal.GoToPage },
                        onSearch = { search.active = true },
                        onDisplay = { session.modal = ReaderModal.Display },
                        onAnnotate = if (document.isPdf) ({ session.annotations.annotating = true }) else null,
                        menu = menu,
                        onMore = { showMoreSheet = true },
                        modifier = toolbarModifier,
                    )
                }
            }
        }
    }
    if (showMoreSheet) {
        ReaderMoreSheet(
            actions = menu,
            withOpen = document.isPdf,
            onDismiss = { showMoreSheet = false },
        )
    }
}

@Composable
private fun TabletBar(
    session: ReaderSession,
    onBack: () -> Unit,
    onSave: () -> Unit,
    menu: MenuActions,
) {
    val document = session.document
    val nav = session.nav
    val search = session.search
    val focusManager = LocalFocusManager.current
    val motion = MaterialTheme.motionScheme
    AnimatedContent(
        targetState = session.chromeMode,
        transitionSpec = { fadeIn(motion.fastEffectsSpec()) togetherWith fadeOut(motion.fastEffectsSpec()) },
        label = "tabletBar",
    ) { mode ->
        when (mode) {
            ChromeMode.Searching -> SearchTopBar(search, document.pageCount, onSubmit = { focusManager.clearFocus() })
            ChromeMode.Annotating -> ReaderAnnotateTopBar(session, tablet = true, onSave = onSave)
            ChromeMode.Reading -> {
                val page = nav.currentPage.value
                TabletTopBar(
                    title = document.name,
                    chapter = nav.chapter.value,
                    edits = session.opened.edits,
                    page = pageText(page, session.labels?.getOrNull(page), document.pageCount),
                    sidebar = session.panel,
                    onSidebar = { session.panel = it },
                    onBack = onBack,
                    canGoForward = nav.canGoForward,
                    onForward = nav::forward,
                    onSave = onSave,
                    onCounter = { session.modal = ReaderModal.GoToPage },
                    onZoom = { nav.zoomStep(it) },
                    onSearch = { search.active = true },
                    onDisplay = { session.modal = ReaderModal.Display },
                    onAnnotate = if (document.isPdf) ({ session.annotations.annotating = true }) else null,
                    menu = menu,
                )
            }
        }
    }
}

@Composable
private fun ReaderModals(
    session: ReaderSession,
    host: ViewerHost,
    panel: PanelContent,
    window: WindowLayout,
    sheetPanel: Boolean,
) {
    val document = session.document
    val settings = session.settings
    val nav = session.nav
    val editor = session.editor
    val annotations = session.annotations
    val signatures = session.platform.signatures
    val dismiss = { session.modal = null }

    var installedFonts by remember(document) { mutableStateOf<List<InstalledFont>?>(null) }
    val documentFaces = remember(document) { DocumentFaces(document) }

    if (sheetPanel) {
        PanelSheet(
            panel,
            session.shownTab,
            onTab = { session.tab = it },
            onJump = nav.jump,
            onResult = session::showResult,
            onAnnot = annotations::openAnnot,
            onClose = { session.panel = false },
        )
    }

    when (val modal = session.modal) {
        null -> {}
        ReaderModal.GoToPage -> GoToPage(
            currentPage = nav.currentPage.value,
            pageCount = document.pageCount,
            labels = session.labels,
            outline = session.outline,
            autoFocusInput = window.isTablet,
            onGo = {
                dismiss()
                nav.jump(it, 0f)
            },
            onDismiss = dismiss,
        )
        ReaderModal.Display -> DisplaySheet(
            settings = settings,
            dark = session.dark,
            window = window,
            dual = nav.rows.isDual,
            flow = flowOf(settings, document.isReflowable, window),
            onFlow = { flow -> host.onUpdateSettings { if (document.isReflowable) it.copy(bookFlow = flow) else it.copy(pdfFlow = flow) } },
            onSettings = host.onUpdateSettings,
            showLinks = session.showLinks.takeUnless { document.isReflowable },
            onShowLinks = { session.showLinks = it },
            onRotate = if (document.isReflowable) null else session::rotateView,
            zoom = nav.zoom.zoom,
            onResetZoom = { nav.zoomStep(1 / nav.zoom.zoom) },
            onBookLayout = if (document.isReflowable) {
                { change ->
                    dismiss()
                    host.onBookLayout(change, positionOf(nav.list, nav.rows) ?: Position())
                }
            } else {
                null
            },
            onDismiss = dismiss,
        )
        ReaderModal.Properties -> PropertiesSheet(
            editor = editor,
            onSave = editor::setProperties.takeIf { document.isPdf },
            onDismiss = dismiss,
        )
        ReaderModal.Shortcuts -> ShortcutsDialog(onDismiss = dismiss)
        ReaderModal.About -> AboutDialog(onDismiss = dismiss)
        ReaderModal.ExportFormData -> host.onExportFormData?.let { exportForm ->
            ExportFormDataDialog(
                onExport = { format ->
                    dismiss()
                    exportForm(format)
                },
                onDismiss = dismiss,
            )
        }
        ReaderModal.SignaturePicker -> signatures?.let { sigs ->
            SignatureSheet(
                signatures = sigs,
                signatureInk = settings.signatureInk,
                onPick = {
                    dismiss()
                    annotations.placeSignature(it)
                },
                onDraw = { session.modal = ReaderModal.SignaturePad },
                onDismiss = dismiss,
            )
        }
        ReaderModal.SignaturePad -> signatures?.let { sigs ->
            val cantSave = stringResource(Res.string.cant_save_signature)
            SignaturePad(
                signatureInk = settings.signatureInk,
                onSave = { picture ->
                    dismiss()
                    session.scope.launch {
                        val signature = sigs.save(picture)
                        if (signature != null) annotations.placeSignature(signature) else session.platform.notify(cantSave)
                    }
                },
                onDismiss = dismiss,
            )
        }
        ReaderModal.ConfirmRedactions -> ApplyRedactionsDialog(onApply = annotations::applyRedactions, onDismiss = dismiss)
        ReaderModal.RedactOverlayText -> RedactOverlayTextDialog(
            initialText = annotations.picked?.takeIf { it.annotType == Annot.REDACT }?.overlayText ?: settings.redactOverlayText,
            onSave = { text ->
                dismiss()
                annotations.updateRedactOverlayText(text)
            },
            onDismiss = dismiss,
        )
        is ReaderModal.ConfirmLink -> ConfirmLink(
            uri = modal.uri,
            onOpen = {
                dismiss()
                session.openLink(modal.uri)
            },
            onDismiss = dismiss,
        )
        is ReaderModal.Crop -> CropSheet(
            document = document,
            page = modal.page,
            busy = editor.cropBusy,
            onCrop = editor::crop,
            onDismiss = { if (!editor.cropBusy) dismiss() },
        )
        is ReaderModal.Tools -> host.toolsHost?.let { toolsHost ->
            val readerTools = remember(session, settings.ocrLanguage) {
                ReaderToolsCallbacks(
                    onCropMargins = { session.modal = ReaderModal.Crop(nav.currentPage.value) },
                    onJump = { page, y -> nav.jump(page, y) },
                    onNumberPages = editor::setPageNumbering,
                    onRemoveNumbering = editor::removePageNumbering,
                    onRecognizeText = editor::recognizeText,
                    onRemoveRecognizedText = editor::removeRecognizedText,
                    ocrLanguage = settings.ocrLanguage,
                )
            }
            ToolsSheet(
                opened = session.opened,
                currentPage = modal.target.page ?: nav.currentPage.value,
                progress = host.toolProgress(),
                host = toolsHost,
                reader = readerTools,
                initialTool = modal.target.tool,
                onDismiss = {
                    dismiss()
                    host.onToolsClosed()
                },
            )
        }
        is ReaderModal.Note -> {
            val note = modal.noting
            val revision = session.opened.edits.revision(note.page)
            val replies by produceState(emptyList<Annot>(), note.page, note.id, revision) {
                value = threadOf(document.annots(note.page), note.id)
            }
            NoteSheet(
                note,
                replies,
                onSave = { text, reply -> editor.saveNote(note, text, reply) },
                onDelete = {
                    dismiss()
                    editor.deleteAnnot(note.page, note.id)
                },
                onDismiss = dismiss,
            )
        }
        is ReaderModal.WriteText -> {
            val writing = modal.writing
            TextSheet(
                writing,
                onSave = { text, font, size, color -> editor.saveFreeText(writing, text, font, size, color) },
                onDelete = {
                    dismiss()
                    editor.deleteAnnot(writing.page, writing.id)
                },
                onDismiss = dismiss,
            )
        }
        is ReaderModal.BookmarkName -> BookmarkNameDialog(
            naming = modal.naming,
            onDone = { editor.nameBookmark(modal.naming, it) },
            onDismiss = dismiss,
        )
        is ReaderModal.EditText -> {
            val editing = modal.editing
            LaunchedEffect(document) {
                if (installedFonts == null) installedFonts = document.fontFamilies()
            }
            EditTextSheet(
                editing = editing,
                fonts = installedFonts.orEmpty(),
                documentFaces = documentFaces,
                onSave = { text, styles, alignment, spacing ->
                    dismiss()
                    val font = styles?.firstNotNullOfOrNull { it.family }
                    val color = styles?.firstNotNullOfOrNull { it.color }
                    if (font != null || color != null) {
                        host.onUpdateSettings { it.copy(freeTextFont = font ?: it.freeTextFont, freeTextColor = color ?: it.freeTextColor) }
                    }
                    editor.retype(editing, text, styles, alignment, spacing)
                },
                onDismiss = dismiss,
            )
        }
        is ReaderModal.AddWholeFont -> modal.retype.font?.let { font ->
            AddWholeFontDialog(
                font = font,
                onAdd = {
                    dismiss()
                    editor.retypeAddingFont(modal.retype)
                },
                onDismiss = dismiss,
            )
        }
        is ReaderModal.FillChoice -> ChoicePickerSheet(
            filling = modal.choice,
            onSelect = { value -> editor.saveChoice(modal.choice, value) },
            onDismiss = dismiss,
        )
        is ReaderModal.FieldProps -> FieldPropertiesSheet(
            editing = modal.editing,
            onSave = { props -> editor.saveFieldProperties(modal.editing, props) },
            onDelete = {
                dismiss()
                annotations.selectedField = null
                editor.deleteAnnot(modal.editing.field.page, modal.editing.field.annot.id)
            },
            onDismiss = dismiss,
        )
        is ReaderModal.AddLink -> AddLinkDialog(
            selection = modal.selection,
            onAdd = { uri ->
                dismiss()
                annotations.addLinksToSelection(modal.selection, uri)
            },
            onDismiss = dismiss,
        )
        is ReaderModal.PageAttachment -> PageAttachmentSheet(
            viewing = modal.viewing,
            onSave = {
                dismiss()
                editor.saveAttachment(modal.viewing.info)
            },
            onDelete = { editor.deletePageAttachment(modal.viewing) },
            onDismiss = dismiss,
        )
    }
}

@Composable
private fun menuActions(
    session: ReaderSession,
    host: ViewerHost,
    onExportFormData: (() -> Unit)?,
    onImportFormData: (() -> Unit)?,
    isTablet: Boolean,
): MenuActions {
    val document = session.document
    return MenuActions(
        open = host.onOpen,
        saveCopy = host.onSaveCopy.takeIf { document.isPdf },
        share = host.onShare,
        print = rememberPrint()?.let { print -> { print(document) } },
        organize = session.organize,
        exportFormData = onExportFormData,
        importFormData = onImportFormData,
        tools = if (host.toolsHost != null) ({ session.modal = ReaderModal.Tools(ToolsTarget()) }) else null,
        actualSize = { session.nav.zoomStep(1 / session.nav.zoom.zoom) }.takeIf { abs(session.nav.zoom.zoom - 1f) > 0.01f },
        properties = { session.modal = ReaderModal.Properties },
        shortcuts = { session.modal = ReaderModal.Shortcuts }.takeIf { isTablet },
        about = { session.modal = ReaderModal.About },
    )
}

/** Resolves effective [Flow] for fixed-layout or reflowable documents on [window]. */
internal fun flowOf(settings: Settings, reflowable: Boolean, window: WindowLayout): Flow =
    if (reflowable) settings.bookFlow ?: if (window.isPhone) Flow.Paged else Flow.Continuous else settings.pdfFlow
