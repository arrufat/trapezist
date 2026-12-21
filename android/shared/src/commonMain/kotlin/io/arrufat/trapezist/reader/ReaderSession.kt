package io.arrufat.trapezist.reader

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.Stable
import androidx.compose.runtime.State
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.Platform
import io.arrufat.trapezist.ViewerHost
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.Layer
import io.arrufat.trapezist.core.Link
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.Shape
import io.arrufat.trapezist.core.SignatureInfo
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.resources.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import kotlinx.io.IOException
import org.jetbrains.compose.resources.getString

/** Active top/bottom chrome mode for the reader. */
internal enum class ChromeMode { Reading, Searching, Annotating }

/** Target when opening the Tools sheet: an optional [tool] and starting [page]. */
internal class ToolsTarget(val tool: ToolId? = null, val page: Int? = null)

internal class SignatureList(val items: List<SignatureInfo> = emptyList(), val checking: Boolean = false)

/**
 * Coordinates the open document session across [nav], [editor], [annotations], [search], and [modal].
 */
@Stable
internal class ReaderSession(
    val opened: Opened,
    val scope: CoroutineScope,
    val platform: Platform,
    val search: SearchState,
    val nav: ReaderNavigation,
    val editor: DocumentEditor,
    val annotations: AnnotationSession,
    val pickers: ReaderPickers,
    private val settingsState: State<Settings>,
    private val darkState: State<Boolean>,
    private val keepsChromeState: State<Boolean>,
    private val rotateByState: State<(Int) -> Unit>,
    private val outlineState: State<List<OutlineItem>?>,
    private val layersState: State<List<Layer>>,
    private val labelsState: State<List<String?>?>,
    private val hasFormFieldsState: State<Boolean>,
    private val signaturesState: State<SignatureList>,
    chromeState: MutableState<Boolean>,
    panelState: MutableState<Boolean>,
    tabState: MutableState<PanelTab>,
    modalState: MutableState<ReaderModal?>,
) {
    val document get() = opened.document
    val settings: Settings get() = settingsState.value
    val dark: Boolean get() = darkState.value
    val keepsChrome: Boolean get() = keepsChromeState.value
    val outline: List<OutlineItem>? get() = outlineState.value
    val layers: List<Layer> get() = layersState.value
    val labels: List<String?>? get() = labelsState.value
    val hasFormFields: Boolean get() = hasFormFieldsState.value
    val signatures: List<SignatureInfo> get() = signaturesState.value.items
    val signaturesChecking: Boolean get() = signaturesState.value.checking

    var chrome by chromeState
    var panel by panelState
    var tab by tabState
    var modal by modalState

    /** Highlights all link bounding boxes on fixed-layout pages. */
    var showLinks by mutableStateOf(false)

    /** Explicit top-bar hide toggle (`Ctrl+H`) on tablet/desktop. */
    var chromeHidden by mutableStateOf(false)

    val chromeMode: ChromeMode
        get() = when {
            search.active -> ChromeMode.Searching
            annotations.annotating -> ChromeMode.Annotating
            else -> ChromeMode.Reading
        }

    val chromeVisible: Boolean
        get() = if (keepsChrome) !chromeHidden || search.active || annotations.annotating else chrome || search.active || annotations.annotating

    fun toggleChrome() {
        if (keepsChrome) chromeHidden = !chromeHidden else chrome = !chrome
    }

    fun rotateView(degrees: Int) = rotateByState.value(degrees)

    val shownTab: PanelTab
        get() = when {
            tab == PanelTab.Results && !search.active -> PanelTab.Contents
            tab == PanelTab.Signatures && signatures.isEmpty() -> PanelTab.Contents
            else -> tab
        }

    val canDismiss: Boolean
        get() = annotations.pendingAttachment != null ||
            annotations.areaSelection != null ||
            annotations.imageHit != null ||
            annotations.selection != null ||
            annotations.polygonDraft != null ||
            annotations.placing != null ||
            annotations.selectedField != null ||
            annotations.picked != null ||
            search.active ||
            annotations.annotating

    /** Dismisses the innermost active overlay, search, or annotation mode; returns `false` if none. */
    fun dismiss(): Boolean {
        when {
            annotations.pendingAttachment != null -> annotations.pendingAttachment = null
            annotations.areaSelection != null -> annotations.areaSelection = null
            annotations.imageHit != null -> annotations.imageHit = null
            annotations.selection != null -> annotations.selection = null
            annotations.polygonDraft != null -> annotations.polygonDraft = null
            annotations.placing != null -> annotations.endPlacing(false)
            annotations.selectedField != null -> {
                annotations.selectedField = null
                annotations.radioJoin = null
            }
            annotations.picked != null -> annotations.picked = null
            search.active -> search.close()
            annotations.annotating -> annotations.stopAnnotating()
            else -> return false
        }
        return true
    }

    val organize: (() -> Unit)? = if (opened.document.isPdf) {
        { editor.openOrganize(nav.currentPage.value) }
    } else {
        null
    }

    fun showResult(index: Int) {
        search.select(index)?.let(nav::showMatch)
    }

    fun stepMatch(by: Int) {
        search.step(by)?.let(nav::showMatch)
    }

    fun openLink(uri: String) {
        if (!platform.openUri(uri)) scope.launch { platform.notify(getString(Res.string.no_app_for_link)) }
    }

    private fun openLinkTarget(link: Link) {
        val uri = link.uri
        when {
            uri == null -> nav.jump(link.page, link.y)
            isSafe(uri) -> openLink(uri)
            else -> modal = ReaderModal.ConfirmLink(uri)
        }
    }

    /** Handles a single tap on the page viewport. */
    fun tap(at: Offset) {
        val pendingFile = annotations.pendingAttachment
        if (pendingFile != null) {
            scope.launch {
                val point = pagePointAt(nav.rows, nav.list, nav.zoom, at) ?: return@launch
                annotations.pendingAttachment = null
                editor.editPage(point.page) {
                    document.addAttachmentIcon(point.page, point.x, point.y, pendingFile.name, pendingFile.bytes)
                }
            }
            return
        }
        if (annotations.annotating && annotations.tool == Tool.Shape && settings.shapeKind == Shape.Polygon) {
            scope.launch { annotations.handlePolygonTap(at) }
            return
        }
        if (annotations.areaSelection != null || annotations.imageHit != null) {
            annotations.areaSelection = null
            annotations.imageHit = null
            return
        }
        if (annotations.selection != null || annotations.filling != null) {
            annotations.selection = null
            return
        }
        if (annotations.placing != null) {
            annotations.endPlacing(true)
            annotations.picked = null
            return
        }
        if (!annotations.annotating && annotations.picked != null) {
            annotations.picked = null
            return
        }
        scope.launch { handleTap(at) }
    }

    private suspend fun handleTap(at: Offset) {
        val point = pagePointAt(nav.rows, nav.list, nav.zoom, at)
        if (point == null) {
            annotations.picked = null
            annotations.selectedField = null
            if (!nav.turnAt(at) && !keepsChrome) chrome = !chrome
            return
        }
        val annots = if (document.isPdf) document.annots(point.page) else emptyList()

        if (annotations.annotating && annotations.tool == Tool.EditText) {
            annotations.picked = null
            val block = try {
                document.textBlockAt(point.page, point.x, point.y)
            } catch (_: IOException) {
                null
            }
            if (block != null) {
                modal = ReaderModal.EditText(EditingText(point.page, block))
            } else {
                platform.notify(getString(Res.string.edit_text_none_here))
            }
            return
        }

        if (annotations.annotating && annotations.tool == Tool.FormField) {
            annotations.picked = null
            val existing = fieldAt(annots, point, includeAll = true)
            if (existing != null) {
                val alreadySelected = annotations.selectedField?.page == existing.page && annotations.selectedField?.annot?.id == existing.annot.id
                annotations.selectedField = existing
                if (existing.annot.widget == Annot.WIDGET_RADIO) annotations.radioJoin = existing.page to existing.annot.id
                if (alreadySelected) annotations.openFieldProperties(existing)
            } else {
                annotations.selectedField = null
                annotations.radioJoin = null
            }
            return
        }

        val opens = annotations.tool.opens
        if (annotations.annotating && opens != null) {
            annotations.picked = null
            val hit = annotAt(annots, point, nav.density)?.takeIf { it.annot.type == opens }
            modal = when (opens) {
                Annot.FREE_TEXT -> ReaderModal.WriteText(
                    hit?.annot?.writing(hit.page) ?: settings.let {
                        Writing(point.page, 0, point.x, point.y - it.freeTextSize * 0.6f, "", it.freeTextFont, it.freeTextSize, it.freeTextColor)
                    },
                )
                Annot.CARET -> ReaderModal.Note(
                    hit?.annot?.noting(hit.page) ?: Noting(
                        page = point.page,
                        id = 0,
                        text = "",
                        x = point.x - CaretIcon / 2,
                        y = point.y - CaretIcon / 2,
                        isNote = false,
                        isCaret = true,
                        color = settings.caretColor,
                    ),
                )
                else -> ReaderModal.Note(
                    hit?.annot?.noting(hit.page) ?: Noting(
                        page = point.page,
                        id = 0,
                        text = "",
                        x = point.x - NoteIcon / 2,
                        y = point.y - NoteIcon / 2,
                        isNote = true,
                        color = settings.noteColor,
                    ),
                )
            }
            return
        }

        val field = if (document.isPdf && (!annotations.annotating || annotations.tool == Tool.Select)) fieldAt(annots, point) else null
        if (field != null) {
            when (field.annot.widget) {
                Annot.WIDGET_TEXT -> {
                    revealField(nav.list, nav.rows, nav.zoom, field)
                    annotations.filling = field
                }
                Annot.WIDGET_CHOICE -> {
                    editor.tryEdit {
                        val props = document.fieldProps(field.page, field.annot.id)
                        modal = ReaderModal.FillChoice(ChoiceFilling(field, props))
                    }
                }
                else -> {
                    editor.edit {
                        document.toggle(field.page, field.annot.id)
                        // Radio groups can span multiple pages.
                        val changed = Changed(field.page.takeIf { field.annot.widget == Annot.WIDGET_CHECKBOX })
                        opened.edits.apply(changed)
                    }
                }
            }
            return
        }

        if (!annotations.annotating) {
            linkAt(document, point)?.let {
                openLinkTarget(it)
                return
            }
        }

        val hit = if (document.isPdf) annotAt(annots, point, nav.density) else null
        when {
            hit == null -> {
                annotations.picked = null
                annotations.selectedField = null
                if (annotations.annotating) {
                    linkAt(document, point)?.let {
                        openLinkTarget(it)
                        return
                    }
                }
                if (!nav.turnAt(at) && !keepsChrome) chrome = !chrome
            }
            hit.annot.type == Annot.FILE_ATTACHMENT -> {
                annotations.picked = null
                editor.openAttachmentAnnot(hit.page, hit.annot.id)
            }
            hit.annot.type == Annot.STAMP -> hit.annot.let {
                val aspect = (it.x1 - it.x0) / (it.y1 - it.y0)
                if (aspect > 0) annotations.placing = Placing(hit.page, it.id, null, it.rect, aspect, document.pageSizes[hit.page])
                annotations.picked = it.picked(hit.page)
            }
            hit.annot.type == Annot.NOTE || hit.annot.type == Annot.CARET -> {
                val alreadyPicked = annotations.picked?.page == hit.page && annotations.picked?.id == hit.annot.id
                if (annotations.annotating && !alreadyPicked) {
                    annotations.picked = hit.annot.picked(hit.page)
                } else {
                    annotations.picked = null
                    modal = ReaderModal.Note(hit.annot.noting(hit.page))
                }
            }
            hit.annot.type == Annot.FREE_TEXT -> {
                val alreadyPicked = annotations.picked?.page == hit.page && annotations.picked?.id == hit.annot.id
                if (annotations.annotating && !alreadyPicked) {
                    annotations.picked = hit.annot.picked(hit.page)
                } else {
                    annotations.picked = null
                    modal = ReaderModal.WriteText(hit.annot.writing(hit.page))
                }
            }
            else -> annotations.picked = annotations.selectAnnotWithExtras(hit.page, hit.annot)
        }
    }

    fun panelContent(
        onRemoveLatestSignature: (() -> Unit)?,
        onExtractPage: (page: Int) -> Unit,
        onInsertPagesAt: (at: Int) -> Unit,
    ): PanelContent = PanelContent(
        outline = outline,
        labels = labels,
        page = nav.currentPage.value,
        sizes = document.pageSizes,
        thumbnails = opened.thumbnails,
        edits = opened.edits,
        dark = dark,
        search = search.takeIf { it.active },
        annots = document::annots.takeIf { document.isPdf },
        onOrganize = organize,
        bookmarks = editor.bookmarks,
        layers = layers,
        onToggleLayer = editor::toggleLayer,
        signatures = signatures,
        signaturesChecking = signaturesChecking,
        onRemoveLatestSignature = onRemoveLatestSignature,
        pageMenu = if (document.isPdf) {
            PageMenuActions(
                onRotateLeft = { editor.rotateSinglePage(it, -90) },
                onRotateRight = { editor.rotateSinglePage(it, 90) },
                onDelete = editor::deleteSinglePage,
                onCrop = { page -> modal = ReaderModal.Crop(page) },
                onNumberFromHere = { page -> modal = ReaderModal.Tools(ToolsTarget(ToolId.NumberPages, page)) },
                onExtract = onExtractPage,
                onInsertHere = { page -> onInsertPagesAt(page + 1) },
                onOrganize = editor::openOrganize,
            )
        } else {
            null
        },
    )
}

/** Creates and remembers a [ReaderSession] for [opened], preserving saveable state across recreation. */
@Composable
internal fun rememberReaderSession(
    opened: Opened,
    settings: Settings,
    rows: Rows,
    host: ViewerHost,
    fitsPage: Boolean,
    paged: Boolean,
    rightToLeft: Boolean,
    tablet: Boolean,
    clearTopPx: Int,
    clearBottomTabletPx: Int,
    clearBottomToolbarPx: Int,
    onRotateBy: (Int) -> Unit,
): ReaderSession {
    val resumed = remember(opened) { opened.annotating.also { opened.annotating = null } }
    val scope = rememberCoroutineScope()
    val platform = LocalPlatform.current
    val search = rememberSaveable(saver = SearchState.Saver) { SearchState() }
    val zoom = rememberSaveable(saver = ZoomState.Saver) { ZoomState().apply { this.paged = paged } }
    val history = rememberSaveable(saver = HistorySaver) { mutableStateListOf() }
    val forwardHistory = rememberSaveable(saver = HistorySaver) { mutableStateListOf() }
    val anchor = rememberSaveable(stateSaver = PositionSaver) { mutableStateOf(opened.start) }
    val chrome = rememberSaveable { mutableStateOf(true) }
    val panel = rememberSaveable { mutableStateOf(false) }
    val tab = rememberSaveable { mutableStateOf(PanelTab.Contents) }
    val modal = rememberSaveable(stateSaver = ReaderModal.Saver) { mutableStateOf(null) }
    val annotating = rememberSaveable { mutableStateOf(resumed != null) }
    val tool = rememberSaveable { mutableStateOf(resumed ?: Tool.Marker) }
    val stylusSeen = rememberSaveable { mutableStateOf(false) }

    val clearBottomPx = if (tablet && !search.showsToolbar) clearBottomTabletPx else clearBottomToolbarPx
    val metricsState = rememberUpdatedState(
        ViewportMetrics(
            rows = rows,
            fitsPage = fitsPage,
            paged = paged,
            rightToLeft = rightToLeft,
            density = LocalDensity.current.density,
            clearTop = clearTopPx,
            clearBottom = clearBottomPx,
            haptics = LocalHapticFeedback.current,
        ),
    )
    val settingsState = rememberUpdatedState(settings)
    val darkState = rememberUpdatedState(settings.dark ?: isSystemInDarkTheme())
    val hostState = rememberUpdatedState(host)
    val keepsChromeState = rememberUpdatedState(tablet)
    val rotateByState = rememberUpdatedState(onRotateBy)

    val document = opened.document
    val outlineState = produceState<List<OutlineItem>?>(null, document, opened.edits.outlineChanges) {
        value = document.outline()
    }
    val layersState = produceState(emptyList<Layer>(), document, opened.edits.layerChanges) {
        value = if (!document.isPdf) emptyList() else try {
            document.layers()
        } catch (_: IOException) {
            emptyList()
        }
    }
    val labelsState = produceState<List<String?>?>(null, document, opened.edits.changes) {
        value = document.pageLabels()
    }
    val hasFormFieldsState = produceState(false, document, opened.edits.changes) {
        value = if (!document.isPdf) false else try {
            document.hasFormFields()
        } catch (_: IOException) {
            false
        }
    }
    val signaturesState = produceState(SignatureList(), document) {
        val listed = if (!document.isPdf) emptyList() else try {
            document.signatures()
        } catch (_: IOException) {
            emptyList()
        }
        if (listed.isEmpty()) return@produceState
        value = SignatureList(listed, checking = true)
        val checked = try {
            document.checkedSignatures()
        } catch (_: IOException) {
            null
        }
        value = SignatureList(checked?.takeIf { it.size == listed.size } ?: listed, checking = false)
    }

    val session = remember(opened) {
        val pickers = ReaderPickers()
        val list = LazyListState(rows.rowOf(anchor.value.page))
        val nav = ReaderNavigation(
            document = document,
            scope = scope,
            list = list,
            zoom = zoom,
            history = history,
            forwardHistory = forwardHistory,
            anchorState = anchor,
            metricsState = metricsState,
            outlineState = outlineState,
        )
        lateinit var annotations: AnnotationSession
        val editor = DocumentEditor(
            opened = opened,
            scope = scope,
            platform = platform,
            nav = nav,
            hostState = hostState,
            outlineState = outlineState,
            labelsState = labelsState,
            pickers = pickers,
            showModal = { modal.value = it },
            onSettle = { annotations.settle() },
            activeToolIfAnnotating = { annotations.tool.takeIf { annotations.annotating } },
        )
        annotations = AnnotationSession(
            editor = editor,
            nav = nav,
            scope = scope,
            platform = platform,
            settingsState = settingsState,
            hostState = hostState,
            pickers = pickers,
            showModal = { modal.value = it },
            annotatingState = annotating,
            toolState = tool,
            stylusSeenState = stylusSeen,
        )
        ReaderSession(
            opened = opened,
            scope = scope,
            platform = platform,
            search = search,
            nav = nav,
            editor = editor,
            annotations = annotations,
            pickers = pickers,
            settingsState = settingsState,
            darkState = darkState,
            keepsChromeState = keepsChromeState,
            rotateByState = rotateByState,
            outlineState = outlineState,
            layersState = layersState,
            labelsState = labelsState,
            hasFormFieldsState = hasFormFieldsState,
            signaturesState = signaturesState,
            chromeState = chrome,
            panelState = panel,
            tabState = tab,
            modalState = modal,
        )
    }
    LaunchedEffect(zoom, paged) { if (zoom.paged != paged) zoom.paged = paged }
    LaunchedEffect(session, rows) { session.annotations.follow() }
    return session
}
