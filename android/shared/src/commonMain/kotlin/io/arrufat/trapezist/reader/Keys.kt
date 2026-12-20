package io.arrufat.trapezist.reader

import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEvent
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.type
import kotlinx.coroutines.launch

/** As the desktop's zoom steps */
internal const val ZoomStep = 1.15f

/** What a key that isn't a page's or a screen's scrolls, in dp */
private const val LineStep = 64f

/**
 * The desktop's keys (`keymap.zig`) that make sense here, for a keyboard on a tablet, a
 * Chromebook or in a browser. Letters alone only while nothing is typed into. True if handled.
 */
internal fun ReaderState.onKey(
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
                if (annotating) stopAnnotating() else annotating = true
            } else {
                return false
            }
            Key.B -> panel = !panel
            Key.C -> if (annotating && (picked != null || selectedField != null)) copySelectedAnnot() else return false
            Key.X -> if (annotating && (picked != null || selectedField != null)) cutSelectedAnnot() else return false
            Key.V -> if (annotating && annotClip != null) pasteAnnot() else return false
            Key.F -> search.active = true
            Key.G -> if (search.active) stepMatch(if (shift) -1 else 1) else return false
            Key.H -> toggleChrome()
            Key.L -> goTo = true
            Key.O -> if (shift) organize?.invoke() ?: return false else onOpen()
            Key.S -> if (opened.edits.unsaved && !opened.edits.saving) onSave() else return false
            Key.W -> onClose()
            Key.Z -> if (shift) redo() else undo()
            Key.Y -> redo()
            Key.Slash -> if (shift) showShortcuts = true else return false
            Key.Equals, Key.Plus, Key.NumPadAdd -> zoomStep(ZoomStep)
            Key.Minus, Key.NumPadSubtract -> zoomStep(1 / ZoomStep)
            Key.Zero, Key.NumPad0 -> zoomStep(1 / zoom.zoom)
            else -> return false
        }
        return true
    }
    if (event.isAltPressed) {
        when (event.key) {
            Key.DirectionLeft -> back()
            Key.DirectionRight -> forward()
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
            if (!annotating) return false
            when {
                picked != null -> deleteSelectedAnnot()
                selectedField != null -> {
                    val f = selectedField!!
                    selectedField = null
                    radioJoin = null
                    delete(f.page, f.annot.id)
                }
                else -> return false
            }
        }
        Key.PageDown -> screen(1f)
        Key.PageUp -> screen(-1f)
        Key.Spacebar -> screen(if (shift) -1f else 1f)
        Key.MoveHome -> toRow(0)
        Key.MoveEnd -> toRow(rows.rowCount - 1)
        Key.F3 -> if (search.active) stepMatch(if (shift) -1 else 1) else return false
        Key.DirectionDown -> line(1f)
        Key.DirectionUp -> line(-1f)
        Key.DirectionRight -> across(1f)
        Key.DirectionLeft -> across(-1f)
        // Letters, as the desktop's, unless typing a search
        else -> {
            if (search.active) return false
            when (event.key) {
                Key.F -> screen(1f)
                Key.B -> screen(-1f)
                Key.D -> screen(0.5f)
                Key.U -> screen(-0.5f)
                Key.J -> line(1f)
                Key.K -> line(-1f)
                Key.L -> if (shift) showLinks = !showLinks else across(1f)
                Key.H -> across(-1f)
                Key.R -> if (document.isReflowable) return false else rotateBy(if (shift) -90 else 90)
                Key.N -> turn(1)
                Key.P -> turn(-1)
                Key.G -> toRow(if (shift) rows.rowCount - 1 else 0)
                Key.Slash -> if (shift) showShortcuts = true else search.active = true
                Key.LeftBracket -> back()
                Key.RightBracket -> forward()
                Key.Plus, Key.Equals, Key.NumPadAdd -> zoomStep(ZoomStep)
                Key.Minus, Key.NumPadSubtract -> zoomStep(1 / ZoomStep)
                Key.Zero, Key.W -> zoomStep(1 / zoom.zoom)
                else -> return false
            }
        }
    }
    return true
}

private fun ReaderState.undo() {
    if (canUndo) undoOrRedo(false)
}

private fun ReaderState.redo() {
    if (canRedo) undoOrRedo(true)
}

/** By [screens] of what shows clear of the bars, or as many pages turned */
private fun ReaderState.screen(screens: Float) {
    if (paged) {
        turn(if (screens > 0) 1 else -1)
        return
    }
    val height = list.layoutInfo.viewportSize.height - clearTop - clearBottom
    // A little kept from the screen before, to read on from
    scope.launch { list.animateScrollBy(screens * height * 0.9f) }
}

/** Down by a line's worth, or a page turned when paged */
private fun ReaderState.line(by: Float) {
    if (paged) {
        turn(if (by > 0) 1 else -1)
        return
    }
    scope.launch { list.animateScrollBy(by * LineStep * density) }
}

/** Across a zoomed page; paged, a page turned the way the pages run */
private fun ReaderState.across(by: Float) {
    if (paged && !zoom.canPan) {
        turn(if ((by > 0) != rightToLeft) 1 else -1)
        return
    }
    zoom.panBy(-by * LineStep * density)
}

private fun ReaderState.toRow(row: Int) {
    scope.launch { turnTo(list, zoom, row.coerceAtLeast(0)) }
}
