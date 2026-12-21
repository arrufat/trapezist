package io.arrufat.trapezist.reader

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Completed rectangular area selection on [page] with [box] as `[x0, y0, x1, y1]` in page points. */
internal class AreaSelection(
    val page: Int,
    val box: FloatArray,
    val hasTable: Boolean = false,
)

/** Dashed selection overlay and floating action bar for a completed [AreaSelection]. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BoxScope.AreaSelectionOverlay(
    area: AreaSelection,
    placement: Placement,
    clearTop: Dp,
    isPdf: Boolean,
    onCopyText: () -> Unit,
    onCopyImage: (() -> Unit)?,
    onSaveImage: () -> Unit,
    onRedact: () -> Unit,
    onCopyTable: (() -> Unit)?,
    onSaveTableCsv: (() -> Unit)?,
    onDismiss: () -> Unit,
) {
    val primary = MaterialTheme.colorScheme.primary
    val screenRect = placement.rect(area.box[0], area.box[1], area.box[2], area.box[3])
    Canvas(Modifier.fillMaxSize()) {
        val dash = PathEffect.dashPathEffect(floatArrayOf(12f, 6f))
        drawRect(
            color = primary.copy(alpha = 0.14f),
            topLeft = Offset(screenRect.left, screenRect.top),
            size = Size(screenRect.width, screenRect.height),
        )
        drawRect(
            color = primary,
            topLeft = Offset(screenRect.left, screenRect.top),
            size = Size(screenRect.width, screenRect.height),
            style = Stroke(2.dp.toPx(), pathEffect = dash),
        )
    }
    FloatingBar(
        placement = placement,
        rects = area.box,
        clearTop = clearTop,
        shape = FloatingToolbarDefaults.ContainerShape,
        padding = PaddingValues(horizontal = 6.dp, vertical = 2.dp),
        rowModifier = Modifier.horizontalScroll(rememberScrollState()),
    ) {
        FloatingAction(Res.string.copy_text, Res.drawable.ic_content_copy, onCopyText)
        if (onCopyImage != null) FloatingAction(Res.string.copy_image, Res.drawable.ic_add_photo_alternate, onCopyImage)
        FloatingAction(Res.string.save_image, Res.drawable.ic_download, onSaveImage)
        if (isPdf) FloatingAction(Res.string.redact_area, Res.drawable.ic_redact, onRedact)
        if (onCopyTable != null) FloatingAction(Res.string.copy_table, Res.drawable.ic_table, onCopyTable)
        if (onSaveTableCsv != null) FloatingAction(Res.string.save_csv, Res.drawable.ic_download, onSaveTableCsv)
        Tooltip(Res.string.close) {
            IconButton(onClick = onDismiss, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.close))
            }
        }
    }
}

/** Embedded PDF image hit on [page] at `([x], [y])` in page points. */
internal class EmbeddedImageHit(val page: Int, val x: Float, val y: Float) {
    val anchorRect: FloatArray get() = floatArrayOf(x - 12f, y - 12f, x + 12f, y + 12f)
}

/** Floating action bar over a long-pressed embedded PDF image. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BoxScope.ImageActionOverlay(
    hit: EmbeddedImageHit,
    placement: Placement,
    clearTop: Dp,
    onCopyImage: (() -> Unit)?,
    onSaveImage: () -> Unit,
    onDismiss: () -> Unit,
) {
    val primary = MaterialTheme.colorScheme.primary
    val center = placement.at(hit.x, hit.y)
    Canvas(Modifier.fillMaxSize()) {
        drawCircle(primary.copy(alpha = 0.22f), 14.dp.toPx(), center)
        drawCircle(primary, 6.dp.toPx(), center)
    }
    FloatingBar(
        placement = placement,
        rects = hit.anchorRect,
        clearTop = clearTop,
        shape = FloatingToolbarDefaults.ContainerShape,
        padding = PaddingValues(horizontal = 6.dp, vertical = 2.dp),
    ) {
        if (onCopyImage != null) FloatingAction(Res.string.copy_image, Res.drawable.ic_content_copy, onCopyImage)
        FloatingAction(Res.string.save_image, Res.drawable.ic_download, onSaveImage)
        Tooltip(Res.string.close) {
            IconButton(onClick = onDismiss, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.close))
            }
        }
    }
}
