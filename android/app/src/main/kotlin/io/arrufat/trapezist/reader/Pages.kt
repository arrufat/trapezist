package io.arrufat.trapezist.reader

import android.graphics.Rect
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.selection.LocalTextSelectionColors
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.SearchMatch
import java.io.IOException
import kotlin.math.roundToInt
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest

/**
 * The most a whole page is rendered at, from fitting the width. Past it a page's bitmap would take
 * hundreds of megabytes, so a sharp tile covers only what's on screen.
 */
private const val BaseZoom = 2f

/** A sharp part of a page: [rect] in the pixels of the page drawn [pageWidth] wide */
private class Tile(val bitmap: ImageBitmap, val rect: Rect, val pageWidth: Int, val revision: Long)

/**
 * One page, a blank sheet until it's drawn. Its bitmap stops getting sharper at [BaseZoom]; past it
 * a [Tile] covers what's on screen, rendered again once scrolling rests somewhere it doesn't.
 */
@Composable
internal fun Page(
    opened: Opened,
    index: Int,
    fitWidth: Int,
    zoom: Float,
    dark: Boolean,
    viewport: IntSize,
    modifier: Modifier = Modifier,
    matches: List<SearchMatch>? = null,
    current: SearchMatch? = null,
    selected: FloatArray? = null,
    sketches: List<Sketch> = emptyList(),
) {
    val points = remember(index) { opened.document.pageSizes[index] }
    val baseWidth = (fitWidth * minOf(zoom, BaseZoom)).roundToInt()
    // Drawn again when an edit changes it, the page as it was showing meanwhile
    val revision = opened.edits.revision(index)
    val base by produceState<ImageBitmap?>(null, index, baseWidth, dark, revision) {
        value = try {
            opened.renderer.render(index, baseWidth / points.width, dark).asImageBitmap()
        } catch (_: IOException) {
            value
        }
    }
    // Where the page is on screen, in pixels; read only below, so scrolling doesn't recompose
    var placed by remember { mutableStateOf<Rect?>(null) }
    val tile by produceState<Tile?>(null, index, fitWidth, zoom, dark, viewport, revision) {
        if (zoom <= BaseZoom) {
            value = null
            return@produceState
        }
        val width = (fitWidth * zoom).roundToInt()
        snapshotFlow { placed?.let { onScreen(it, viewport) } }.collectLatest { visible ->
            val current = value
            when {
                visible == null -> value = null
                // Mid-pinch, the page isn't at the zoom it would render for
                placed?.width() != width -> {}
                current != null && current.revision == revision && current.pageWidth == width && current.rect.contains(visible) -> {}
                else -> {
                    delay(100)
                    // A margin around the screen, so short scrolls stay sharp
                    val rect = Rect(visible).apply {
                        inset(-viewport.width / 4, -viewport.height / 4)
                        intersect(0, 0, width, placed!!.height())
                    }
                    value = try {
                        Tile(opened.renderer.render(index, width / points.width, dark, rect).asImageBitmap(), rect, width, revision)
                    } catch (_: IOException) {
                        null
                    }
                }
            }
        }
    }
    val shape = RoundedCornerShape(12.dp)
    Box(
        modifier
            .aspectRatio(points.width / points.height)
            .onGloballyPositioned { coordinates ->
                val at = coordinates.positionInRoot()
                val left = at.x.roundToInt()
                val top = at.y.roundToInt()
                placed = Rect(left, top, left + coordinates.size.width, top + coordinates.size.height)
            }
            .shadow(2.dp, shape)
            .clip(shape)
            .background(if (dark) Color(0xFF1E1E1E) else Color.White),
    ) {
        base?.let {
            Image(
                it,
                contentDescription = stringResource(R.string.page_n, index + 1),
                contentScale = ContentScale.FillBounds,
                modifier = Modifier.fillMaxSize(),
            )
        }
        tile?.let { tile ->
            Canvas(Modifier.fillMaxSize()) {
                // Scaled, while a pinch moves away from the zoom it was rendered for
                val scale = size.width / tile.pageWidth
                drawImage(
                    tile.bitmap,
                    dstOffset = IntOffset((tile.rect.left * scale).roundToInt(), (tile.rect.top * scale).roundToInt()),
                    dstSize = IntSize((tile.rect.width() * scale).roundToInt(), (tile.rect.height() * scale).roundToInt()),
                )
            }
        }
        if (matches != null) {
            Canvas(Modifier.fillMaxSize()) { drawMatches(matches, current, size.width / points.width) }
        }
        if (selected != null) {
            val color = LocalTextSelectionColors.current.backgroundColor
            Canvas(Modifier.fillMaxSize()) { drawSelection(selected, size.width / points.width, color) }
        }
        if (sketches.isNotEmpty()) {
            Canvas(Modifier.fillMaxSize()) { for (sketch in sketches) drawSketch(sketch, size.width / points.width, dark) }
        }
    }
}

/** The part of a page [placed] on screen that the screen shows, in the page's pixels */
private fun onScreen(placed: Rect, viewport: IntSize): Rect? {
    val visible = Rect(0, 0, viewport.width, viewport.height)
    if (!visible.intersect(placed)) return null
    visible.offset(-placed.left, -placed.top)
    return visible
}
