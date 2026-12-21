package io.arrufat.trapezist.reader

import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type

/** Multiplicative zoom factor per keyboard or wheel step. */
internal const val ZoomStep = 1.15f

/** Dispatches reader keyboard shortcuts; returns `true` if [event] was consumed. */
internal fun ReaderSession.onKey(
    event: KeyEvent,
    onOpen: () -> Unit,
    onSave: () -> Unit,
    onClose: () -> Unit,
    onToggleFullscreen: (() -> Unit)? = null,
): Boolean {
    if (event.type != KeyEventType.KeyDown) return false
    val command = event.isCtrlPressed || event.isMetaPressed
    val shift = event.isShiftPressed
    if (command) {
        when (event.key) {
            Key.A -> if (shift && document.isPdf) {
                if (annotations.annotating) annotations.stopAnnotating() else annotations.annotating = true
            } else {
                return false
            }
            Key.B -> panel = !panel
            Key.C -> if (annotations.annotating && annotations.hasSelection) annotations.copySelected() else return false
            Key.X -> if (annotations.annotating && annotations.hasSelection) annotations.cutSelected() else return false
            Key.V -> if (annotations.annotating && annotations.annotClip != null) annotations.pasteAnnot() else return false
            Key.F -> search.active = true
            Key.G -> if (search.active) stepMatch(if (shift) -1 else 1) else return false
            Key.H -> toggleChrome()
            Key.L -> modal = ReaderModal.GoToPage
            Key.O -> if (shift) organize?.invoke() ?: return false else onOpen()
            Key.S -> if (opened.edits.unsaved && !opened.edits.saving) onSave() else return false
            Key.W -> onClose()
            Key.Z -> if (shift) redo() else undo()
            Key.Y -> redo()
            Key.Slash -> if (shift) modal = ReaderModal.Shortcuts else return false
            Key.Equals, Key.Plus, Key.NumPadAdd -> nav.zoomStep(ZoomStep)
            Key.Minus, Key.NumPadSubtract -> nav.zoomStep(1 / ZoomStep)
            Key.Zero, Key.NumPad0 -> nav.zoomStep(1 / nav.zoom.zoom)
            else -> return false
        }
        return true
    }
    if (event.isAltPressed) {
        when (event.key) {
            Key.DirectionLeft -> nav.back()
            Key.DirectionRight -> nav.forward()
            else -> return false
        }
        return true
    }
    when (event.key) {
        Key.Escape -> return dismiss()
        Key.F11 -> {
            val toggle = onToggleFullscreen ?: return false
            toggle()
        }
        Key.Delete -> {
            if (!annotations.annotating || !annotations.hasSelection) return false
            annotations.deleteSelected()
        }
        Key.PageDown -> nav.screen(1f)
        Key.PageUp -> nav.screen(-1f)
        Key.Spacebar -> nav.screen(if (shift) -1f else 1f)
        Key.MoveHome -> nav.toRow(0)
        Key.MoveEnd -> nav.toRow(nav.rows.rowCount - 1)
        Key.F3 -> if (search.active) stepMatch(if (shift) -1 else 1) else return false
        Key.DirectionDown -> nav.line(1f)
        Key.DirectionUp -> nav.line(-1f)
        Key.DirectionRight -> nav.across(1f)
        Key.DirectionLeft -> nav.across(-1f)
        else -> {
            if (search.active) return false
            when (event.key) {
                Key.F -> nav.screen(1f)
                Key.B -> nav.screen(-1f)
                Key.D -> nav.screen(0.5f)
                Key.U -> nav.screen(-0.5f)
                Key.J -> nav.line(1f)
                Key.K -> nav.line(-1f)
                Key.L -> if (shift) showLinks = !showLinks else nav.across(1f)
                Key.H -> nav.across(-1f)
                Key.R -> if (document.isReflowable) return false else rotateView(if (shift) -90 else 90)
                Key.N -> nav.turn(1)
                Key.P -> nav.turn(-1)
                Key.G -> nav.toRow(if (shift) nav.rows.rowCount - 1 else 0)
                Key.Slash -> if (shift) modal = ReaderModal.Shortcuts else search.active = true
                Key.LeftBracket -> nav.back()
                Key.RightBracket -> nav.forward()
                Key.Plus, Key.Equals, Key.NumPadAdd -> nav.zoomStep(ZoomStep)
                Key.Minus, Key.NumPadSubtract -> nav.zoomStep(1 / ZoomStep)
                Key.Zero, Key.W -> nav.zoomStep(1 / nav.zoom.zoom)
                else -> return false
            }
        }
    }
    return true
}

private fun ReaderSession.undo() {
    if (annotations.canUndo) annotations.undoOrRedo(false)
}

private fun ReaderSession.redo() {
    if (annotations.canRedo) annotations.undoOrRedo(true)
}
