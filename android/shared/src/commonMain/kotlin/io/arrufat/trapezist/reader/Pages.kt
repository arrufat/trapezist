package io.arrufat.trapezist.reader

import androidx.compose.ui.unit.IntRect
import kotlinx.io.IOException
import io.arrufat.trapezist.resources.*
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.text.selection.LocalTextSelectionColors
import androidx.compose.material3.MaterialTheme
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
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Opened
import io.arrufat.trapezist.core.Link
import io.arrufat.trapezist.core.SearchMatch
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.drawscope.Stroke
import kotlin.math.roundToInt
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest

/**
 * The most a whole page is rendered at, from fitting the width. Past it a page's bitmap would take
 * hundreds of megabytes, so a sharp tile covers only what's on screen.
 */
private const val BaseZoom = 2f

/** A sharp part of a page: [rect] in the pixels of the page drawn [pageWidth] wide */
private class Tile(val bitmap: ImageBitmap, val rect: IntRect, val pageWidth: Int, val revision: Long)

/**
 * One page, blank until drawn. Its bitmap stops getting sharper at [BaseZoom]; past it a [Tile]
 * covers what's on screen, rendered again once scrolling rests.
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
    draft: Draft? = null,
    /** Every link's area drawn */
    showLinks: Boolean = false,
    /** The view turned clockwise, in degrees */
    rotation: Int = 0,
) {
    val points = remember(index) { opened.document.pageSizes[index] }
    // As it shows, turned
    val shown = points.turned(rotation)
    val links by produceState<List<Link>>(emptyList(), index, showLinks) {
        value = if (showLinks) opened.document.links(index) else emptyList()
    }
    val baseWidth = (fitWidth * minOf(zoom, BaseZoom)).roundToInt()
    // Drawn again when an edit changes it, the page as it was showing meanwhile
    val revision = opened.edits.revision(index)
    val base by produceState<ImageBitmap?>(null, index, baseWidth, dark, revision, rotation) {
        value = try {
            opened.renderer.render(index, baseWidth / shown.width, dark, rotation = rotation)
        } catch (_: IOException) {
            value
        }
    }
    // Where the page is on screen, in pixels; read only in produceState, so scrolling doesn't
    // recompose
    var placed by remember { mutableStateOf<IntRect?>(null) }
    val tile by produceState<Tile?>(null, index, fitWidth, zoom, dark, viewport, revision, rotation) {
        if (zoom <= BaseZoom) {
            placed = null
            value = null
            return@produceState
        }
        val width = (fitWidth * zoom).roundToInt()
        snapshotFlow { placed?.let { onScreen(it, viewport) } }.collectLatest { visible ->
            val current = value
            when {
                visible == null -> value = null
                // Mid-pinch, the page isn't at the zoom it would render for
                placed?.width != width -> {}
                current != null && current.revision == revision && current.pageWidth == width && current.rect.encloses(visible) -> {}
                else -> {
                    delay(100)
                    // A margin around the screen, so short scrolls stay sharp
                    val margin = IntRect(
                        visible.left - viewport.width / 4,
                        visible.top - viewport.height / 4,
                        visible.right + viewport.width / 4,
                        visible.bottom + viewport.height / 4,
                    )
                    val rect = margin.intersect(IntRect(0, 0, width, placed!!.height))
                    value = try {
                        Tile(opened.renderer.render(index, width / shown.width, dark, rect, rotation), rect, width, revision)
                    } catch (_: IOException) {
                        null
                    }
                }
            }
        }
    }
    val shape = MaterialTheme.shapes.medium
    val trackPosition = if (zoom > BaseZoom) {
        Modifier.onGloballyPositioned { coordinates ->
            val at = coordinates.positionInRoot()
            val left = at.x.roundToInt()
            val top = at.y.roundToInt()
            placed = IntRect(left, top, left + coordinates.size.width, top + coordinates.size.height)
        }
    } else {
        Modifier
    }
    Box(
        modifier
            .aspectRatio(shown.width / shown.height)
            .then(trackPosition)
            .shadow(2.dp, shape)
            .clip(shape)
            .background(if (dark) DarkPaper else Color.White),
    ) {
        base?.let {
            Image(
                it,
                contentDescription = stringResource(Res.string.page_n, index + 1),
                contentScale = ContentScale.FillBounds,
                modifier = Modifier.fillMaxSize(),
            )
        }
        tile?.let { tile ->
            Canvas(Modifier.fillMaxSize()) {
                // Scaled while a pinch moves away from the zoom it was rendered for
                val scale = size.width / tile.pageWidth
                drawImage(
                    tile.bitmap,
                    dstOffset = IntOffset((tile.rect.left * scale).roundToInt(), (tile.rect.top * scale).roundToInt()),
                    dstSize = IntSize((tile.rect.width * scale).roundToInt(), (tile.rect.height * scale).roundToInt()),
                )
            }
        }
        if (links.isNotEmpty()) {
            Canvas(Modifier.fillMaxSize()) {
                val scale = size.width / shown.width
                turned(rotation, points, scale) {
                    for (link in links) {
                        val topLeft = Offset(link.x0 * scale, link.y0 * scale)
                        val area = Size((link.x1 - link.x0) * scale, (link.y1 - link.y0) * scale)
                        drawRect(LinkColor.copy(alpha = 0.12f), topLeft, area)
                        drawRect(LinkColor.copy(alpha = 0.7f), topLeft, area, style = Stroke(1.dp.toPx()))
                    }
                }
            }
        }
        if (matches != null || selected != null || sketches.isNotEmpty() || draft != null) {
            val selectionColor = if (selected != null) LocalTextSelectionColors.current.backgroundColor else Color.Unspecified
            Canvas(Modifier.fillMaxSize()) {
                val scale = size.width / shown.width
                turned(rotation, points, scale) {
                    if (matches != null) drawMatches(matches, current, scale)
                    if (selected != null) drawSelection(selected, scale, selectionColor)
                    for (sketch in sketches) drawSketch(sketch, scale, dark)
                    if (draft != null) drawDraft(draft, scale, dark)
                }
            }
        }
    }
}

/** The desktop's green for links */
private val LinkColor = Color(0.15f, 0.64f, 0.41f)

private fun onScreen(placed: IntRect, viewport: IntSize): IntRect? {
    val screen = IntRect(0, 0, viewport.width, viewport.height)
    if (!screen.overlaps(placed)) return null
    return screen.intersect(placed).translate(-placed.left, -placed.top)
}

private fun IntRect.encloses(other: IntRect): Boolean =
    left <= other.left && top <= other.top && right >= other.right && bottom >= other.bottom
