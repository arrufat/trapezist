package io.arrufat.trapezist.reader

import androidx.compose.runtime.MutableState
import androidx.compose.runtime.Stable
import androidx.compose.runtime.State
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import io.arrufat.trapezist.PickedFile
import io.arrufat.trapezist.Platform
import io.arrufat.trapezist.ViewerHost
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.FieldKind
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.Picture
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.core.Shape
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.Size
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.resources.*
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.receiveAsFlow
import kotlinx.coroutines.launch
import kotlinx.io.IOException
import org.jetbrains.compose.resources.getPluralString
import org.jetbrains.compose.resources.getString

/** Default sticky-note icon size in PDF points. */
internal const val NoteIcon = 20f

/** Default caret icon size in PDF points. */
internal const val CaretIcon = 16f

/** Delay in milliseconds after pen lift before strokes commit as one ink annotation. */
private const val PenRest = 1000L

/** Duration in milliseconds an added ink sketch stays overlaid while the page re-renders. */
private const val SketchFade = 600L

internal class DrawSession(
    var resting: Job? = null,
    var strokeOn: Placement? = null,
    var marked: Pair<Offset, Offset>? = null,
)

/**
 * Owns annotation mode, active tool, text/area/annotation selection, live drafts, ink sketches,
 * signature/stamp placement, internal annotation clipboard, and option-bar style mutations.
 */
@Stable
internal class AnnotationSession(
    private val editor: DocumentEditor,
    private val nav: ReaderNavigation,
    private val scope: CoroutineScope,
    private val platform: Platform,
    private val settingsState: State<Settings>,
    private val hostState: State<ViewerHost>,
    private val pickers: ReaderPickers,
    private val showModal: (ReaderModal?) -> Unit,
    annotatingState: MutableState<Boolean>,
    toolState: MutableState<Tool>,
    stylusSeenState: MutableState<Boolean>,
) {
    private val document get() = editor.document
    private val opened get() = editor.opened
    private val settings get() = settingsState.value

    var annotating by annotatingState
    var tool by toolState

    /** Once a stylus draws, finger drags revert to scrolling and zooming for pen strokes. */
    var stylusSeen by stylusSeenState

    var selection by mutableStateOf<Selection?>(null)
    var dragging by mutableStateOf(false)
    var picked by mutableStateOf<Picked?>(null)
    var filling by mutableStateOf<Listed?>(null)
    var placing by mutableStateOf<Placing?>(null)
    var draft by mutableStateOf<Draft?>(null)
    var polygonDraft by mutableStateOf<PolygonDraft?>(null)
    var areaSelection by mutableStateOf<AreaSelection?>(null)
    var selectedField by mutableStateOf<Listed?>(null)
    var radioJoin: Pair<Int, Int>? = null
    var imageHit by mutableStateOf<EmbeddedImageHit?>(null)
    var changingStampImage: Pair<Int, Int>? = null
    var annotClip by mutableStateOf<ByteArray?>(null)
    var pendingAttachment by mutableStateOf<PickedFile?>(null)

    var sketch by mutableStateOf<Sketch?>(null)
    val added = mutableStateListOf<Sketch>()
    val drawSession = DrawSession()

    val drags = Channel<Pair<Boolean, Offset>>(Channel.CONFLATED)
    val marking = Channel<Pair<Offset, Offset>>(Channel.CONFLATED)
    val erasing = Channel<Offset>(Channel.UNLIMITED)

    val selectedAnnotType: Int?
        get() = when {
            placing != null && placing!!.id != 0 -> Annot.STAMP
            picked != null -> picked!!.annotType
            selectedField != null -> Annot.WIDGET
            else -> null
        }

    val activeOptionsKind: OptionsKind?
        get() = optionsKindFor(
            tool = tool,
            selectedAnnotType = selectedAnnotType,
            hasPolygonDraft = polygonDraft != null && polygonDraft!!.corners.isNotEmpty(),
        )

    val hasSelection: Boolean get() = selectedTarget() != null

    val canUndo: Boolean
        get() = opened.edits.canUndo || sketch?.isEmpty == false || polygonDraft?.corners?.isNotEmpty() == true

    val canRedo: Boolean
        get() = opened.edits.canRedo && sketch == null && polygonDraft == null

    private fun updateSettings(change: (Settings) -> Settings) = hostState.value.onUpdateSettings(change)

    // --- Option-bar mutations (called directly by AnnotateOptionsBar) ---

    fun setMarkupKind(kind: Markup) {
        val cur = picked?.takeIf { it.kind != null }
        if (cur != null) restyle(kind, cur.color, cur.width) else updateSettings { it.copy(markKind = kind) }
    }

    fun setMarkupColor(color: Int) {
        val cur = picked?.takeIf { it.kind != null }
        if (cur != null) restyle(cur.kind, color, cur.width) else updateSettings { it.copy(markColor = color) }
    }

    fun setNoteColor(color: Int) {
        val cur = picked?.takeIf { it.annotType == Annot.NOTE }
        if (cur != null) restyle(null, color, cur.width) else updateSettings { it.copy(noteColor = color) }
    }

    fun setCaretColor(color: Int) {
        val cur = picked?.takeIf { it.annotType == Annot.CARET }
        if (cur != null) restyle(null, color, cur.width) else updateSettings { it.copy(caretColor = color) }
    }

    fun setFreeTextFont(font: TextFont) {
        val cur = picked?.takeIf { it.annotType == Annot.FREE_TEXT }
        if (cur != null) restyleFreeText(font, cur.fontSize, cur.color) else updateSettings { it.copy(freeTextFont = font) }
    }

    fun setFreeTextSize(size: Float) {
        val cur = picked?.takeIf { it.annotType == Annot.FREE_TEXT }
        if (cur != null) restyleFreeText(cur.font, size, cur.color) else updateSettings { it.copy(freeTextSize = size) }
    }

    fun setFreeTextColor(color: Int) {
        val cur = picked?.takeIf { it.annotType == Annot.FREE_TEXT }
        if (cur != null) restyleFreeText(cur.font, cur.fontSize, color) else updateSettings { it.copy(freeTextColor = color) }
    }

    fun setPenWidth(width: Float) {
        val cur = picked?.takeIf { it.annotType == Annot.INK }
        if (cur != null) restyle(null, cur.color, width) else updateSettings { it.copy(penWidth = width) }
    }

    fun setPenColor(color: Int) {
        val cur = picked?.takeIf { it.annotType == Annot.INK }
        if (cur != null) restyle(null, color, cur.width) else updateSettings { it.copy(penColor = color) }
    }

    fun setShapeKind(shape: Shape) {
        finishPolygon()
        updateSettings { it.copy(shapeKind = shape) }
    }

    fun setShapeWidth(width: Float) {
        val cur = picked?.takeIf { it.shape }
        if (cur != null) restyle(null, cur.color, width) else updateSettings { it.copy(shapeWidth = width) }
    }

    fun setShapeColor(color: Int) {
        val cur = picked?.takeIf { it.shape }
        if (cur != null) restyle(null, color, cur.width) else updateSettings { it.copy(shapeColor = color) }
    }

    fun setFieldKind(kind: FieldKind) {
        radioJoin = null
        updateSettings { it.copy(fieldKind = kind) }
    }

    fun setRedactColor(color: Int) {
        val cur = picked?.takeIf { it.annotType == Annot.REDACT }
        if (cur != null) restyle(null, color, cur.width) else updateSettings { it.copy(redactColor = color) }
    }

    fun editRedactOverlayText() {
        showModal(ReaderModal.RedactOverlayText)
    }

    fun commentSelected() {
        val sel = picked ?: return
        picked = null
        showModal(
            ReaderModal.Note(
                Noting(
                    page = sel.page,
                    id = sel.id,
                    text = sel.comment,
                    isNote = sel.annotType == Annot.NOTE,
                    isCaret = sel.annotType == Annot.CARET,
                    color = sel.color,
                ),
            ),
        )
    }

    // --- Core annotation edits ---

    /** Marks [selected] text with the current marker kind and color; selects it when [pick] is `true`. */
    fun mark(selected: Selection, pick: Boolean) {
        val kind = settings.markKind
        val color = settings.markColor
        editor.editPage(selected.page) {
            val id = document.addMarkup(selected.page, kind, selected.rects, color)
            if (pick) picked = Picked(selected.page, id, kind.type, kind, color, 0f, selected.rects)
        }
    }

    fun redactSelection(selected: Selection) {
        val fill = settings.redactColor
        val text = settings.redactOverlayText
        val repeat = settings.redactOverlayRepeat
        editor.editPage(selected.page) {
            document.addRedaction(selected.page, selected.rects, fill, text, repeat)
        }
    }

    fun addLinksToSelection(selected: Selection, uri: String) {
        editor.editPage(selected.page) {
            document.addLinks(selected.page, selected.rects, uri)
            platform.notify(getString(Res.string.link_added))
        }
    }

    /** Restyles [picked] and updates the corresponding tool defaults. */
    fun restyle(kind: Markup?, color: Int, width: Float) {
        val was = picked
        when {
            kind != null -> updateSettings { it.copy(markKind = kind, markColor = color) }
            was?.shape == true -> updateSettings { it.copy(shapeColor = color, shapeWidth = width) }
            was?.annotType == Annot.NOTE -> updateSettings { it.copy(noteColor = color) }
            was?.annotType == Annot.CARET -> updateSettings { it.copy(caretColor = color) }
            was?.annotType == Annot.REDACT -> updateSettings { it.copy(redactColor = color) }
            else -> updateSettings { it.copy(penColor = color, penWidth = width) }
        }
        editor.edit {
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
            picked = cur.copy(
                id = id,
                annotType = kind?.type ?: cur.annotType,
                kind = kind,
                color = color,
                width = width,
            )
        }
    }

    fun restyleFreeText(font: TextFont, size: Float, color: Int) {
        updateSettings { it.copy(freeTextFont = font, freeTextSize = size, freeTextColor = color) }
        val cur = picked?.takeIf { it.annotType == Annot.FREE_TEXT } ?: return
        editor.edit {
            document.updateFreeText(cur.page, cur.id, cur.comment, font, size, color)
            opened.edits.apply(Changed(cur.page))
            val updated = document.annots(cur.page).firstOrNull { it.id == cur.id }
            picked = updated?.picked(cur.page) ?: cur.copy(
                color = color,
                width = 0f,
                styled = true,
                shape = false,
                font = font,
                fontSize = size,
            )
        }
    }

    fun updateRedactOverlayText(text: String) {
        updateSettings { it.copy(redactOverlayText = text) }
        val cur = picked?.takeIf { it.annotType == Annot.REDACT } ?: return
        editor.edit {
            document.setOverlayText(cur.page, cur.id, text)
            opened.edits.apply(Changed(cur.page))
            picked = cur.copy(overlayText = text)
        }
    }

    fun updateRedactOverlayRepeat(repeat: Boolean) {
        updateSettings { it.copy(redactOverlayRepeat = repeat) }
        val cur = picked?.takeIf { it.annotType == Annot.REDACT } ?: return
        editor.edit {
            document.setOverlayRepeat(cur.page, cur.id, repeat)
            opened.edits.apply(Changed(cur.page))
            picked = cur.copy(overlayRepeat = repeat)
        }
    }

    fun copyAnnot(page: Int, id: Int) {
        scope.launch {
            editor.tryEdit {
                annotClip = document.copyAnnot(page, id)
                platform.notify(getString(Res.string.annot_copied))
            }
        }
    }

    fun cutAnnot(page: Int, id: Int) {
        scope.launch {
            editor.tryEdit {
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

    fun copySelected() {
        val (page, id) = selectedTarget() ?: return
        copyAnnot(page, id)
    }

    fun cutSelected() {
        val (page, id) = selectedTarget() ?: return
        cutAnnot(page, id)
    }

    fun deleteSelected() {
        val p = placing
        if (p != null && p.id != 0) {
            placing = null
            picked = null
            editor.deleteAnnot(p.page, p.id)
            return
        }
        val f = selectedField
        if (f != null) {
            selectedField = null
            if (radioJoin == (f.page to f.annot.id)) radioJoin = null
            editor.deleteAnnot(f.page, f.annot.id)
            return
        }
        val sel = picked ?: return
        picked = null
        editor.deleteAnnot(sel.page, sel.id)
    }

    private fun selectedTarget(): Pair<Int, Int>? = when {
        placing != null && placing!!.id != 0 -> placing!!.page to placing!!.id
        picked != null -> picked!!.page to picked!!.id
        selectedField != null -> selectedField!!.page to selectedField!!.annot.id
        else -> null
    }

    fun pasteAnnot() {
        val clip = annotClip ?: return
        val center = nav.viewportCenter()
        val targetPage = center?.page ?: nav.currentPage.value
        editor.editPage(targetPage) {
            val id = document.pasteAnnot(targetPage, clip, center?.x, center?.y)
            val pasted = document.annots(targetPage).firstOrNull { it.id == id }
            if (pasted != null) picked = selectAnnotWithExtras(targetPage, pasted)
            platform.notify(getString(Res.string.annot_pasted))
        }
    }

    suspend fun selectAnnotWithExtras(page: Int, annot: Annot): Picked = if (annot.type == Annot.REDACT) {
        val text = document.overlayText(page, annot.id).orEmpty()
        val repeat = document.overlayRepeats(page, annot.id)
        annot.picked(page, text, repeat)
    } else {
        annot.picked(page)
    }

    fun requestChangeStampImage() {
        val target = when {
            placing != null && placing!!.id != 0 -> placing!!.page to placing!!.id
            picked != null && picked!!.annotType == Annot.STAMP -> picked!!.page to picked!!.id
            else -> return
        }
        changingStampImage = target
        pickers.pickPicture()
    }

    fun openFieldProperties(field: Listed? = selectedField) {
        val target = field ?: return
        scope.launch {
            editor.tryEdit {
                val props = document.fieldProps(target.page, target.annot.id)
                showModal(ReaderModal.FieldProps(FieldPropsEditing(target, props)))
            }
        }
    }

    // --- Polygon, ink, placement, and redaction workflows ---

    fun finishPolygon() {
        val poly = polygonDraft ?: return
        polygonDraft = null
        if (poly.corners.size < 3) return
        val pts = poly.pointsArray()
        editor.editPage(poly.page) {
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

    suspend fun handlePolygonTap(at: Offset) {
        val point = pagePointAt(nav.rows, nav.list, nav.zoom, at) ?: return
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

    fun addSketch() {
        drawSession.resting?.cancel()
        val done = sketch?.takeUnless { it.isEmpty }
        sketch = null
        if (done != null) {
            added += done
            editor.edit {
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
            editor.editPage(done.page) {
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
            editor.edit {
                editor.apply(if (redo) document.redo() else document.undo())
            }
        }
    }

    /** Commits any in-progress polygon, sketch, or signature placement and clears transient overlays. */
    fun settle() {
        finishPolygon()
        addSketch()
        endPlacing(true)
        pendingAttachment = null
        areaSelection = null
        imageHit = null
    }

    fun switchTool(next: Tool) {
        settle()
        tool = next
        radioJoin = null
        if (next != Tool.Select) picked = null
        if (next != Tool.FormField) selectedField = null
    }

    fun stopAnnotating() {
        settle()
        annotating = false
        picked = null
        selectedField = null
        radioJoin = null
    }

    fun askToApplyRedactions() {
        settle()
        scope.launch {
            editor.awaitIdle()
            if (document.hasRedactions()) {
                showModal(ReaderModal.ConfirmRedactions)
            } else {
                platform.notify(getString(Res.string.nothing_to_redact))
            }
        }
    }

    fun applyRedactions() {
        showModal(null)
        picked = null
        editor.edit {
            val pages = document.applyRedactions()
            if (pages > 0) {
                opened.edits.apply(Changed(null))
                platform.notify(getPluralString(Res.plurals.redacted_pages, pages, pages))
            }
        }
    }

    /** Places a picked image on the current page, or replaces the image of [changingStampImage]. */
    fun placePicture(image: Picture) {
        val replacing = changingStampImage
        changingStampImage = null
        if (replacing != null) {
            val (page, id) = replacing
            editor.editPage(page) {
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
        val (on, size, box) = nav.boxInView { Size(it.width / 2, it.height / 3) }
        val (x, y, width, height) = box
        editor.editPage(on) {
            val id = document.addImage(on, image, x, y, width, height)
            val addedAnnot = document.annots(on).firstOrNull { it.id == id } ?: return@editPage
            val aspect = (addedAnnot.x1 - addedAnnot.x0) / (addedAnnot.y1 - addedAnnot.y0)
            if (aspect > 0) placing = Placing(on, id, null, addedAnnot.rect, aspect, size)
            picked = addedAnnot.picked(on)
        }
    }

    fun placeSignature(signature: Signature) {
        val signatures = platform.signatures ?: return
        scope.launch {
            val aspect = aspectOf(signatures, signature).takeIf { it > 0 } ?: return@launch
            val (on, size, box) = nav.boxInView {
                val width = minOf(it.width / 3, it.height / 6 * aspect)
                Size(width, width / aspect)
            }
            val (x, y, width, height) = box
            endPlacing(true)
            placing = Placing(on, 0, signature, floatArrayOf(x, y, x + width, y + height), aspect, size)
        }
    }

    // --- Area, image, word selection, and drawing gestures ---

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

    private suspend fun areaPng(area: AreaSelection) =
        document.renderAreaPng(area.page, area.box[0], area.box[1], area.box[2], area.box[3], 2f)

    fun copyAreaImage(area: AreaSelection) = editor.attempt(after = { areaSelection = null }) {
        editor.copyImage(areaPng(area))
    }

    fun saveAreaImage(area: AreaSelection) = editor.attempt(after = { areaSelection = null }) {
        pickers.saveBytes("${document.name}-p${area.page + 1}.png", "image/png", areaPng(area))
    }

    fun redactArea(area: AreaSelection) {
        areaSelection = null
        editor.editPage(area.page) {
            document.addRedaction(area.page, area.box, settings.redactColor, settings.redactOverlayText, settings.redactOverlayRepeat)
        }
    }

    fun copyEmbeddedImage(hit: EmbeddedImageHit) = editor.copyEmbeddedImage(hit) { imageHit = null }

    fun saveEmbeddedImage(hit: EmbeddedImageHit) = editor.saveEmbeddedImage(hit) { imageHit = null }

    fun openAnnot(listed: Listed) {
        nav.jump(listed.page, maxOf(0f, listed.annot.y0 - 72f))
        when (listed.annot.type) {
            Annot.NOTE, Annot.CARET -> showModal(ReaderModal.Note(listed.annot.noting(listed.page)))
            Annot.FREE_TEXT -> showModal(ReaderModal.WriteText(listed.annot.writing(listed.page)))
            Annot.FILE_ATTACHMENT -> editor.openAttachmentAnnot(listed.page, listed.annot.id)
            else -> scope.launch { picked = selectAnnotWithExtras(listed.page, listed.annot) }
        }
    }

    fun replyToAnnot(listed: Listed) {
        nav.jump(listed.page, maxOf(0f, listed.annot.y0 - 72f))
        showModal(ReaderModal.Note(listed.annot.noting(listed.page)))
    }

    fun selectWord(at: Offset) {
        scope.launch {
            val point = pagePointAt(nav.rows, nav.list, nav.zoom, at) ?: return@launch
            val word = document.selectWord(point.page, point.x, point.y)
            if (word != null && !word.isEmpty) {
                nav.haptics.performHapticFeedback(HapticFeedbackType.LongPress)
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
                    nav.haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                    selection = null
                    imageHit = EmbeddedImageHit(point.page, point.x, point.y)
                }
            }
        }
    }

    fun draws(stylus: Boolean): Boolean {
        if (stylus) stylusSeen = true
        if (pendingAttachment != null) return false
        if (tool == Tool.Shape && settings.shapeKind == Shape.Polygon) return false
        return tool.drags != null && (tool.drags != Drag.Stroke || stylus || !stylusSeen)
    }

    fun drawTo(from: Offset, to: Offset) {
        if (tool.drags == Drag.Box) {
            var on = drawSession.strokeOn
            var active = draft
            if (on == null || active == null) {
                val start = pagePointAt(nav.rows, nav.list, nav.zoom, from) ?: return
                on = placementOf(nav.rows, nav.list, nav.zoom, start.page) ?: return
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
                val start = pagePointAt(nav.rows, nav.list, nav.zoom, from) ?: return
                val penColor = settings.penColor
                val penWidth = settings.penWidth
                val was = sketch
                if (was != null && (was.page != start.page || was.color != penColor || was.width != penWidth)) addSketch()
                drawSession.resting?.cancel()
                on = placementOf(nav.rows, nav.list, nav.zoom, start.page) ?: return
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
                    editor.editPage(drafted.page) {
                        val id = document.addField(drafted.page, kind, box[0], box[1], box[2], box[3], join)
                        val addedAnnot = document.annots(drafted.page).firstOrNull { it.id == id }
                        if (addedAnnot != null) {
                            selectedField = Listed(drafted.page, addedAnnot)
                            if (kind == FieldKind.Radio) radioJoin = drafted.page to id
                        }
                    }
                }
                DraftKind.Redact -> {
                    val fill = drafted.color
                    val overlayText = settings.redactOverlayText
                    val overlayRepeat = settings.redactOverlayRepeat
                    editor.editPage(drafted.page) {
                        val id = document.addRedaction(drafted.page, drafted.box, fill, overlayText, overlayRepeat)
                        document.annots(drafted.page).firstOrNull { it.id == id }?.let {
                            picked = it.picked(drafted.page, overlayText, overlayRepeat)
                        }
                    }
                }
                DraftKind.Shape -> {
                    val shape = drafted.shape ?: return
                    if (shape == Shape.Polygon) return
                    editor.editPage(drafted.page) {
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
            val selected = markedText(document, nav.rows, nav.list, nav.zoom, from, to)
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

    /** Collects live marker previews, stylus eraser hits, and selection-handle drags. */
    suspend fun follow() = coroutineScope {
        launch {
            marking.receiveAsFlow().collectLatest { (from, to) ->
                selection = markedText(document, nav.rows, nav.list, nav.zoom, from, to)
            }
        }
        launch {
            erasing.receiveAsFlow().collect { at ->
                editor.tryEdit {
                    val hit = annotAt(document, nav.rows, nav.list, nav.zoom, at, nav.density)
                        ?.takeIf { it.annot.type == Annot.INK }
                        ?: return@tryEdit
                    document.deleteAnnot(hit.page, hit.annot.id)
                    opened.edits.apply(Changed(hit.page))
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
                        nav.haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
                    }
                    selection = moved
                }
            }
        }
    }
}
