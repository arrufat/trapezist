package io.arrufat.trapezist.reader

import androidx.compose.animation.core.AnimationSpec
import androidx.compose.animation.core.animate
import androidx.compose.foundation.gestures.FlingBehavior
import androidx.compose.foundation.gestures.ScrollScope
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.unit.Velocity
import kotlin.math.abs

/**
 * Turns one page at a time: to the next or previous one if flung fast enough, else to whichever
 * is mostly in view, springing there with [spec]
 */
internal class PageFling(
    private val list: LazyListState,
    private val spec: AnimationSpec<Float>,
    /** Pixels a second a fling needs to turn the page */
    private val threshold: Float,
) : FlingBehavior {
    override suspend fun ScrollScope.performFling(initialVelocity: Float): Float {
        val info = list.layoutInfo
        val first = info.visibleItemsInfo.firstOrNull { it.index == list.firstVisibleItemIndex } ?: return initialVelocity
        val step = first.size + info.mainAxisItemSpacing
        val offset = list.firstVisibleItemScrollOffset
        val target = when {
            initialVelocity > threshold -> first.index + 1
            initialVelocity < -threshold -> first.index
            offset > step / 2 -> first.index + 1
            else -> first.index
        }.coerceIn(0, maxOf(0, info.totalItemsCount - 1))
        val distance = ((target - first.index) * step - offset).toFloat()
        if (distance == 0f) return 0f
        var done = 0f
        animate(0f, distance, initialVelocity, spec) { value, _ ->
            done += scrollBy(value - done)
        }
        return 0f
    }
}

/**
 * Paged and zoomed, a swipe pans the page before it turns it: only once the page's edge is in
 * view does the rest of a drag move the pages, and a fling flips only then
 */
internal class PagedPan(private val list: LazyListState, private val zoom: ZoomState) : NestedScrollConnection {
    override fun onPreScroll(available: Offset, source: NestedScrollSource): Offset {
        // Mid-turn, the drag goes on turning
        if (!zoom.paged || list.firstVisibleItemScrollOffset != 0) return Offset.Zero
        // On screen both, whichever way the pages run
        return Offset(zoom.panBy(available.x), 0f)
    }

    override suspend fun onPreFling(available: Velocity): Velocity {
        // The pan took the whole drag: the page stays
        if (zoom.paged && list.firstVisibleItemScrollOffset == 0 && zoom.canPan && abs(available.x) > 0f) {
            return Velocity(available.x, 0f)
        }
        return Velocity.Zero
    }
}
