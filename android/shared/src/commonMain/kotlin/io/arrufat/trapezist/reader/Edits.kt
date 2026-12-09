package io.arrufat.trapezist.reader

import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import io.arrufat.trapezist.core.Changed
import io.arrufat.trapezist.core.Document

/**
 * What's been done to an open document: which pages to draw again, and whether there's something to
 * undo, redo or save
 */
@Stable
class Edits(private val document: Document, private val thumbnails: Thumbnails) {
    private val pages = mutableStateMapOf<Int, Int>()
    private var all by mutableIntStateOf(0)

    var canUndo by mutableStateOf(false)
        private set
    var canRedo by mutableStateOf(false)
        private set

    /** Bumped by every change, to look at the annotations again */
    var changes by mutableIntStateOf(0)
        private set

    /** Bumped by every change to the outline, to read it again */
    var outlineChanges by mutableIntStateOf(0)
        private set

    /** Bumped as a layer shows or hides, to read them again */
    var layerChanges by mutableIntStateOf(0)
        private set

    /** The page the last change was on; null if it was on several */
    var lastChangedPage by mutableStateOf<Int?>(null)
        private set

    /** Changed since last written, or opened with changes a checkpoint kept */
    var unsaved by mutableStateOf(false)
        internal set

    var saving by mutableStateOf(false)
        internal set

    /** Carries on from [before], of the same document whose pages changed, as one with its pages anew */
    internal fun carryOn(before: Edits) {
        canUndo = before.canUndo
        canRedo = before.canRedo
        unsaved = before.unsaved
    }

    /** Bumped whenever [page] changes, to draw it again */
    fun revision(page: Int): Long = all.toLong() shl 32 or (pages[page] ?: 0).toLong()

    suspend fun apply(changed: Changed) {
        if (changed.layers) {
            // Every page drawn again, with nothing to save
            layerChanges++
            all++
            thumbnails.forget(null)
            return
        }
        if (changed.outline) {
            outlineChanges++
        } else if (!changed.metadata) {
            val page = changed.page
            if (page == null) all++ else pages[page] = (pages[page] ?: 0) + 1
            lastChangedPage = page
            thumbnails.forget(page)
            changes++
        }
        unsaved = true
        val (undo, redo) = document.undoable()
        canUndo = undo
        canRedo = redo
    }
}
