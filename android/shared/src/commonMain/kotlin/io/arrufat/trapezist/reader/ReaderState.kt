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
import androidx.compose.runtime.mutableIntStateOf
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
import io.arrufat.trapezist.Platform
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.BookmarkEdit
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.Layer
import io.arrufat.trapezist.core.SearchMatch
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.Size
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
import org.jetbrains.compose.resources.stringResource

/** A note's icon's size in points, as the core makes it */
private const val NoteIcon = 20f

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
    /** Once a stylus has drawn, fingers only scroll and zoom: a resting palm draws nothing */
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
        can = { index, edit -> opened.document.canEditBookmark(index, edit) },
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
        naming = Naming(-1, bookmarkName(labels.pageLabel(page)), page, top.coerceIn(0f, document.pageSizes[page].height))
    }

    /** "Page 12", as a new bookmark's name */
    var bookmarkName: (String) -> String = { it }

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
    var placing by mutableStateOf<Placing?>(null)

    /** A shape or redaction box being dragged out */
    var draft by mutableStateOf<Draft?>(null)

    /** Asks for a picture to put on the page in view */
    var pickPicture: () -> Unit = {}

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
    lateinit var cantEdit: String
    lateinit var noApp: String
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

    var properties by mutableStateOf(false)

    /** The PDF tools sheet */
    var tools by mutableStateOf(false)

    /** Whether this reader offers the PDF tools */
    var canRunTools by mutableStateOf(false)

    /** Turns the view clockwise by as many degrees, a multiple of 90; the pages stay as they are */
    var rotateBy: (Int) -> Unit = {}

    /** Every link's area shows, as the desktop's Highlight Links */
    var showLinks by mutableStateOf(false)

    /** The bars stay whatever happens, as on tablets */
    var keepsChrome by mutableStateOf(false)

    /** Kept in view while searching or annotating */
    val chromeVisible: Boolean get() = chrome || keepsChrome || search.active || annotating

    val shownTab: PanelTab get() = if (tab == PanelTab.Results && !search.active) PanelTab.Contents else tab

    val canUndo: Boolean get() = opened.edits.canUndo || sketch?.isEmpty == false
    val canRedo: Boolean get() = opened.edits.canRedo && sketch == null

    /** Something's open that going back closes */
    val canDismiss: Boolean get() = selection != null || placing != null || picked != null || search.active || annotating

    /** The innermost of what's open closes, as going back would; false if nothing was */
    fun dismiss(): Boolean {
        when {
            selection != null -> selection = null
            placing != null -> endPlacing(false)
            picked != null -> picked = null
            search.active -> search.close()
            annotating -> stopAnnotating()
            else -> return false
        }
        return true
    }

    fun edit(block: suspend () -> Unit) {
        scope.launch {
            try {
                editing.withLock { block() }
            } catch (e: IOException) {
                platform.notify(e.message ?: cantEdit)
            }
        }
    }

    fun editPage(page: Int, block: suspend () -> Unit) = edit {
        block()
        opened.edits.apply(Changed(page))
    }

    fun delete(page: Int, id: Int) = editPage(page) { document.deleteAnnot(page, id) }

    /** Marks [selected] as the marker would; [pick] to show what it can become after */
    fun mark(selected: Selection, pick: Boolean) {
        val kind = settings.markKind
        val color = settings.markColor
        editPage(selected.page) {
            val id = document.addMarkup(selected.page, kind, selected.rects, color)
            if (pick) picked = Picked(selected.page, id, kind, color, 0f, selected.rects)
        }
    }

    /** What's picked made another kind, color or width; the marker or pen then makes the same */
    fun restyle(kind: Markup?, color: Int, width: Float) {
        if (kind != null) {
            actions?.onUpdateSettings { it.copy(markKind = kind, markColor = color) }
        } else if (picked?.shape == true) {
            actions?.onUpdateSettings { it.copy(shapeColor = color, shapeWidth = width) }
        } else {
            actions?.onUpdateSettings { it.copy(penColor = color, penWidth = width) }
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
            picked = Picked(was.page, id, kind, color, width, was.rects, was.comment, was.styled, was.shape)
        }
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
                    document.addSignature(done.page, done.signature!!, x0, y0, x1 - x0, y1 - y0)
                } else {
                    document.reframe(done.page, done.id, done.from, done.box)
                }
            }
        }
    }

    fun undoOrRedo(redo: Boolean) {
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
                if (changed.pages) actions?.onPagesChanged(positionOf(list, rows) ?: Position(), tool.takeIf { annotating })
            }
        }
    }

    /** Keeps the drawing in progress and puts the signature being placed where it is */
    fun settle() {
        addSketch()
        endPlacing(true)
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
        edit {
            val pages = document.applyRedactions()
            if (pages > 0) {
                opened.edits.apply(Changed(null))
                platform.notify(getPluralString(Res.plurals.redacted_pages, pages, pages))
            }
        }
    }

    /**
     * A picture from an image file's bytes in the middle of the page in view, half its width at
     * most, then moved and sized as a signature is placed
     */
    fun placePicture(image: ByteArray) {
        settle()
        val (on, size, box) = boxInView { Size(it.width / 2, it.height / 3) }
        val (x, y, width, height) = box
        editPage(on) {
            val id = document.addImage(on, image, x, y, width, height)
            val added = document.annots(on).firstOrNull { it.id == id } ?: return@editPage
            val aspect = (added.x1 - added.x0) / (added.y1 - added.y0)
            if (aspect > 0) placing = Placing(on, id, null, added.rect, aspect, size)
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

    /** Every jump can be gone back from */
    val jump: Jump = { target, y ->
        positionOf(list, rows)?.let {
            history += it
            if (history.size > HistoryDepth) history.removeAt(0)
        }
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
            Annot.NOTE -> noting = listed.annot.noting(listed.page)
            Annot.FREE_TEXT -> writing = listed.annot.writing(listed.page)
        }
    }

    fun openLink(uri: String) = openUri(platform, uri, noApp)

    /** A tap on the pages: a field being filled is done and a signature put where it was moved */
    fun tap(at: Offset) {
        if (selection != null || picked != null || filling != null || placing != null) {
            selection = null
            picked = null
            endPlacing(true)
            return
        }
        scope.launch { handleTap(at) }
    }

    private suspend fun handleTap(at: Offset) {
        val point = pagePointAt(rows, list, zoom, at)
        if (point == null) {
            if (!turnAt(at) && !keepsChrome) chrome = !chrome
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
        if (annotating && tool == Tool.Text) {
            val hit = annotAt(annots, point, density)?.takeIf { it.annot.type == Annot.FREE_TEXT }
            // Text changed, else new text with its first line where it's tapped
            writing = hit?.annot?.writing(hit.page) ?: settings.let {
                Writing(point.page, 0, point.x, point.y - it.freeTextSize * 0.6f, "", it.freeTextFont, it.freeTextSize, it.freeTextColor)
            }
            return
        }
        if (annotating && tool == Tool.Note) {
            val hit = annotAt(annots, point, density)?.takeIf { it.annot.type == Annot.NOTE }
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
                isSafe(uri) -> openLink(uri)
                else -> confirming = uri
            }
            return
        }
        val hit = if (document.isPdf) annotAt(annots, point, density) else null
        when {
            hit == null -> if (!turnAt(at) && !keepsChrome) chrome = !chrome
            hit.annot.type == Annot.NOTE -> noting = hit.annot.noting(hit.page)
            hit.annot.type == Annot.FREE_TEXT -> writing = hit.annot.writing(hit.page)
            hit.annot.type == Annot.STAMP -> hit.annot.let {
                placing = Placing(hit.page, it.id, null, it.rect, (it.x1 - it.x0) / (it.y1 - it.y0), document.pageSizes[hit.page])
            }
            else -> picked = hit.annot.picked(hit.page)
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

    /** A word under a long press, selected */
    fun selectWord(at: Offset) {
        scope.launch {
            val point = pagePointAt(rows, list, zoom, at) ?: return@launch
            val word = document.selectWord(point.page, point.x, point.y)
            if (word != null && !word.isEmpty) {
                haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                selection = word
            }
        }
    }

    /** A pen or marker stroke, or a shape or box dragged, moved from [from] to [to], in pixels on screen */
    fun drawTo(from: Offset, to: Offset) {
        if (tool == Tool.Shape || tool == Tool.Redact) {
            var on = drawSession.strokeOn
            var active = draft
            if (on == null || active == null) {
                val start = pagePointAt(rows, list, zoom, from) ?: return
                on = placementOf(rows, list, zoom, start.page) ?: return
                drawSession.strokeOn = on
                val shape = settings.shapeKind.takeIf { tool == Tool.Shape }
                active = Draft(start.page, shape, settings.shapeColor, settings.shapeWidth, on.toPoints(from))
                draft = active
            }
            val size = document.pageSizes[active.page]
            val point = on.toPoints(to)
            active.to = Offset(point.x.coerceIn(0f, size.width), point.y.coerceIn(0f, size.height))
            return
        }
        if (tool == Tool.Pen) {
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
            editPage(drafted.page) {
                val shape = drafted.shape
                if (shape == null) {
                    document.addRedaction(drafted.page, drafted.box)
                } else {
                    val (a, b) = drafted.from to drafted.to
                    document.addShape(drafted.page, shape, a.x, a.y, b.x, b.y, drafted.color, drafted.width)
                }
            }
            return
        }
        if (tool == Tool.Pen) {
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
        val drags = tool == Tool.Marker || tool == Tool.Pen || tool == Tool.Shape || tool == Tool.Redact
        return drags && (stylus || !stylusSeen)
    }

    fun panelContent(): PanelContent = PanelContent(
        outline,
        labels,
        currentPage.value,
        document.pageSizes,
        opened.thumbnails,
        opened.edits,
        dark,
        search.takeIf { it.active },
        document::annots.takeIf { document.isPdf },
        organize,
        bookmarks,
        layers,
        ::toggleLayer,
    )

    /** A PDF's metadata changed, by key; saved with the document */
    suspend fun setProperties(changed: Map<String, String>) {
        try {
            editing.withLock { for ((key, value) in changed) document.setMetadata(key, value) }
            opened.edits.touched()
        } catch (e: IOException) {
            platform.notify(e.message ?: cantEdit)
        }
    }

    /** The Crop margins sheet, and whether it's cropping */
    var cropSheet by mutableStateOf(false)
    var cropBusy by mutableStateOf(false)

    fun crop(choice: CropChoice) {
        settle()
        cropBusy = true
        scope.launch {
            try {
                editing.withLock {
                    val changed = document.cropPages(choice.pages, choice.margin, choice.toContent, choice.sameSize)
                    opened.edits.apply(changed)
                }
                cropSheet = false
                actions?.onPagesChanged(positionOf(list, rows) ?: Position(), tool.takeIf { annotating })
            } catch (e: IOException) {
                platform.notify(e.message ?: cantEdit)
            } finally {
                cropBusy = false
            }
        }
    }

    /** A PDF's layers; read again as one shows or hides */
    var layers by mutableStateOf<List<Layer>>(emptyList())
    var layerChanges by mutableIntStateOf(0)

    fun toggleLayer(index: Int) = edit {
        document.toggleLayer(index)
        layerChanges++
        opened.edits.redrawAll()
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
                        platform.notify(e.message ?: cantEdit)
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
            zoom, search, history, chrome, anchor, panel, tab, goTo, display, confirming,
            annotating, tool, signing, signingPad, stylusSeen,
        )
    }
    state.rows = rows
    state.settings = settings
    state.actions = actions
    state.density = LocalDensity.current.density
    state.dark = settings.dark ?: isSystemInDarkTheme()
    state.haptics = LocalHapticFeedback.current
    state.cantEdit = stringResource(Res.string.cant_edit)
    state.noApp = stringResource(Res.string.no_app_for_link)
    val pageName = stringResource(Res.string.page_named, "%s")
    state.bookmarkName = { label -> pageName.replace("%s", label) }
    val document = opened.document
    state.outline = produceState<List<OutlineItem>?>(null, document, opened.edits.outlineChanges) { value = document.outline() }.value
    state.layers = produceState(emptyList(), document, state.layerChanges) {
        value = if (!document.isPdf) emptyList() else try {
            document.layers()
        } catch (e: IOException) {
            emptyList()
        }
    }.value
    state.labels = produceState<List<String?>?>(null, document) { value = document.pageLabels() }.value
    LaunchedEffect(state, rows) { state.follow() }
    return state
}
