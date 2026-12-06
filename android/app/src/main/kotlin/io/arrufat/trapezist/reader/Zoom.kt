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
import androidx.compose.runtime.saveable.Saver
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.isSpecified
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChanged
import kotlin.math.roundToInt

/** The furthest pages zoom in, from fitting the width */
const val MaxZoom = 6f

/**
 * How far the pages are zoomed in from fitting the width, and how far they're panned sideways.
 * Set [fitWidth], [margin] and [viewport] from the layout before using the rest; all in pixels.
 */
@Stable
class ZoomState(zoom: Float = 1f, pan: Float = 0f) {
    /** Live, as the layout draws it, following the fingers */
    var zoom by mutableFloatStateOf(zoom)
        private set

    /** What pages are rendered for: [zoom] once a pinch ends, so a pinch doesn't redraw every frame */
    var settled by mutableFloatStateOf(zoom)
        private set

    private var pan by mutableFloatStateOf(pan)

    var fitWidth = 0
    var margin = 0
    var viewport = 0

    val pageWidth: Int get() = widthAt(zoom)

    /** Where pages start, from the left edge: centered if they fit, else panned */
    val pageLeft: Int get() = leftAt(zoom, pan)

    /** Whether the pages are wider than the screen, so there's somewhere to pan */
    val canPan: Boolean get() = maxPanAt(zoom) > 0

    private fun widthAt(zoom: Float) = (fitWidth * zoom).roundToInt()

    private fun maxPanAt(zoom: Float) = maxOf(0, widthAt(zoom) + margin * 2 - viewport)

    private fun leftAt(zoom: Float, pan: Float): Int {
        val max = maxPanAt(zoom)
        return if (max == 0) (viewport - widthAt(zoom)) / 2 else margin - pan.coerceIn(0f, max.toFloat()).roundToInt()
    }

    /** Pans by [delta] pixels, positive to the right, as a drag; returns how much it took */
    fun panBy(delta: Float): Float {
        val old = pan.coerceIn(0f, maxPanAt(zoom).toFloat())
        pan = (old - delta).coerceIn(0f, maxPanAt(zoom).toFloat())
        return old - pan
    }

    /**
     * Scales by [factor] keeping what was under [from] under [to], both in the list's pixels,
     * so the pages follow the fingers as they pinch and move.
     */
    fun zoomBy(factor: Float, from: Offset, to: Offset, list: LazyListState) {
        val target = (zoom * factor).coerceIn(1f, MaxZoom)
        val ratio = target / zoom
        // Across: the page's point under `from` ends up under `to`
        val left = leftAt(zoom, pan)
        val newLeft = to.x - (from.x - left) * ratio
        pan = (margin - newLeft).coerceIn(0f, maxPanAt(target).toFloat())
        // Down: the same for the item under `from`, through the list's scroll position
        val info = list.layoutInfo
        val before = info.beforeContentPadding
        val y = from.y - before
        // Pointers can move twice before the list lays out again: then build on the request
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

    /** The item and its top, as last asked of the list, and the layout it was asked from */
    private var pending: Pair<Int, Int>? = null
    private var pendingFrom: LazyListLayoutInfo? = null

    /** Pages render for the zoom they're shown at */
    fun settle() {
        settled = zoom
    }

    companion object {
        val Saver: Saver<ZoomState, *> = listSaver(
            save = { listOf(it.zoom, it.pan) },
            restore = { ZoomState(it[0], it[1]) },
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
