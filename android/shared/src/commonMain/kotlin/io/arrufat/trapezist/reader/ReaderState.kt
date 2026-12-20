package io.arrufat.trapezist.reader

import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animate
import androidx.compose.animation.core.spring
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.MutableState
import androidx.compose.runtime.Stable
import androidx.compose.runtime.State
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.hapticfeedback.HapticFeedback
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.PickedFile
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.Platform
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.AttachmentInfo
import io.arrufat.trapezist.core.BookmarkEdit
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.FieldKind
import io.arrufat.trapezist.core.FieldProps
import io.arrufat.trapezist.core.Layer
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.NumberStyle
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.core.Shape
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.SignatureInfo
import io.arrufat.trapezist.core.Size
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.core.TextWrap
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.io.IOException
import org.jetbrains.compose.resources.getPluralString
import org.jetbrains.compose.resources.getString

/** A note's or caret's icon size in points, as the core makes it */
private const val NoteIcon = 20f
private const val CaretIcon = 16f

/** How long the pen rests before its strokes become a drawing, in milliseconds */
private const val PenRest = 1000L

/** How long a drawing just added stays over its page, until the page shows it */
private const val SketchFade = 600L

/** What the reader's bars are given to */
internal enum class ChromeMode { Reading, Searching, Annotating }

internal class DrawSession(
    var resting: Job? = null,
    var strokeOn: Placement? = null,
    var marked: Pair<Offset, Offset>? = null,
)

/** What the PDF tools sheet opens on: a [tool] at a [page] (as "Number from here"), or its list at the page read */
internal class ToolsTarget(val tool: ToolId? = null, val page: Int? = null)

/** What a reader's owner does for it */
internal class ReaderActions(
    val onUpdateSettings: ((Settings) -> Settings) -> Unit,
    val onOrganize: (page: Int) -> Unit,
    /**
     * The pages themselves changed, as an undo of organizing them: read them anew from there,
     * annotating on with the tool given
     */
    val onPagesChanged: (Position, Tool?) -> Unit,
)

/**
 * Everything a reader keeps about the document on screen and what is being done to it, and the
 * edits it makes. Fields marked as such are given again on each composition.
 */
@Stable
internal class ReaderState(
    val opened: Opened,
    val scope: CoroutineScope,
    val platform: Platform,
    val list: LazyListState,
    val zoom: ZoomState,
    val search: SearchState,
    val history: History,
    val forwardHistory: History,
    chrome: MutableState<Boolean>,
    anchor: MutableState<Position>,
    panel: MutableState<Boolean>,
    tab: MutableState<PanelTab>,
    goTo: MutableState<Boolean>,
    display: MutableState<Boolean>,
    confirming: MutableState<String?>,
    annotating: MutableState<Boolean>,
    tool: MutableState<Tool>,
    signing: MutableState<Boolean>,
    signingPad: MutableState<Boolean>,
    stylusSeen: MutableState<Boolean>,
) {
    val document get() = opened.document

    var chrome by chrome
    /** Where reading is, as a page, so it's kept when the rows change */
    var anchor by anchor
    var panel by panel
    var tab by tab
    var goTo by goTo
    var display by display
    /** A link to something other than the web or mail, waiting to be confirmed */
    var confirming by confirming
    var annotating by annotating
    var tool by tool
    var signing by signing
    var signingPad by signingPad
    /** Once a stylus has drawn, fingers only scroll and zoom for pen strokes */
    var stylusSeen by stylusSeen

    var selection by mutableStateOf<Selection?>(null)
    var dragging by mutableStateOf(false)
    var picked by mutableStateOf<Picked?>(null)
    var noting by mutableStateOf<Noting?>(null)

    /** Text being written on a page, or changed */
    var writing by mutableStateOf<Writing?>(null)

    /** A bookmark being named */
    var naming by mutableStateOf<Naming?>(null)

    /** A PDF's bookmarks, as its contents edit them */
    val bookmarks: BookmarkActions? = if (!opened.document.isPdf) null else BookmarkActions(
        add = ::addBookmark,
        can = { index -> opened.document.bookmarkEdits(index) },
        edit = { index, edit ->
            if (edit == BookmarkEdit.Rename) {
                outline?.getOrNull(index)?.let { naming = Naming(index, it.title) }
            } else {
                editOutline { opened.document.editBookmark(index, edit) }
            }
        },
        last = { lastBookmark },
    )

    /** Where the last bookmark added or edited went */
    private var lastBookmark by mutableStateOf<Int?>(null)

    /** Asks the name of a bookmark at the line atop the view, or its page's top if that's above it */
    fun addBookmark() {
        if (!document.isPdf) return
        val page = currentPage.value
        val top = placementOf(rows, list, zoom, page)?.toPoints(Offset(0f, clearTop.toFloat()))?.y ?: 0f
        val label = labels.pageLabel(page)
        val y = top.coerceIn(0f, document.pageSizes[page].height)
        scope.launch { naming = Naming(-1, getString(Res.string.page_named, label), page, y) }
    }

    fun nameBookmark(naming: Naming, title: String) {
        this.naming = null
        editOutline {
            if (naming.index < 0) {
                document.addBookmark(title, naming.page, naming.y)
            } else {
                document.editBookmark(naming.index, BookmarkEdit.Rename, title)
            }
        }
    }

    private fun editOutline(block: suspend () -> Int) = edit {
        lastBookmark = block()
        opened.edits.apply(Changed(null, outline = true))
    }

    var filling by mutableStateOf<Listed?>(null)
    var fillingChoice by mutableStateOf<ChoiceFilling?>(null)
    var placing by mutableStateOf<Placing?>(null)

    /** A shape, redaction, area selection, or form field box being dragged out */
    var draft by mutableStateOf<Draft?>(null)

    /** Tap-to-place polygon corners in progress */
    var polygonDraft by mutableStateOf<PolygonDraft?>(null)

    /** Completed Select Area box waiting for Copy/Save/Redact/Table actions */
    var areaSelection by mutableStateOf<AreaSelection?>(null)

    /** Form field selected in [Tool.FormField] mode */
    var selectedField by mutableStateOf<Listed?>(null)

    /** Radio button group to join when creating the next radio button */
    var radioJoin: Pair<Int, Int>? = null

    /** Form field whose properties sheet is open */
    var editingFieldProps by mutableStateOf<FieldPropsEditing?>(null)

    /** PDF page text block being edited via [Tool.EditText] */
    var editingText by mutableStateOf<EditingText?>(null)

    /** Retyped text waiting for the user to agree to add a font whole */
    var addingWholeFont by mutableStateOf<PendingRetype?>(null)

    /** Selected text waiting for a URL in [AddLinkDialog] */
    var linkingSelection by mutableStateOf<Selection?>(null)

    /** Embedded image long-pressed for Copy Image / Save Image */
    var imageHit by mutableStateOf<EmbeddedImageHit?>(null)

    /** Page-level FileAttachment annotation tapped to view/save/delete */
    var viewingAttachment by mutableStateOf<PageAttachmentViewing?>(null)

    /** Dialog editing redaction overlay text */
    var editingRedactOverlay by mutableStateOf(false)

    /** Stamp (page, id) awaiting replacement image from [pickPicture] */
    var changingStampImage: Pair<Int, Int>? = null

    /** Serialized annotation on the internal clipboard (`copyAnnot` / `pasteAnnot`) */
    var annotClip by mutableStateOf<ByteArray?>(null)

    /** Asks for a picture to put on the page in view (or replace a selected stamp) */
    var pickPicture: () -> Unit = {}

    /** File picked to pin as a page-level FileAttachment annotation on next tap */
    var pendingAttachment by mutableStateOf<PickedFile?>(null)

    /** Launches the file picker to attach a file onto a PDF page */
    var pickAttachment: () -> Unit = {}

    /** Saves raw bytes with a suggested filename and MIME type */
    var saveBytes: (name: String, mimeType: String, bytes: ByteArray) -> Unit = { _, _, _ -> }

    /** Asking whether to apply the redaction marks */
    var confirmingRedactions by mutableStateOf(false)

    /** Strokes since the pen last rested */
    var sketch by mutableStateOf<Sketch?>(null)
    /** Strokes added but not yet drawn by the page */
    val added = mutableStateListOf<Sketch>()
    val drawSession = DrawSession()

    /** Where a handle is dragged to, the latest only */
    val drags = Channel<Pair<Boolean, Offset>>(Channel.CONFLATED)
    val marking = Channel<Pair<Offset, Offset>>(Channel.CONFLATED)
    val erasing = Channel<Offset>(Channel.UNLIMITED)

    /** One edit at a time, so each sees the ids the last one left */
    private val editing = Mutex()

    // Given on each composition; state, so what reads them follows them
    var rows by mutableStateOf(Rows(emptyList(), dual = false, coverAlone = true))
    var settings by mutableStateOf(Settings())
    var actions: ReaderActions? = null
    var density = 1f
    var dark by mutableStateOf(false)
    /** Pages fit whole, not just their width */
    var fitsPage by mutableStateOf(false)
    /** A row a screen, swiped across */
    var paged: Boolean
        get() = zoom.paged
        set(value) {
            zoom.paged = value
        }
    var rightToLeft by mutableStateOf(false)
    lateinit var haptics: HapticFeedback
    var outline by mutableStateOf<List<OutlineItem>?>(null)
    var labels by mutableStateOf<List<String?>?>(null)
    /** Pixels the bars cover at the top and bottom, to show what's found clear of them */
    var clearTop = 0
    var clearBottom = 0

    val currentPage: State<Int> = derivedStateOf { centerPage(list, rows) }

    /** The outline's headings in reading order */
    private val marks by derivedStateOf { outline?.sortedWith(compareBy({ it.page }, { it.y })) }

    /**
     * The outline's last heading reached, as the desktop's subtitle: on the pages turned to, or
     * above the line a third down the view while scrolling
     */
    val chapter: State<String?> = derivedStateOf {
        val marks = marks
        if (marks.isNullOrEmpty()) return@derivedStateOf null
        val page: Int
        val y: Float
        if (paged) {
            page = rows.pages(centerRow(list).coerceIn(0, maxOf(rows.rowCount - 1, 0))).last
            y = Float.MAX_VALUE
        } else {
            val info = list.layoutInfo
            val line = info.viewportSize.height / 3f
            val item = info.visibleItemsInfo.firstOrNull {
                val start = info.startOf(it)
                line >= start && line < start + it.size
            }
            // Side by side, the later page's headings count down to the line too
            page = item?.let { rows.pages(it.index).last } ?: currentPage.value
            y = placementOf(rows, list, zoom, page)?.toPoints(Offset(0f, line))?.y ?: 0f
        }
        // The first heading past the line, and the one before it reached
        var lo = 0
        var hi = marks.size
        while (lo < hi) {
            val mid = (lo + hi) / 2
            val m = marks[mid]
            if (m.page < page || (m.page == page && m.y <= y)) lo = mid + 1 else hi = mid
        }
        marks.getOrNull(lo - 1)?.title?.takeIf { it.isNotBlank() }
    }

    val chromeMode: ChromeMode
        get() = when {
            search.active -> ChromeMode.Searching
            annotating -> ChromeMode.Annotating
            else -> ChromeMode.Reading
        }

    /** Currently selected annotation type for driving [AnnotateOptionsBar] */
    val selectedAnnotType: Int?
        get() = when {
            placing != null && placing!!.id != 0 -> Annot.STAMP
            picked != null -> picked!!.annotType
            selectedField != null -> Annot.WIDGET
            else -> null
        }

    /** Active contextual options kind for [AnnotateOptionsBar] */
    val activeOptionsKind: OptionsKind?
        get() = optionsKindFor(
            tool = tool,
            selectedAnnotType = selectedAnnotType,
            hasPolygonDraft = polygonDraft != null && polygonDraft!!.corners.isNotEmpty(),
        )

    var properties by mutableStateOf(false)

    /** The PDF tools sheet when open, with what it opens on */
    var tools by mutableStateOf<ToolsTarget?>(null)

    /** Keyboard shortcuts, About, and Form Data Export dialogs */
    var showShortcuts by mutableStateOf(false)
    var showAbout by mutableStateOf(false)
    var exportFormDataDialog by mutableStateOf(false)

    /** Whether the open PDF contains fillable form fields */
    var hasFormFields by mutableStateOf(false)

    /** Certificate signatures in the open PDF */
    var signatures by mutableStateOf<List<SignatureInfo>>(emptyList())

    /** [signatures] are listed, and being checked on another thread */
    var signaturesChecking by mutableStateOf(false)

    /** Turns the view clockwise by as many degrees, a multiple of 90; the pages stay as they are */
    var rotateBy: (Int) -> Unit = {}

    /** Every link's area shows, as the desktop's Highlight Links */
    var showLinks by mutableStateOf(false)

    /** The bars stay whatever happens, as on tablets */
    var keepsChrome by mutableStateOf(false)

    /** Explicit Ctrl+H chrome toggle on tablet/desktop */
    var chromeHidden by mutableStateOf(false)

    /** Kept in view while searching or annotating */
    val chromeVisible: Boolean
        get() = if (keepsChrome) !chromeHidden || search.active || annotating else chrome || search.active || annotating

    /** Toggles top bar visibility on tablet/desktop (`Ctrl+H`) or phone */
    fun toggleChrome() {
        if (keepsChrome) chromeHidden = !chromeHidden else chrome = !chrome
    }

    /** Whether jump history can move forward */
    val canGoForward: Boolean get() = forwardHistory.isNotEmpty()

    val shownTab: PanelTab
        get() = when {
            tab == PanelTab.Results && !search.active -> PanelTab.Contents
            tab == PanelTab.Signatures && signatures.isEmpty() -> PanelTab.Contents
            else -> tab
        }

    val canUndo: Boolean get() = opened.edits.canUndo || sketch?.isEmpty == false || polygonDraft?.corners?.isNotEmpty() == true
    val canRedo: Boolean get() = opened.edits.canRedo && sketch == null && polygonDraft == null

    /** Something's open that going back closes */
    val canDismiss: Boolean
        get() = pendingAttachment != null || areaSelection != null || imageHit != null || selection != null || polygonDraft != null ||
            placing != null || selectedField != null || picked != null || search.active || annotating

    /** The innermost of what's open closes, as going back would; false if nothing was */
    fun dismiss(): Boolean {
        when {
            pendingAttachment != null -> pendingAttachment = null
            areaSelection != null -> areaSelection = null
            imageHit != null -> imageHit = null
            selection != null -> selection = null
            polygonDraft != null -> polygonDraft = null
            placing != null -> endPlacing(false)
            selectedField != null -> {
                selectedField = null
                radioJoin = null
            }
            picked != null -> picked = null
            search.active -> search.close()
            annotating -> stopAnnotating()
            else -> return false
        }
        return true
    }

    /** A failed edit's message, or that it couldn't be made */
    private suspend fun notifyFailed(e: IOException) = platform.notify(e.message ?: getString(Res.string.cant_edit))

    /** Does [block], saying why if it fails, then [after] unless it was cancelled */
    private fun attempt(after: () -> Unit = {}, block: suspend () -> Unit) {
        scope.launch {
            try {
                block()
            } catch (e: IOException) {
                notifyFailed(e)
            }
            after()
        }
    }

    /** Puts the picture [bytes] on the clipboard, saying whether it could */
    private suspend fun copyImage(bytes: ByteArray) =
        platform.notify(getString(if (platform.copyImageToClipboard(bytes)) Res.string.image_copied else Res.string.copy_image_unsupported))

    /** [block] alone with the document, saying why if it fails; whether it went through */
    suspend fun tryEdit(block: suspend () -> Unit): Boolean = try {
        editing.withLock { block() }
        true
    } catch (e: IOException) {
        notifyFailed(e)
        false
    }

    /** Shows what an edit [changed]; pages anew read the document again, from where it's read */
    suspend fun apply(changed: Changed) {
        opened.edits.apply(changed)
        if (changed.pages) actions?.onPagesChanged(positionOf(list, rows) ?: Position(), tool.takeIf { annotating })
    }

    fun edit(block: suspend () -> Unit) {
        scope.launch { tryEdit(block) }
    }

    fun editPage(page: Int, block: suspend () -> Unit) = edit {
        block()
        opened.edits.apply(Changed(page))
    }

    fun delete(page: Int, id: Int) = editPage(page) { document.deleteAnnot(page, id) }

    /**
     * Retype [editing]'s text as [text], saying so if it, and the text it pushes down, no longer
     * fit; first asking through [addingWholeFont] if it would add a font whole
     */
    fun retype(editing: EditingText, text: String, styles: List<StyleRun>?, alignment: TextWrap.Alignment?, spacing: Float?) = edit {
        val retype = PendingRetype(editing, text, styles, alignment, spacing)
        val font = document.retypeWholeFont(text, styles)
        if (font != null) addingWholeFont = retype.copy(font = font) else replace(retype)
    }

    /** [retype] as agreed, adding its font whole */
    fun retypeAddingFont(retype: PendingRetype) = edit { replace(retype) }

    private suspend fun replace(r: PendingRetype) {
        if (document.replaceText(r.editing.page, r.editing.block, r.text, r.styles, r.alignment, r.spacing)) {
            platform.notify(getString(Res.string.edit_text_overflows))
        }
        opened.edits.apply(Changed(r.editing.page))
    }

    /** Marks [selected] as the marker would; [pick] to show what it can become after */
    fun mark(selected: Selection, pick: Boolean) {
        val kind = settings.markKind
        val color = settings.markColor
        editPage(selected.page) {
            val id = document.addMarkup(selected.page, kind, selected.rects, color)
            if (pick) picked = Picked(selected.page, id, kind.type, kind, color, 0f, selected.rects)
        }
    }

    /** Marks selected text for redaction using current Redact settings */
    fun redactSelection(selected: Selection) {
        val fill = settings.redactColor
        val text = settings.redactOverlayText
        val repeat = settings.redactOverlayRepeat
        editPage(selected.page) {
            document.addRedaction(selected.page, selected.rects, fill, text, repeat)
        }
    }

    /** Adds clickable external links over [selected] */
    fun addLinksToSelection(selected: Selection, uri: String) {
        editPage(selected.page) {
            document.addLinks(selected.page, selected.rects, uri)
            platform.notify(getString(Res.string.link_added))
        }
    }

    /** What's picked made another kind, color or width; the tool then uses the same defaults */
    fun restyle(kind: Markup?, color: Int, width: Float) {
        val was = picked
        if (kind != null) {
            actions?.onUpdateSettings { it.copy(markKind = kind, markColor = color) }
        } else if (was?.shape == true) {
            actions?.onUpdateSettings { it.copy(shapeColor = color, shapeWidth = width) }
        } else if (was?.annotType == Annot.NOTE) {
            actions?.onUpdateSettings { it.copy(noteColor = color) }
        } else if (was?.annotType == Annot.CARET) {
            actions?.onUpdateSettings { it.copy(caretColor = color) }
        } else if (was?.annotType == Annot.REDACT) {
            actions?.onUpdateSettings { it.copy(redactColor = color) }
        } else {
            actions?.onUpdateSettings { it.copy(penColor = color, penWidth = width) }
        }
        edit {
            val cur = picked ?: return@edit
            val id = when {
                kind != null -> document.remark(cur.page, cur.id, kind, color)
                color != cur.color || width != cur.width -> {
                    document.restyle(cur.page, cur.id, color.takeIf { it != cur.color }, if (width != cur.width) width else 0f)
                    cur.id
                }
                else -> return@edit
            }
            opened.edits.apply(Changed(cur.page))
            picked = Picked(
                page = cur.page,
                id = id,
                annotType = kind?.type ?: cur.annotType,
                kind = kind,
                color = color,
                width = width,
                rects = cur.rects,
                comment = cur.comment,
                styled = cur.styled,
                shape = cur.shape,
                font = cur.font,
                fontSize = cur.fontSize,
                overlayText = cur.overlayText,
                overlayRepeat = cur.overlayRepeat,
                readonly = cur.readonly,
            )
        }
    }

    /** Restyles a selected FreeText annotation live from the options bar */
    fun restyleFreeText(font: TextFont, size: Float, color: Int) {
        actions?.onUpdateSettings { it.copy(freeTextFont = font, freeTextSize = size, freeTextColor = color) }
        val cur = picked?.takeIf { it.annotType == Annot.FREE_TEXT } ?: return
        edit {
            document.updateFreeText(cur.page, cur.id, cur.comment, font, size, color)
            opened.edits.apply(Changed(cur.page))
            val updated = document.annots(cur.page).firstOrNull { it.id == cur.id }
            picked = updated?.picked(cur.page) ?: Picked(
                page = cur.page,
                id = cur.id,
                annotType = Annot.FREE_TEXT,
                kind = null,
                color = color,
                width = 0f,
                rects = cur.rects,
                comment = cur.comment,
                styled = true,
                shape = false,
                font = font,
                fontSize = size,
                readonly = cur.readonly,
            )
        }
    }

    /** Updates Redact overlay text setting and any currently selected Redact annotation */
    fun updateRedactOverlayText(text: String) {
        actions?.onUpdateSettings { it.copy(redactOverlayText = text) }
        val cur = picked?.takeIf { it.annotType == Annot.REDACT } ?: return
        edit {
            document.setOverlayText(cur.page, cur.id, text)
            opened.edits.apply(Changed(cur.page))
            picked = Picked(
                page = cur.page, id = cur.id, annotType = Annot.REDACT, kind = null,
                color = cur.color, width = cur.width, rects = cur.rects, comment = cur.comment,
                styled = true, shape = false, overlayText = text, overlayRepeat = cur.overlayRepeat, readonly = cur.readonly,
            )
        }
    }

    /** Updates Redact repeat toggle setting and any currently selected Redact annotation */
    fun updateRedactOverlayRepeat(repeat: Boolean) {
        actions?.onUpdateSettings { it.copy(redactOverlayRepeat = repeat) }
        val cur = picked?.takeIf { it.annotType == Annot.REDACT } ?: return
        edit {
            document.setOverlayRepeat(cur.page, cur.id, repeat)
            opened.edits.apply(Changed(cur.page))
            picked = Picked(
                page = cur.page, id = cur.id, annotType = Annot.REDACT, kind = null,
                color = cur.color, width = cur.width, rects = cur.rects, comment = cur.comment,
                styled = true, shape = false, overlayText = cur.overlayText, overlayRepeat = repeat, readonly = cur.readonly,
            )
        }
    }

    /** Copies annotation `(page, id)` to the internal clipboard */
    fun copyAnnot(page: Int, id: Int) {
        scope.launch {
            tryEdit {
                annotClip = document.copyAnnot(page, id)
                platform.notify(getString(Res.string.annot_copied))
            }
        }
    }

    /** Cuts annotation `(page, id)` to the internal clipboard */
    fun cutAnnot(page: Int, id: Int) {
        scope.launch {
            tryEdit {
                annotClip = document.copyAnnot(page, id)
                document.deleteAnnot(page, id)
                if (picked?.page == page && picked?.id == id) picked = null
                if (placing?.page == page && placing?.id == id) placing = null
                if (selectedField?.page == page && selectedField?.annot?.id == id) selectedField = null
                opened.edits.apply(Changed(page))
                platform.notify(getString(Res.string.annot_cut))
            }
        }
    }

    fun copySelectedAnnot() {
        val target = selectedTarget() ?: return
        copyAnnot(target.first, target.second)
    }

    fun cutSelectedAnnot() {
        val target = selectedTarget() ?: return
        cutAnnot(target.first, target.second)
    }

    fun deleteSelectedAnnot() {
        val p = placing
        if (p != null && p.id != 0) {
            placing = null
            picked = null
            delete(p.page, p.id)
            return
        }
        val f = selectedField
        if (f != null) {
            selectedField = null
            if (radioJoin == (f.page to f.annot.id)) radioJoin = null
            delete(f.page, f.annot.id)
            return
        }
        val sel = picked ?: return
        picked = null
        delete(sel.page, sel.id)
    }

    private fun selectedTarget(): Pair<Int, Int>? = when {
        placing != null && placing!!.id != 0 -> placing!!.page to placing!!.id
        picked != null -> picked!!.page to picked!!.id
        selectedField != null -> selectedField!!.page to selectedField!!.annot.id
        else -> null
    }

    /** Pastes the copied annotation onto the current page in view */
    fun pasteAnnot() {
        val clip = annotClip ?: return
        val viewport = list.layoutInfo.viewportSize
        val center = pagePointAt(rows, list, zoom, Offset(viewport.width / 2f, viewport.height / 2f))
        val targetPage = center?.page ?: currentPage.value
        editPage(targetPage) {
            val id = document.pasteAnnot(targetPage, clip, center?.x, center?.y)
            val pasted = document.annots(targetPage).firstOrNull { it.id == id }
            if (pasted != null) {
                picked = selectAnnotWithExtras(targetPage, pasted)
            }
            platform.notify(getString(Res.string.annot_pasted))
        }
    }

    private suspend fun selectAnnotWithExtras(page: Int, annot: Annot): Picked {
        return if (annot.type == Annot.REDACT) {
            val text = document.overlayText(page, annot.id).orEmpty()
            val repeat = document.overlayRepeats(page, annot.id)
            annot.picked(page, text, repeat)
        } else {
            annot.picked(page)
        }
    }

    /** Starts picking a replacement image for the currently selected stamp */
    fun requestChangeStampImage() {
        val target = when {
            placing != null && placing!!.id != 0 -> placing!!.page to placing!!.id
            picked != null && picked!!.annotType == Annot.STAMP -> picked!!.page to picked!!.id
            else -> return
        }
        changingStampImage = target
        pickPicture()
    }

    /** Opens [FieldPropertiesSheet] for the currently selected form field */
    fun openFieldProperties(field: Listed? = selectedField) {
        val target = field ?: return
        scope.launch {
            tryEdit {
                val props = document.fieldProps(target.page, target.annot.id)
                editingFieldProps = FieldPropsEditing(target, props)
            }
        }
    }

    /** Saves edited [FieldProps] back into the PDF */
    fun saveFieldProperties(editing: FieldPropsEditing, props: FieldProps) {
        editingFieldProps = null
        editPage(editing.field.page) {
            document.setFieldProps(editing.field.page, editing.field.annot.id, props)
        }
    }

    /** Closes the active polygon draft if it has ≥ 3 corners */
    fun finishPolygon() {
        val poly = polygonDraft ?: return
        polygonDraft = null
        if (poly.corners.size < 3) return
        val pts = poly.pointsArray()
        editPage(poly.page) {
            val id = document.addPolygon(poly.page, pts, poly.color, poly.width)
            document.annots(poly.page).firstOrNull { it.id == id }?.let { picked = it.picked(poly.page) }
        }
    }

    fun undoPolygonCorner() {
        val poly = polygonDraft ?: return
        if (poly.corners.isNotEmpty()) poly.corners.removeAt(poly.corners.lastIndex)
        if (poly.corners.isEmpty()) polygonDraft = null
    }

    fun cancelPolygon() {
        polygonDraft = null
    }

    fun addSketch() {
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

    fun endPlacing(keep: Boolean) {
        val done = placing
        placing = null
        if (keep && done != null && (done.id == 0 || done.moved)) {
            editPage(done.page) {
                val (x0, y0, x1, y1) = done.box
                if (done.id == 0) {
                    val ink = settings.signatureInk.color?.and(0xFFFFFF)
                    document.addSignature(done.page, done.signature!!, x0, y0, x1 - x0, y1 - y0, ink = ink)
                } else {
                    document.reframe(done.page, done.id, done.from, done.box)
                }
            }
        }
    }

    fun undoOrRedo(redo: Boolean) {
        picked = null
        placing = null
        selectedField = null
        selection = null
        areaSelection = null
        if (!redo && polygonDraft != null) {
            undoPolygonCorner()
            return
        }
        val drawn = sketch
        if (!redo && drawn != null && !drawn.isEmpty) {
            drawn.removeLast()
            if (drawn.isEmpty) sketch = null
        } else {
            edit {
                apply(if (redo) document.redo() else document.undo())
            }
        }
    }

    /** Keeps the drawing/polygon in progress and puts any signature being placed where it is */
    fun settle() {
        finishPolygon()
        addSketch()
        endPlacing(true)
        pendingAttachment = null
        areaSelection = null
        imageHit = null
    }

    /** Switches active annotation tool cleanly */
    fun switchTool(next: Tool) {
        settle()
        tool = next
        radioJoin = null
        if (next != Tool.Select) picked = null
        if (next != Tool.FormField) selectedField = null
    }

    /** PDFs' pages can be organized */
    val organize: (() -> Unit)? = if (opened.document.isPdf) {
        {
            settle()
            // Once what settling began is in the document: leaving would cancel it
            scope.launch {
                editing.withLock {}
                actions?.onOrganize(currentPage.value)
            }
        }
    } else {
        null
    }

    fun stopAnnotating() {
        settle()
        annotating = false
        picked = null
        selectedField = null
        radioJoin = null
    }

    /** Asks before applying the redaction marks, if there are any */
    fun askToApplyRedactions() {
        settle()
        scope.launch {
            editing.withLock {}
            if (document.hasRedactions()) confirmingRedactions = true else platform.notify(getString(Res.string.nothing_to_redact))
        }
    }

    fun applyRedactions() {
        confirmingRedactions = false
        picked = null
        edit {
            val pages = document.applyRedactions()
            if (pages > 0) {
                opened.edits.apply(Changed(null))
                platform.notify(getPluralString(Res.plurals.redacted_pages, pages, pages))
            }
        }
    }

    /**
     * Places a newly picked picture (or replaces a selected stamp's image when
     * [changingStampImage] is pending)
     */
    fun placePicture(image: Picture) {
        val replacing = changingStampImage
        changingStampImage = null
        if (replacing != null) {
            val (page, id) = replacing
            editPage(page) {
                document.setStampImage(page, id, image)
                val updated = document.annots(page).firstOrNull { it.id == id }
                if (updated != null) {
                    val aspect = (updated.x1 - updated.x0) / (updated.y1 - updated.y0)
                    if (aspect > 0) placing = Placing(page, id, null, updated.rect, aspect, document.pageSizes[page])
                    picked = updated.picked(page)
                }
            }
            return
        }
        settle()
        val (on, size, box) = boxInView { Size(it.width / 2, it.height / 3) }
        val (x, y, width, height) = box
        editPage(on) {
            val id = document.addImage(on, image, x, y, width, height)
            val added = document.annots(on).firstOrNull { it.id == id } ?: return@editPage
            val aspect = (added.x1 - added.x0) / (added.y1 - added.y0)
            if (aspect > 0) placing = Placing(on, id, null, added.rect, aspect, size)
            picked = added.picked(on)
        }
    }

    /**
     * The page in the middle of the view, its size, and a box [sized] for it as x, y, width and
     * height, centred there and kept on the page
     */
    private fun boxInView(sized: (Size) -> Size): Triple<Int, Size, FloatArray> {
        val viewport = list.layoutInfo.viewportSize
        val center = pagePointAt(rows, list, zoom, Offset(viewport.width / 2f, viewport.height / 2f))
        val on = center?.page ?: currentPage.value
        val size = document.pageSizes[on]
        val box = sized(size)
        val x = ((center?.x ?: (size.width / 2)) - box.width / 2).coerceIn(0f, size.width - box.width)
        val y = ((center?.y ?: (size.height / 2)) - box.height / 2).coerceIn(0f, size.height - box.height)
        return Triple(on, size, floatArrayOf(x, y, box.width, box.height))
    }

    /** A kept signature in the middle of the page in view, a third of its width at most */
    fun placeSignature(signature: Signature) {
        val signatures = platform.signatures ?: return
        scope.launch {
            val aspect = aspectOf(signatures, signature).takeIf { it > 0 } ?: return@launch
            val (on, size, box) = boxInView {
                val width = minOf(it.width / 3, it.height / 6 * aspect)
                Size(width, width / aspect)
            }
            val (x, y, width, height) = box
            endPlacing(true)
            placing = Placing(on, 0, signature, floatArrayOf(x, y, x + width, y + height), aspect, size)
        }
    }

    fun showMatch(match: SearchMatch) {
        scope.launch { reveal(list, zoom, rows, match, clearTop, clearBottom) }
    }

    fun showResult(index: Int) {
        search.select(index)?.let(::showMatch)
    }

    fun stepMatch(by: Int) {
        search.step(by)?.let(::showMatch)
    }

    /** Every jump can be gone back from; jumping clears forward history */
    val jump: Jump = { target, y ->
        positionOf(list, rows)?.let {
            history += it
            if (history.size > HistoryDepth) history.removeAt(0)
        }
        forwardHistory.clear()
        scope.launch {
            if (paged) {
                turnTo(list, zoom, rows.rowOf(target))
                val size = document.pageSizes[target]
                panTo(zoom, rows, target, 0f, size.width, y)
            } else {
                list.scrollToItem(rows.rowOf(target), (rows.turn(target, 0f, y).y * rows.scale(target, zoom)).roundToInt())
            }
        }
    }

    fun back() {
        val to = history.removeLastOrNull() ?: return
        positionOf(list, rows)?.let {
            forwardHistory += it
            if (forwardHistory.size > HistoryDepth) forwardHistory.removeAt(0)
        }
        scrollToPosition(to)
    }

    fun forward() {
        val to = forwardHistory.removeLastOrNull() ?: return
        positionOf(list, rows)?.let {
            history += it
            if (history.size > HistoryDepth) history.removeAt(0)
        }
        scrollToPosition(to)
    }

    private fun scrollToPosition(to: Position) {
        scope.launch {
            val row = rows.rowOf(to.page)
            if (paged) {
                turnTo(list, zoom, row)
            } else {
                list.scrollToItem(row, (to.offset * rows.height(row, zoom.pageWidth)).roundToInt())
            }
        }
    }

    fun openAnnot(listed: Listed) {
        // Clear of the title above it
        jump(listed.page, maxOf(0f, listed.annot.y0 - 72f))
        when (listed.annot.type) {
            Annot.NOTE, Annot.CARET -> noting = listed.annot.noting(listed.page)
            Annot.FREE_TEXT -> writing = listed.annot.writing(listed.page)
            Annot.FILE_ATTACHMENT -> openAttachmentAnnot(listed.page, listed.annot.id)
            else -> scope.launch { picked = selectAnnotWithExtras(listed.page, listed.annot) }
        }
    }

    fun replyToAnnot(listed: Listed) {
        jump(listed.page, maxOf(0f, listed.annot.y0 - 72f))
        noting = listed.annot.noting(listed.page)
    }

    private fun openAttachmentAnnot(page: Int, annotId: Int) = attempt {
        val info = document.attachments().firstOrNull { it.page == page && it.indexOrObjNum == annotId }
            ?: AttachmentInfo("", "", 0L, page, annotId)
        viewingAttachment = PageAttachmentViewing(page, annotId, info)
    }

    fun savePageAttachment(viewing: PageAttachmentViewing) = saveAttachment(viewing.info)

    /** Asks where to save [info]'s file, then saves it there */
    fun saveAttachment(info: AttachmentInfo) = attempt {
        val bytes = document.attachmentData(info)
        val fileName = info.name.ifBlank { "${document.name}-attachment" }
        saveBytes(fileName, "application/octet-stream", bytes)
    }

    /** Attaches the file [name], its [bytes], to the document as a whole */
    fun addAttachment(name: String, bytes: ByteArray) {
        scope.launch {
            val added = tryEdit {
                document.addAttachment(name, bytes)
                opened.edits.apply(Changed(null))
            }
            if (added) platform.notify(getString(Res.string.attachment_added))
        }
    }

    /** Takes [info]'s file out of the document, from its page if it's on one */
    fun removeAttachment(info: AttachmentInfo) {
        scope.launch {
            val removed = tryEdit {
                document.removeAttachment(info)
                opened.edits.apply(Changed(info.page.takeIf { it >= 0 }))
            }
            if (removed) platform.notify(getString(Res.string.attachment_removed))
        }
    }

    fun deletePageAttachment(viewing: PageAttachmentViewing) {
        viewingAttachment = null
        editPage(viewing.page) {
            document.removeAttachment(viewing.info)
        }
    }

    fun copyAreaText(area: AreaSelection) {
        scope.launch {
            val sel = document.select(area.page, area.box[0], area.box[1], area.box[2], area.box[3])
            val text = document.text(sel)?.takeIf { it.isNotBlank() }
            if (text != null) {
                platform.copyText(document.name, text)
            } else {
                platform.notify(getString(Res.string.no_text_in_area))
            }
            areaSelection = null
        }
    }

    /** [area] as a PNG picture at twice its size */
    private suspend fun areaPng(area: AreaSelection) =
        document.renderAreaPng(area.page, area.box[0], area.box[1], area.box[2], area.box[3], 2f)

    fun copyAreaImage(area: AreaSelection) = attempt(after = { areaSelection = null }) {
        copyImage(areaPng(area))
    }

    fun saveAreaImage(area: AreaSelection) = attempt(after = { areaSelection = null }) {
        saveBytes("${document.name}-p${area.page + 1}.png", "image/png", areaPng(area))
    }

    fun redactArea(area: AreaSelection) {
        areaSelection = null
        editPage(area.page) {
            document.addRedaction(area.page, area.box, settings.redactColor, settings.redactOverlayText, settings.redactOverlayRepeat)
        }
    }

    fun copyTableAt(page: Int, x: Float, y: Float) = attempt {
        val tsv = document.tableAt(page, x, y, csv = false)
        if (!tsv.isNullOrBlank()) {
            platform.copyText(document.name, tsv)
            platform.notify(getString(Res.string.table_copied))
        }
    }

    fun saveTableCsvAt(page: Int, x: Float, y: Float) = attempt {
        val csv = document.tableAt(page, x, y, csv = true)
        if (!csv.isNullOrBlank()) {
            saveBytes("${document.name}-table.csv", "text/csv", csv.encodeToByteArray())
        }
    }

    fun copyEmbeddedImage(hit: EmbeddedImageHit) = attempt(after = { imageHit = null }) {
        document.extractImage(hit.page, hit.x, hit.y)?.let { copyImage(it.bytes) }
    }

    fun saveEmbeddedImage(hit: EmbeddedImageHit) = attempt(after = { imageHit = null }) {
        val extracted = document.extractImage(hit.page, hit.x, hit.y) ?: return@attempt
        val ext = if (extracted.isJpeg) "jpg" else "png"
        val mime = if (extracted.isJpeg) "image/jpeg" else "image/png"
        saveBytes("${document.name}-image.$ext", mime, extracted.bytes)
    }

    fun openLink(uri: String) {
        if (!platform.openUri(uri)) scope.launch { platform.notify(getString(Res.string.no_app_for_link)) }
    }

    /** A tap on the pages: handles pending attachments, polygon placement, form fields, edit text, annotations, and chrome */
    fun tap(at: Offset) {
        val pendingFile = pendingAttachment
        if (pendingFile != null) {
            scope.launch {
                val point = pagePointAt(rows, list, zoom, at) ?: return@launch
                pendingAttachment = null
                editPage(point.page) {
                    document.addAttachmentIcon(point.page, point.x, point.y, pendingFile.name, pendingFile.bytes)
                }
            }
            return
        }
        // Polygon tool accepts taps while corners are being placed
        if (annotating && tool == Tool.Shape && settings.shapeKind == Shape.Polygon) {
            scope.launch { handlePolygonTap(at) }
            return
        }
        if (areaSelection != null || imageHit != null) {
            areaSelection = null
            imageHit = null
            return
        }
        if (selection != null || filling != null) {
            selection = null
            return
        }
        if (placing != null) {
            endPlacing(true)
            picked = null
            return
        }
        // In reading mode, tapping outside a picked annotation dismisses the picker; while annotating,
        // tapping another annotation or tool target immediately acts on it.
        if (!annotating && picked != null) {
            picked = null
            return
        }
        scope.launch { handleTap(at) }
    }

    private suspend fun handlePolygonTap(at: Offset) {
        val point = pagePointAt(rows, list, zoom, at) ?: return
        val pt = Offset(point.x, point.y)
        val cur = polygonDraft
        if (cur != null && cur.page == point.page) {
            if (cur.closesAt(pt, point.pointsPerPixel)) {
                finishPolygon()
            } else {
                cur.corners += pt
            }
        } else {
            if (cur != null) finishPolygon()
            val fresh = PolygonDraft(point.page, settings.shapeColor, settings.shapeWidth)
            fresh.corners += pt
            polygonDraft = fresh
        }
    }

    private suspend fun handleTap(at: Offset) {
        val point = pagePointAt(rows, list, zoom, at)
        if (point == null) {
            picked = null
            selectedField = null
            if (!turnAt(at) && !keepsChrome) chrome = !chrome
            return
        }
        val annots = if (document.isPdf) document.annots(point.page) else emptyList()

        // Tool.EditText: tap existing PDF text to edit it in place
        if (annotating && tool == Tool.EditText) {
            picked = null
            val block = try {
                document.textBlockAt(point.page, point.x, point.y)
            } catch (_: IOException) {
                null
            }
            if (block != null) {
                editingText = EditingText(point.page, block)
            } else {
                platform.notify(getString(Res.string.edit_text_none_here))
            }
            return
        }

        // Tool.FormField: tap existing widget to select or open properties
        if (annotating && tool == Tool.FormField) {
            picked = null
            val existing = fieldAt(annots, point, includeAll = true)
            if (existing != null) {
                val alreadySelected = selectedField?.page == existing.page && selectedField?.annot?.id == existing.annot.id
                selectedField = existing
                if (existing.annot.widget == Annot.WIDGET_RADIO) {
                    radioJoin = existing.page to existing.annot.id
                }
                if (alreadySelected) openFieldProperties(existing)
            } else {
                selectedField = null
                radioJoin = null
            }
            return
        }

        // Tool.Note / Tool.Caret / Tool.Text when annotating
        val opens = tool.opens
        if (annotating && opens != null) {
            picked = null
            val hit = annotAt(annots, point, density)?.takeIf { it.annot.type == opens }
            when (opens) {
                Annot.FREE_TEXT -> {
                    writing = hit?.annot?.writing(hit.page) ?: settings.let {
                        Writing(point.page, 0, point.x, point.y - it.freeTextSize * 0.6f, "", it.freeTextFont, it.freeTextSize, it.freeTextColor)
                    }
                }
                Annot.CARET -> {
                    noting = hit?.annot?.noting(hit.page)
                        ?: Noting(
                            page = point.page,
                            id = 0,
                            text = "",
                            x = point.x - CaretIcon / 2,
                            y = point.y - CaretIcon / 2,
                            isNote = false,
                            isCaret = true,
                            color = settings.caretColor,
                        )
                }
                else -> {
                    noting = hit?.annot?.noting(hit.page)
                        ?: Noting(
                            page = point.page,
                            id = 0,
                            text = "",
                            x = point.x - NoteIcon / 2,
                            y = point.y - NoteIcon / 2,
                            isNote = true,
                            color = settings.noteColor,
                        )
                }
            }
            return
        }

        // In Reading mode (or Select tool), form fields can be filled
        val field = if (document.isPdf && (!annotating || tool == Tool.Select)) fieldAt(annots, point) else null
        if (field != null) {
            when (field.annot.widget) {
                Annot.WIDGET_TEXT -> {
                    revealField(list, rows, zoom, field)
                    filling = field
                }
                Annot.WIDGET_CHOICE -> {
                    tryEdit {
                        val props = document.fieldProps(field.page, field.annot.id)
                        fillingChoice = ChoiceFilling(field, props)
                    }
                }
                else -> {
                    edit {
                        document.toggle(field.page, field.annot.id)
                        // Radio groups can span multiple pages
                        val changed = Changed(field.page.takeIf { field.annot.widget == Annot.WIDGET_CHECKBOX })
                        opened.edits.apply(changed)
                    }
                }
            }
            return
        }

        // Links in reading mode (or Select tool when no annot hit)
        if (!annotating) {
            val link = linkAt(document, point)
            if (link != null) {
                val uri = link.uri
                when {
                    uri == null -> jump(link.page, link.y)
                    isSafe(uri) -> openLink(uri)
                    else -> confirming = uri
                }
                return
            }
        }

        val hit = if (document.isPdf) annotAt(annots, point, density) else null
        when {
            hit == null -> {
                picked = null
                selectedField = null
                if (annotating) {
                    val link = linkAt(document, point)
                    if (link != null) {
                        val uri = link.uri
                        when {
                            uri == null -> jump(link.page, link.y)
                            isSafe(uri) -> openLink(uri)
                            else -> confirming = uri
                        }
                        return
                    }
                }
                if (!turnAt(at) && !keepsChrome) chrome = !chrome
            }
            hit.annot.type == Annot.FILE_ATTACHMENT -> {
                picked = null
                openAttachmentAnnot(hit.page, hit.annot.id)
            }
            hit.annot.type == Annot.STAMP -> hit.annot.let {
                val aspect = (it.x1 - it.x0) / (it.y1 - it.y0)
                if (aspect > 0) placing = Placing(hit.page, it.id, null, it.rect, aspect, document.pageSizes[hit.page])
                picked = it.picked(hit.page)
            }
            hit.annot.type == Annot.NOTE || hit.annot.type == Annot.CARET -> {
                val alreadyPicked = picked?.page == hit.page && picked?.id == hit.annot.id
                if (annotating && !alreadyPicked) {
                    picked = hit.annot.picked(hit.page)
                } else {
                    picked = null
                    noting = hit.annot.noting(hit.page)
                }
            }
            hit.annot.type == Annot.FREE_TEXT -> {
                val alreadyPicked = picked?.page == hit.page && picked?.id == hit.annot.id
                if (annotating && !alreadyPicked) {
                    picked = hit.annot.picked(hit.page)
                } else {
                    picked = null
                    writing = hit.annot.writing(hit.page)
                }
            }
            else -> picked = selectAnnotWithExtras(hit.page, hit.annot)
        }
    }

    /** Paged, a tap on the screen's outer thirds turns the page that way */
    private fun turnAt(at: Offset): Boolean {
        if (!paged) return false
        val width = list.layoutInfo.viewportSize.width
        val forward = when {
            at.x < width / 3f -> rightToLeft
            at.x > width * 2 / 3f -> !rightToLeft
            else -> return false
        }
        turn(if (forward) 1 else -1)
        return true
    }

    private var zooming: Job? = null

    /**
     * Zooms by [factor], springing there, keeping what's at [at] where it is: by default the
     * middle of what shows clear of the bars
     */
    fun zoomStep(factor: Float, at: Offset? = null) {
        val size = list.layoutInfo.viewportSize
        val center = at ?: Offset(size.width / 2f, (clearTop + size.height - clearBottom) / 2f)
        zooming?.cancel()
        zooming = scope.launch {
            try {
                var done = 1f
                animate(1f, factor, animationSpec = spring(dampingRatio = 0.9f, stiffness = Spring.StiffnessMediumLow)) { value, _ ->
                    zoom.zoomBy(value / done, center, center, list, rows)
                    done = value
                }
            } finally {
                zoom.settle()
            }
        }
    }

    /** Paged, to the next row [by] 1 or the previous one by -1 */
    fun turn(by: Int) {
        val from = centerRow(list)
        val row = (from + by).coerceIn(0, rows.rowCount - 1)
        // Nothing further to turn to: felt rather than nothing happening
        if (row == from) {
            haptics.performHapticFeedback(HapticFeedbackType.Reject)
            return
        }
        scope.launch {
            zoom.toTop()
            list.animateScrollToItem(row)
        }
    }

    /** A word under a long press, selected; else if on an embedded PDF image, offers image actions */
    fun selectWord(at: Offset) {
        scope.launch {
            val point = pagePointAt(rows, list, zoom, at) ?: return@launch
            val word = document.selectWord(point.page, point.x, point.y)
            if (word != null && !word.isEmpty) {
                haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                imageHit = null
                selection = word
                return@launch
            }
            if (document.isPdf) {
                val hasImg = try {
                    document.imageAt(point.page, point.x, point.y)
                } catch (_: IOException) {
                    false
                }
                if (hasImg) {
                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                    selection = null
                    imageHit = EmbeddedImageHit(point.page, point.x, point.y)
                }
            }
        }
    }

    /** A pen or marker stroke, or a shape/redact/area/field box dragged, moved from [from] to [to], in pixels on screen */
    fun drawTo(from: Offset, to: Offset) {
        if (tool.drags == Drag.Box) {
            var on = drawSession.strokeOn
            var active = draft
            if (on == null || active == null) {
                val start = pagePointAt(rows, list, zoom, from) ?: return
                on = placementOf(rows, list, zoom, start.page) ?: return
                drawSession.strokeOn = on
                active = when (tool) {
                    Tool.SelectArea -> Draft(start.page, DraftKind.SelectArea, from = on.toPoints(from))
                    Tool.FormField -> Draft(start.page, DraftKind.FormField, fieldKind = settings.fieldKind, from = on.toPoints(from))
                    Tool.Redact -> Draft(start.page, DraftKind.Redact, color = settings.redactColor, from = on.toPoints(from))
                    else -> Draft(start.page, DraftKind.Shape, shape = settings.shapeKind, color = settings.shapeColor, width = settings.shapeWidth, from = on.toPoints(from))
                }
                draft = active
            }
            val size = document.pageSizes[active.page]
            val point = on.toPoints(to)
            active.to = Offset(point.x.coerceIn(0f, size.width), point.y.coerceIn(0f, size.height))
            return
        }
        if (tool.drags == Drag.Stroke) {
            var on = drawSession.strokeOn
            if (on == null) {
                val start = pagePointAt(rows, list, zoom, from) ?: return
                val penColor = settings.penColor
                val penWidth = settings.penWidth
                val was = sketch
                if (was != null && (was.page != start.page || was.color != penColor || was.width != penWidth)) addSketch()
                drawSession.resting?.cancel()
                on = placementOf(rows, list, zoom, start.page) ?: return
                drawSession.strokeOn = on
                val active = sketch ?: Sketch(start.page, penColor, penWidth).also { sketch = it }
                active.stroke += on.toPoints(from)
            }
            sketch?.stroke?.add(on.toPoints(to))
        } else {
            drawSession.marked = from to to
            marking.trySend(from to to)
        }
    }

    fun endDrawing() {
        val drafted = draft
        if (drafted != null) {
            draft = null
            drawSession.strokeOn = null
            if (!drafted.big) return
            when (drafted.kind) {
                DraftKind.SelectArea -> {
                    val box = drafted.box
                    val cx = (box[0] + box[2]) / 2f
                    val cy = (box[1] + box[3]) / 2f
                    val area = AreaSelection(drafted.page, box)
                    areaSelection = area
                    // Its table actions come once found, if it's still the one chosen
                    if (document.isPdf) {
                        scope.launch {
                            val hasTable = try {
                                !document.tableAt(drafted.page, cx, cy, csv = false).isNullOrBlank()
                            } catch (_: IOException) {
                                false
                            }
                            if (hasTable && areaSelection === area) areaSelection = AreaSelection(drafted.page, box, hasTable = true)
                        }
                    }
                }
                DraftKind.FormField -> {
                    val kind = drafted.fieldKind ?: settings.fieldKind
                    val box = drafted.box
                    val join = if (kind == FieldKind.Radio && radioJoin?.first == drafted.page) radioJoin!!.second else 0
                    editPage(drafted.page) {
                        val id = document.addField(drafted.page, kind, box[0], box[1], box[2], box[3], join)
                        val added = document.annots(drafted.page).firstOrNull { it.id == id }
                        if (added != null) {
                            selectedField = Listed(drafted.page, added)
                            if (kind == FieldKind.Radio) radioJoin = drafted.page to id
                        }
                    }
                }
                DraftKind.Redact -> {
                    val fill = drafted.color
                    val overlayText = settings.redactOverlayText
                    val overlayRepeat = settings.redactOverlayRepeat
                    editPage(drafted.page) {
                        val id = document.addRedaction(drafted.page, drafted.box, fill, overlayText, overlayRepeat)
                        document.annots(drafted.page).firstOrNull { it.id == id }?.let {
                            picked = it.picked(drafted.page, overlayText, overlayRepeat)
                        }
                    }
                }
                DraftKind.Shape -> {
                    val shape = drafted.shape ?: return
                    if (shape == Shape.Polygon) return
                    editPage(drafted.page) {
                        val (a, b) = drafted.from to drafted.to
                        val id = document.addShape(drafted.page, shape, a.x, a.y, b.x, b.y, drafted.color, drafted.width)
                        document.annots(drafted.page).firstOrNull { it.id == id }?.let { picked = it.picked(drafted.page) }
                    }
                }
            }
            return
        }
        if (tool.drags == Drag.Stroke) {
            drawSession.strokeOn = null
            sketch?.lift()
            drawSession.resting = scope.launch {
                delay(PenRest)
                addSketch()
            }
            return
        }
        val (from, to) = drawSession.marked ?: return
        drawSession.marked = null
        scope.launch {
            val selected = markedText(document, rows, list, zoom, from, to)
            selection = null
            if (selected != null) mark(selected, false)
        }
    }

    fun cancelDrawing() {
        draft = null
        drawSession.strokeOn = null
        sketch?.let {
            it.stroke.clear()
            if (it.isEmpty) sketch = null
        }
        drawSession.marked = null
        selection = null
    }

    /** Whether a pointer of [stylus] or not draws with the tool chosen */
    fun draws(stylus: Boolean): Boolean {
        if (stylus) stylusSeen = true
        if (pendingAttachment != null) return false
        if (tool == Tool.Shape && settings.shapeKind == Shape.Polygon) return false
        return tool.drags != null && (tool.drags != Drag.Stroke || stylus || !stylusSeen)
    }

    /**
     * The side panel's content; [onExtractPage] and [onInsertPagesAt] ask where to put a page
     * or what to insert before acting
     */
    fun panelContent(
        onRemoveLatestSignature: (() -> Unit)?,
        onExtractPage: (page: Int) -> Unit,
        onInsertPagesAt: (at: Int) -> Unit,
    ): PanelContent = PanelContent(
        outline = outline,
        labels = labels,
        page = currentPage.value,
        sizes = document.pageSizes,
        thumbnails = opened.thumbnails,
        edits = opened.edits,
        dark = dark,
        search = search.takeIf { it.active },
        annots = document::annots.takeIf { document.isPdf },
        onOrganize = organize,
        bookmarks = bookmarks,
        layers = layers,
        onToggleLayer = ::toggleLayer,
        signatures = signatures,
        signaturesChecking = signaturesChecking,
        onRemoveLatestSignature = onRemoveLatestSignature,
        pageMenu = if (document.isPdf) {
            PageMenuActions(
                onRotateLeft = { rotateSinglePage(it, -90) },
                onRotateRight = { rotateSinglePage(it, 90) },
                onDelete = ::deleteSinglePage,
                onCrop = { page -> cropping = page },
                onNumberFromHere = { page -> tools = ToolsTarget(ToolId.NumberPages, page) },
                onExtract = onExtractPage,
                onInsertHere = { page -> onInsertPagesAt(page + 1) },
                onOrganize = { page ->
                    settle()
                    scope.launch {
                        editing.withLock {}
                        actions?.onOrganize(page)
                    }
                },
            )
        } else {
            null
        },
    )

    fun rotateSinglePage(page: Int, degrees: Int) {
        settle()
        edit { apply(document.rotatePages(intArrayOf(page), degrees)) }
    }

    fun deleteSinglePage(page: Int) {
        if (document.pageCount <= 1) return
        settle()
        edit { apply(document.deletePages(intArrayOf(page))) }
    }

    fun extractSinglePage(page: Int, target: Place) = attempt {
        editing.withLock {
            document.extractPages(intArrayOf(page)).use { platform.documents.write(it, target) }
        }
        platform.notify(getString(Res.string.pages_saved))
    }

    fun insertPagesFromPlace(at: Int, source: Place) {
        settle()
        edit {
            platform.documents.fetch(source).use { document.insertPages(at.coerceIn(0, document.pageCount), it) }
            apply(Changed(null, pages = true))
        }
    }

    /** A PDF's metadata changed, by key (text and/or UTC epoch-second dates); saved with the document */
    suspend fun setProperties(textChanged: Map<String, String>, dateChanged: Map<String, Long?>) {
        tryEdit {
            for ((key, value) in textChanged) document.setMetadata(key, value)
            for ((key, epoch) in dateChanged) document.setMetadataDate(key, epoch)
            apply(Changed(null, metadata = true))
        }
    }

    /** The page the Crop margins sheet is open on, if it is, and whether it's cropping */
    var cropping by mutableStateOf<Int?>(null)
    var cropBusy by mutableStateOf(false)

    fun crop(choice: CropChoice) {
        settle()
        cropBusy = true
        scope.launch {
            val changed = try {
                editing.withLock { document.cropPages(choice.pages, choice.margin, choice.toContent, choice.sameSize) }
            } catch (e: IOException) {
                notifyFailed(e)
                null
            } finally {
                cropBusy = false
            }
            if (changed == null) return@launch
            cropping = null
            apply(changed)
        }
    }

    /** Sets PDF page label numbering starting at [page]; one undo step */
    suspend fun setPageNumbering(page: Int, style: NumberStyle, prefix: String, start: Int) {
        settle()
        editing.withLock {
            document.setPageNumbering(page, style, prefix, start)
            labels = document.pageLabels()
            opened.edits.apply(Changed(null))
        }
        platform.notify(getString(Res.string.numbering_applied))
    }

    /** Removes the PDF page label numbering range starting at [page]; one undo step */
    suspend fun removePageNumbering(page: Int) {
        settle()
        editing.withLock {
            document.removePageNumbering(page)
            labels = document.pageLabels()
            opened.edits.apply(Changed(null))
        }
        platform.notify(getString(Res.string.numbering_removed))
    }

    /**
     * Runs Tesseract OCR on [pages] in-place (one undo step), telling [onProgress] how many are
     * done, and returns recognized page count; cancelled, it adds nothing
     */
    suspend fun recognizeText(pages: IntArray, language: String, skipText: Boolean, onProgress: (done: Int) -> Unit): Int {
        settle()
        actions?.onUpdateSettings?.invoke { it.copy(ocrLanguage = language) }
        val recognized = editing.withLock {
            val count = document.recognizePages(pages, language, skipText, onProgress)
            if (count > 0) opened.edits.apply(Changed(null))
            count
        }
        if (recognized > 0) {
            platform.notify(getPluralString(Res.plurals.ocr_recognized_pages, recognized, recognized))
        } else {
            platform.notify(getString(Res.string.ocr_nothing_recognized))
        }
        return recognized
    }

    /** Removes invisible OCR text layers from [pages] in-place (one undo step) and returns changed page count */
    suspend fun removeRecognizedText(pages: IntArray): Int {
        settle()
        val removed = editing.withLock {
            val count = document.removeRecognizedText(pages)
            if (count > 0) opened.edits.apply(Changed(null))
            count
        }
        if (removed > 0) {
            platform.notify(getPluralString(Res.plurals.remove_ocr_done, removed, removed))
        } else {
            platform.notify(getString(Res.string.remove_ocr_none_changed))
        }
        return removed
    }

    /** A PDF's layers; read again as one shows or hides */
    var layers by mutableStateOf<List<Layer>>(emptyList())

    fun toggleLayer(index: Int) = edit {
        document.toggleLayer(index)
        opened.edits.apply(Changed(null, layers = true))
    }

    /** Follows the marker, erasers and handles, each with the latest of their own */
    suspend fun follow() = kotlinx.coroutines.coroutineScope {
        launch {
            marking.receiveAsFlow().collectLatest { (from, to) -> selection = markedText(document, rows, list, zoom, from, to) }
        }
        launch {
            erasing.receiveAsFlow().collect { at ->
                editing.withLock {
                    val hit = annotAt(document, rows, list, zoom, at, density)?.takeIf { it.annot.type == Annot.INK } ?: return@withLock
                    try {
                        document.deleteAnnot(hit.page, hit.annot.id)
                        opened.edits.apply(Changed(hit.page))
                    } catch (e: IOException) {
                        notifyFailed(e)
                    }
                }
            }
        }
        launch {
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
    }
}

/** The reader's state for [opened], kept across configuration changes where it can be */
@Composable
internal fun rememberReaderState(opened: Opened, settings: Settings, rows: Rows, actions: ReaderActions): ReaderState {
    val resumed = remember(opened) { opened.annotating.also { opened.annotating = null } }
    val scope = rememberCoroutineScope()
    val platform = LocalPlatform.current
    val search = rememberSaveable(saver = SearchState.Saver) { SearchState() }
    val zoom = rememberSaveable(saver = ZoomState.Saver) { ZoomState() }
    val history = rememberSaveable(saver = HistorySaver) { mutableStateListOf() }
    val forwardHistory = rememberSaveable(saver = HistorySaver) { mutableStateListOf() }
    val anchor = rememberSaveable(stateSaver = PositionSaver) { mutableStateOf(opened.start) }
    val chrome = rememberSaveable { mutableStateOf(true) }
    val panel = rememberSaveable { mutableStateOf(false) }
    val tab = rememberSaveable { mutableStateOf(PanelTab.Contents) }
    val goTo = rememberSaveable { mutableStateOf(false) }
    val display = rememberSaveable { mutableStateOf(false) }
    val confirming = rememberSaveable { mutableStateOf<String?>(null) }
    val annotating = rememberSaveable { mutableStateOf(resumed != null) }
    val tool = rememberSaveable { mutableStateOf(resumed ?: Tool.Marker) }
    val signing = rememberSaveable { mutableStateOf(false) }
    val signingPad = rememberSaveable { mutableStateOf(false) }
    val stylusSeen = rememberSaveable { mutableStateOf(false) }
    val state = remember(opened) {
        ReaderState(
            opened, scope, platform,
            list = LazyListState(rows.rowOf(anchor.value.page)),
            zoom, search, history, forwardHistory, chrome, anchor, panel, tab, goTo, display, confirming,
            annotating, tool, signing, signingPad, stylusSeen,
        )
    }
    state.rows = rows
    state.settings = settings
    state.actions = actions
    state.density = LocalDensity.current.density
    state.dark = settings.dark ?: isSystemInDarkTheme()
    state.haptics = LocalHapticFeedback.current
    val document = opened.document
    state.outline = produceState<List<OutlineItem>?>(null, document, opened.edits.outlineChanges) { value = document.outline() }.value
    state.layers = produceState(emptyList(), document, opened.edits.layerChanges) {
        value = if (!document.isPdf) emptyList() else try {
            document.layers()
        } catch (e: IOException) {
            emptyList()
        }
    }.value
    state.labels = produceState<List<String?>?>(null, document, opened.edits.changes) { value = document.pageLabels() }.value
    state.hasFormFields = produceState(false, document, opened.edits.changes) {
        value = if (!document.isPdf) false else try {
            document.hasFormFields()
        } catch (_: IOException) {
            false
        }
    }.value
    // Listed at once, then checked on another thread, as the pages show meanwhile
    val signatures = produceState(SignatureList(), document) {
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
        // As listed but checked; the file read may hold others, as when it changed since
        value = SignatureList(checked?.takeIf { it.size == listed.size } ?: listed, checking = false)
    }.value
    state.signatures = signatures.items
    state.signaturesChecking = signatures.checking
    LaunchedEffect(state, rows) { state.follow() }
    return state
}

/** A document's signatures, and whether they're still being checked */
private class SignatureList(val items: List<SignatureInfo> = emptyList(), val checking: Boolean = false)
