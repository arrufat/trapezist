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
 * What's been done to an open document: which pages changed, so they're drawn again, and
 * whether there's something to undo, to redo, or to save
 */
@Stable
class Edits {
    private val pages = mutableStateMapOf<Int, Int>()
    private var all by mutableIntStateOf(0)

    var canUndo by mutableStateOf(false)
        private set
    var canRedo by mutableStateOf(false)
        private set

    /** Bumped by every change, to look at the annotations again */
    var changes by mutableIntStateOf(0)
        private set

    /** Changed since the original was last written */
    var unsaved by mutableStateOf(false)
        private set

    /** While it's written */
    var saving by mutableStateOf(false)
        internal set

    /** Bumped whenever [page] changes, to draw it again when it does */
    fun revision(page: Int): Long = all.toLong() shl 32 or (pages[page] ?: 0).toLong()

    /** Notes [changed], and asks [document] what can be undone now */
    suspend fun apply(document: Document, changed: Changed, thumbnails: Thumbnails? = null) {
        val page = changed.page
        if (page == null) all++ else pages[page] = (pages[page] ?: 0) + 1
        thumbnails?.forget(page)
        changes++
        unsaved = true
        val (undo, redo) = document.undoable()
        canUndo = undo
        canRedo = redo
    }

    fun saved() {
        unsaved = false
    }

    /** Opened with changes not yet written to the original, as a checkpoint kept them */
    fun recovered() {
        unsaved = true
    }
}
