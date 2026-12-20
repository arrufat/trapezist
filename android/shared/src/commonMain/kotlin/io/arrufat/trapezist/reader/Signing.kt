package io.arrufat.trapezist.reader

import androidx.compose.ui.graphics.Paint
import androidx.compose.ui.graphics.PaintingStyle
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.fullScreenDialog
import io.arrufat.trapezist.Signatures
import io.arrufat.trapezist.core.Signature
import io.arrufat.trapezist.core.Size
import io.arrufat.trapezist.data.SignatureInk
import io.arrufat.trapezist.resources.*
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.drag
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.TooltipPosition
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import kotlin.math.roundToInt
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** Signatures are drawn and shown on light paper, dark pages or not */
private val Paper = Color(0xFFFAFAF8)
/** The ink of a signature on the pad */
private val PadLine = 3.dp
private val BaselineColor = Color(0x33000000)
private val HintColor = Color(0x99000000)

/** A full-screen pad to sign on: [onSave] with the signature, transparent and cropped to its ink */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun SignaturePad(
    signatureInk: SignatureInk = SignatureInk.AsDrawn,
    onSave: (ImageBitmap) -> Unit,
    onDismiss: () -> Unit,
) {
    val ink = remember { Strokes() }
    val drawColor = signatureInk.color?.let { Color(it) } ?: Color.Black
    val line = with(LocalDensity.current) { PadLine.toPx() }
    val scope = rememberCoroutineScope()
    Dialog(onDismissRequest = onDismiss, properties = fullScreenDialog()) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surface) {
            Column(Modifier.safeDrawingPadding().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    Tooltip(Res.string.close, TooltipPosition.Below) {
                        IconButton(onClick = onDismiss, shapes = IconButtonDefaults.shapes()) {
                            Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.close))
                        }
                    }
                    Text(stringResource(Res.string.draw_signature), style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f).padding(start = 4.dp))
                    TextButton(onClick = ink::clear, enabled = ink.strokes.isNotEmpty(), shapes = ButtonDefaults.shapes()) { Text(stringResource(Res.string.clear)) }
                    Button(
                        onClick = {
                            val snapshot = ink.strokes.toList()
                            scope.launch {
                                val bitmap = withContext(Dispatchers.Default) { picture(snapshot, line, drawColor) }
                                bitmap?.let(onSave)
                            }
                        },
                        enabled = ink.strokes.isNotEmpty(),
                        shapes = ButtonDefaults.shapes(),
                    ) { Text(stringResource(Res.string.save)) }
                }
                Box(
                    Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .clip(MaterialTheme.shapes.large)
                        .background(Paper)
                        .pointerInput(Unit) {
                            awaitEachGesture {
                                val down = awaitFirstDown()
                                ink.stroke += down.position
                                drag(down.id) { change ->
                                    change.consume()
                                    for (past in change.historical) ink.stroke += past.position
                                    ink.stroke += change.position
                                }
                                ink.lift()
                            }
                        },
                ) {
                    Canvas(Modifier.fillMaxSize()) {
                        val baseline = size.height * 0.7f
                        drawLine(BaselineColor, Offset(24.dp.toPx(), baseline), Offset(size.width - 24.dp.toPx(), baseline), 1.dp.toPx())
                        drawStrokes(ink, 1f, drawColor, line)
                    }
                    if (ink.isEmpty) {
                        Text(
                            stringResource(Res.string.sign_here),
                            style = MaterialTheme.typography.bodyLarge,
                            color = HintColor,
                            modifier = Modifier.align(Alignment.Center),
                        )
                    }
                }
            }
        }
    }
}

/** [strokes] in [inkColor] on transparent, cropped to the ink; null if there are none */
private fun picture(strokes: List<List<Offset>>, line: Float, inkColor: Color): ImageBitmap? {
    val points = strokes.flatten().takeIf { it.isNotEmpty() } ?: return null
    val x0 = points.minOf { it.x } - line
    val y0 = points.minOf { it.y } - line
    val width = (points.maxOf { it.x } + line - x0).roundToInt().coerceAtLeast(1)
    val height = (points.maxOf { it.y } + line - y0).roundToInt().coerceAtLeast(1)
    val bitmap = ImageBitmap(width, height)
    val canvas = androidx.compose.ui.graphics.Canvas(bitmap)
    canvas.translate(-x0, -y0)
    val paint = Paint().apply {
        isAntiAlias = true
        style = PaintingStyle.Stroke
        strokeWidth = line
        strokeCap = StrokeCap.Round
        strokeJoin = StrokeJoin.Round
        color = inkColor
    }
    for (stroke in strokes) canvas.drawPath(pathOf(stroke, 1f), paint)
    return bitmap
}

/** Re-tints an existing signature bitmap with [tintColor] while preserving alpha */
internal fun tintSignatureBitmap(source: ImageBitmap, tintColor: Int): ImageBitmap {
    if (source.width <= 0 || source.height <= 0) return source
    val tinted = ImageBitmap(source.width, source.height)
    val canvas = androidx.compose.ui.graphics.Canvas(tinted)
    val paint = Paint().apply {
        colorFilter = ColorFilter.tint(Color(tintColor), BlendMode.SrcIn)
    }
    canvas.drawImage(source, Offset.Zero, paint)
    return tinted
}

@Composable
private fun pictureOf(signature: Signature): ImageBitmap? {
    val signatures = LocalPlatform.current.signatures
    return produceState<ImageBitmap?>(null, signature) { value = signatures?.picture(signature) }.value
}

/** Width for height of [signature]'s picture; 0 if it can't be read */
internal suspend fun aspectOf(signatures: Signatures, signature: Signature): Float {
    val picture = signatures.picture(signature) ?: return 0f
    return if (picture.width > 0 && picture.height > 0) picture.width / picture.height.toFloat() else 0f
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun SignatureSheet(
    signatures: Signatures,
    signatureInk: SignatureInk = SignatureInk.AsDrawn,
    onPick: (Signature) -> Unit,
    onDraw: () -> Unit,
    onDismiss: () -> Unit,
) {
    val scope = rememberCoroutineScope()
    var changes by remember { mutableIntStateOf(0) }
    val kept by produceState<List<Signature>?>(null, changes) { value = signatures.list() }
    val tintFilter = signatureInk.color?.let { ColorFilter.tint(Color(it), BlendMode.SrcIn) }
    ReaderSheet(stringResource(Res.string.signatures), onDismiss) { close ->
        val list = kept
        if (list != null && list.isEmpty()) {
            Text(stringResource(Res.string.no_signatures), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        } else if (!list.isNullOrEmpty()) {
            Column(
                Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                for (signature in list) {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Box(
                            Modifier
                                .weight(1f)
                                .height(72.dp)
                                .clip(MaterialTheme.shapes.medium)
                                .background(Paper)
                                .clickable { close { onPick(signature) } }
                                .padding(8.dp),
                        ) {
                            pictureOf(signature)?.let {
                                Image(
                                    it,
                                    contentDescription = stringResource(Res.string.signature),
                                    contentScale = ContentScale.Fit,
                                    colorFilter = tintFilter,
                                    modifier = Modifier.fillMaxSize(),
                                )
                            }
                        }
                        Tooltip(Res.string.delete_signature) {
                            IconButton(
                                onClick = {
                                    scope.launch {
                                        signatures.delete(signature)
                                        changes++
                                    }
                                },
                                shapes = IconButtonDefaults.shapes(),
                                colors = IconButtonDefaults.iconButtonColors(contentColor = MaterialTheme.colorScheme.error),
                            ) {
                                Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.delete_signature))
                            }
                        }
                    }
                }
            }
        }
        FilledTonalButton(onClick = { close(onDraw) }, shapes = ButtonDefaults.shapes(), modifier = Modifier.align(Alignment.End)) {
            Icon(painterResource(Res.drawable.ic_draw), contentDescription = null, modifier = Modifier.padding(end = 8.dp))
            Text(stringResource(Res.string.draw_signature))
        }
    }
}

/**
 * A signature or stamp being put on [page], new from [signature] with [id] 0, or moved from [from];
 * its [box], x0, y0, x1, y1 in points, keeps [aspect] and stays on the page
 */
@Stable
internal class Placing(val page: Int, val id: Int, val signature: Signature?, val from: FloatArray, val aspect: Float, val size: Size) {
    var box by mutableStateOf(from)
        private set

    fun move(dx: Float, dy: Float) {
        val (x0, y0, x1, y1) = box
        val x = (x0 + dx).coerceIn(0f, maxOf(0f, size.width - (x1 - x0)))
        val y = (y0 + dy).coerceIn(0f, maxOf(0f, size.height - (y1 - y0)))
        box = floatArrayOf(x, y, x + x1 - x0, y + y1 - y0)
    }

    fun widen(by: Float) {
        val (x0, y0, x1) = box
        val most = minOf(size.width - x0, (size.height - y0) * aspect)
        val width = (x1 - x0 + by).coerceIn(minOf(MinWidth, most), most)
        box = floatArrayOf(x0, y0, x0 + width, y0 + width / aspect)
    }

    val moved get() = !box.contentEquals(from)
}

/** How narrow a signature can be made, in points */
private const val MinWidth = 24f
/** How far around the box its corner is caught */
private val Handle = 16.dp

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BoxScope.SignaturePlacer(
    placing: Placing,
    placement: Placement,
    dark: Boolean,
    clearTop: Dp,
    signatureInk: SignatureInk = SignatureInk.AsDrawn,
    onDone: () -> Unit,
    onCancel: () -> Unit,
    onDelete: (() -> Unit)?,
) {
    val density = LocalDensity.current
    val handle = with(density) { Handle.toPx() }
    val box = placing.box
    val picture = placing.signature?.let { pictureOf(it) }
    val primary = MaterialTheme.colorScheme.primary
    // On screen, turned with the page
    val area = placement.rect(box[0], box[1], box[2], box[3])
    with(density) {
        Box(
            Modifier
                .offset { IntOffset((area.left - handle).roundToInt(), (area.top - handle).roundToInt()) }
                .size((area.width + 2 * handle).toDp(), (area.height + 2 * handle).toDp())
                .pointerInput(placing, placement.scale, placement.rotation) {
                    awaitEachGesture {
                        val down = awaitFirstDown()
                        down.consume()
                        // By the corner it's sized, anywhere else it's moved
                        val sizing = down.position.x > size.width - 3 * handle && down.position.y > size.height - 3 * handle
                        drag(down.id) { change ->
                            change.consume()
                            val (dx, dy) = placement.toPointsBy(change.position - change.previousPosition)
                            if (sizing) placing.widen(maxOf(dx, dy * placing.aspect)) else placing.move(dx, dy)
                        }
                    }
                },
        ) {
            Box(
                Modifier
                    .padding(Handle)
                    .fillMaxSize()
                    .background(primary.copy(alpha = 0.08f))
                    .border(2.dp, primary),
            ) {
                picture?.let {
                    val tint = signatureInk.color?.let { c -> Color(if (dark) darkColor(c) else c) }
                        ?: if (dark) DarkInk else null
                    val ink = tint?.let { c -> ColorFilter.tint(c, BlendMode.SrcIn) }
                    Image(it, contentDescription = null, contentScale = ContentScale.Fit, colorFilter = ink, modifier = Modifier.fillMaxSize())
                }
            }
            Box(
                Modifier
                    .align(Alignment.BottomEnd)
                    .padding(Handle / 2)
                    .size(Handle)
                    .clip(CircleShape)
                    .background(primary)
                    .border(2.dp, MaterialTheme.colorScheme.onPrimary, CircleShape),
            )
        }
    }
    FloatingBar(placement, box, clearTop, below = Handle, shape = CircleShape) {
        if (onDelete != null) {
            Tooltip(Res.string.delete) {
                IconButton(
                    onClick = onDelete,
                    shapes = IconButtonDefaults.shapes(),
                    colors = IconButtonDefaults.iconButtonColors(contentColor = MaterialTheme.colorScheme.error),
                ) {
                    Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.delete))
                }
            }
        }
        Tooltip(Res.string.cancel) {
            IconButton(onClick = onCancel, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.cancel))
            }
        }
        Tooltip(Res.string.done) {
            FilledTonalIconButton(onClick = onDone, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_check), contentDescription = stringResource(Res.string.done))
            }
        }
    }
}
