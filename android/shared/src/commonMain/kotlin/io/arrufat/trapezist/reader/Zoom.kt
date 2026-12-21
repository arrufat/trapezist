package io.arrufat.trapezist.reader

import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculateCentroid
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.lazy.LazyListLayoutInfo
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.isSpecified
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.isCtrlPressed
import androidx.compose.ui.input.pointer.isMetaPressed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import kotlin.math.pow
import kotlin.math.roundToInt

/** From fitting the width */
private const val MaxZoom = 6f

/**
 * How far pages are zoomed from fitting the width, and panned sideways; and when [paged], down
 * too, within the screen a row has to itself. Set [fitWidth], [margin], [viewport] and, paged,
 * [area] from the layout first; all in pixels.
 */
@Stable
class ZoomState(zoom: Float = 1f, pan: Float = 0f, panDown: Float = 0f, paged: Boolean = false) {
    /** Live, following the fingers */
    var zoom by mutableFloatStateOf(zoom)
        private set

    /**
     * What pages are rendered for: [zoom] once a pinch ends, so a pinch doesn't redraw every frame
     */
    var settled by mutableFloatStateOf(zoom)
        private set

    private var pan by mutableFloatStateOf(pan)
    private var panDown by mutableFloatStateOf(panDown)

    var fitWidth = 0
    var margin = 0
    var viewport = 0

    private var pagedState by mutableStateOf(paged)
    internal var pagedSource: (() -> Boolean)? = null

    /** A row a screen, swiped across, rather than rows scrolled down */
    var paged: Boolean
        get() = pagedSource?.invoke() ?: pagedState
        set(value) {
            pagedState = value
        }

    /** Paged, the top and height of where a row shows whole, clear of the system bars */
    var areaTop = 0
    var area = 0

    val pageWidth: Int get() = widthAt(zoom)

    /** Centered if they fit, else panned */
    val pageLeft: Int get() = leftAt(zoom, pan)

    val canPan: Boolean get() = maxPanAt(zoom) > 0

    private fun widthAt(zoom: Float) = (fitWidth * zoom).roundToInt()

    private fun maxPanAt(zoom: Float) = maxOf(0, widthAt(zoom) + margin * 2 - viewport)

    private fun leftAt(zoom: Float, pan: Float): Int {
        val max = maxPanAt(zoom)
        return if (max == 0) (viewport - widthAt(zoom)) / 2 else margin - pan.coerceIn(0f, max.toFloat()).roundToInt()
    }

    /** Paged, a row [height] pixels tall at its fit can be panned down */
    fun canPanDown(height: Int): Boolean = maxPanDownAt(zoom, height) > 0

    private fun maxPanDownAt(zoom: Float, height: Int) = maxOf(0, (height * zoom).roundToInt() + margin * 2 - area)

    private fun topAt(zoom: Float, panDown: Float, height: Int): Int {
        val max = maxPanDownAt(zoom, height)
        return areaTop + if (max == 0) (area - (height * zoom).roundToInt()) / 2 else margin - panDown.coerceIn(0f, max.toFloat()).roundToInt()
    }

    /** Paged, the top of a row [height] pixels tall at its fit: centered if it fits, else panned */
    fun topOf(height: Int): Int = topAt(zoom, panDown, height)

    /** Paged, by [delta] pixels, positive downwards; returns how much it took */
    fun panDownBy(delta: Float, height: Int): Float {
        val max = maxPanDownAt(zoom, height).toFloat()
        val old = panDown.coerceIn(0f, max)
        panDown = (old - delta).coerceIn(0f, max)
        return old - panDown
    }

    /** Paged, back to the top of the next row shown */
    fun toTop() {
        panDown = 0f
    }

    /** By [delta] pixels, positive to the right; returns how much it took */
    fun panBy(delta: Float): Float {
        val old = pan.coerceIn(0f, maxPanAt(zoom).toFloat())
        pan = (old - delta).coerceIn(0f, maxPanAt(zoom).toFloat())
        return old - pan
    }

    /**
     * Keeps what was under [from] under [to], in the list's pixels, so the pages follow the fingers
     */
    internal fun zoomBy(factor: Float, from: Offset, to: Offset, list: LazyListState, rows: Rows) {
        val target = (zoom * factor).coerceIn(1f, MaxZoom)
        val ratio = target / zoom
        // Across: the point under `from` ends up under `to`, from the row's own left paged
        val start = if (paged) list.layoutInfo.visibleItemsInfo.firstOrNull { it.index == list.firstVisibleItemIndex }?.let { it.offset - list.layoutInfo.viewportStartOffset } ?: 0 else 0
        val left = start + leftAt(zoom, pan)
        val newLeft = to.x - (from.x - left) * ratio
        pan = (margin - (newLeft - start)).coerceIn(0f, maxPanAt(target).toFloat())
        if (paged) {
            // Down, the same within the row's screen
            val height = rows.height(list.firstVisibleItemIndex, fitWidth)
            val newTop = to.y - (from.y - topAt(zoom, panDown, height)) * ratio
            panDown = (areaTop + margin - newTop).coerceIn(0f, maxPanDownAt(target, height).toFloat())
            zoom = target
            return
        }
        // Down: the same for the item under `from`, through the list's scroll
        val info = list.layoutInfo
        val before = info.beforeContentPadding
        val y = from.y - before
        // Pointers can move twice before the list lays out again: build on the pending request
        val anchor = pending.takeIf { pendingFrom === info }
            ?: info.visibleItemsInfo.firstOrNull { y < it.offset + it.size + info.mainAxisItemSpacing }?.let { it.index to it.offset }
            ?: info.visibleItemsInfo.lastOrNull()?.let { it.index to it.offset }
        if (anchor != null) {
            val (index, top) = anchor
            val offset = ((y - top) * ratio - (to.y - before)).roundToInt()
            list.requestScrollToItem(index, offset)
            pending = index to -offset
            pendingFrom = info
        }
        zoom = target
    }

    /** The item and its top as last asked of the list, and the layout it was asked from */
    private var pending: Pair<Int, Int>? = null
    private var pendingFrom: LazyListLayoutInfo? = null

    fun settle() {
        settled = zoom
    }

    companion object {
        val Saver: Saver<ZoomState, *> = listSaver(
            save = { listOf(it.zoom, it.pan, it.panDown, if (it.paged) 1f else 0f) },
            restore = { ZoomState(it[0], it[1], it[2], paged = (it.getOrNull(3) ?: 0f) != 0f) },
        )
    }
}

/**
 * Pinching with two or more fingers zooms, and moving them pans. It sees the pointers before the
 * list does and consumes them, so a pinch doesn't also scroll.
 */
fun Modifier.pinchToZoom(onPinch: (factor: Float, from: Offset, to: Offset) -> Unit, onEnd: () -> Unit): Modifier =
    pointerInput(Unit) {
        awaitEachGesture {
            awaitFirstDown(requireUnconsumed = false, pass = PointerEventPass.Initial)
            var pinched = false
            do {
                val event = awaitPointerEvent(PointerEventPass.Initial)
                if (event.changes.count { it.pressed } >= 2) {
                    val factor = event.calculateZoom()
                    val from = event.calculateCentroid(useCurrent = false)
                    val to = event.calculateCentroid(useCurrent = true)
                    if (from.isSpecified && to.isSpecified && (factor != 1f || from != to)) onPinch(factor, from, to)
                    event.changes.forEach { if (it.positionChanged()) it.consume() }
                    pinched = true
                }
            } while (event.changes.any { it.pressed })
            if (pinched) onEnd()
        }
    }

/**
 * The wheel with Ctrl (or Cmd) held zooms around the pointer, a step a notch, as a trackpad's pinch
 * in a browser does; the list doesn't scroll for it
 */
fun Modifier.wheelZoom(onZoom: (factor: Float, at: Offset) -> Unit): Modifier =
    pointerInput(Unit) {
        awaitPointerEventScope {
            while (true) {
                val event = awaitPointerEvent(PointerEventPass.Initial)
                if (event.type != PointerEventType.Scroll) continue
                val keys = event.keyboardModifiers
                if (!keys.isCtrlPressed && !keys.isMetaPressed) continue
                val change = event.changes.firstOrNull() ?: continue
                val notches = change.scrollDelta.y.coerceIn(-1f, 1f)
                if (notches != 0f) onZoom(ZoomStep.pow(-notches), change.position)
                event.changes.forEach { it.consume() }
            }
        }
    }
