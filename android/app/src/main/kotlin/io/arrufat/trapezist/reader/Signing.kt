package io.arrufat.trapezist.reader

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Paint
import android.util.SizeF
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.core.graphics.createBitmap
import io.arrufat.trapezist.R
import io.arrufat.trapezist.data.Signatures
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import kotlin.math.roundToInt

/** Signatures are drawn and shown on light paper, as on pages, dark or not */
private val Paper = Color(0xFFFAFAF8)

/** The ink of a signature drawn on the pad, in pixels of the pad */
private val PadLine = 3.dp

/**
 * A full-screen pad to sign on with a finger or a stylus: [onSave] with the picture of the
 * signature, transparent and cropped to its ink
 */
@Composable
internal fun SignaturePad(onSave: (Bitmap) -> Unit, onDismiss: () -> Unit) {
    val strokes = remember { mutableStateListOf<List<Offset>>() }
    val stroke = remember { mutableStateListOf<Offset>() }
    val line = with(LocalDensity.current) { PadLine.toPx() }
    Dialog(onDismissRequest = onDismiss, properties = DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.surface) {
            Column(Modifier.safeDrawingPadding().padding(16.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    IconButton(onClick = onDismiss) {
                        Icon(painterResource(R.drawable.ic_close), contentDescription = stringResource(R.string.close))
                    }
                    Text(stringResource(R.string.draw_signature), style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f).padding(start = 8.dp))
                    TextButton(onClick = { strokes.clear() }, enabled = strokes.isNotEmpty()) { Text(stringResource(R.string.clear)) }
                    Button(onClick = { picture(strokes, line)?.let(onSave) }, enabled = strokes.isNotEmpty()) { Text(stringResource(R.string.save)) }
                }
                Box(
                    Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(16.dp))
                        .background(Paper)
                        .pointerInput(Unit) {
                            awaitEachGesture {
                                val down = awaitFirstDown()
                                stroke += down.position
                                while (true) {
                                    val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                                    if (!change.pressed) break
                                    change.consume()
                                    for (past in change.historical) stroke += past.position
                                    stroke += change.position
                                }
                                // A dot is a stroke too
                                if (stroke.size == 1) stroke += stroke[0] + Offset(0.01f, 0.01f)
                                strokes += stroke.toList()
                                stroke.clear()
                            }
                        },
                ) {
                    Canvas(Modifier.fillMaxSize()) {
                        // A line to sign on
                        val baseline = size.height * 0.7f
                        drawLine(Color(0x33000000), Offset(24.dp.toPx(), baseline), Offset(size.width - 24.dp.toPx(), baseline), 1.dp.toPx())
                        val style = Stroke(line, cap = StrokeCap.Round, join = StrokeJoin.Round)
                        for (s in strokes + listOf(stroke.toList())) {
                            if (s.isEmpty()) continue
                            drawPath(Path().apply { moveTo(s[0].x, s[0].y); for (p in s.drop(1)) lineTo(p.x, p.y) }, Color.Black, style = style)
                        }
                    }
                    if (strokes.isEmpty() && stroke.isEmpty()) {
                        Text(
                            stringResource(R.string.sign_here),
                            style = MaterialTheme.typography.bodyLarge,
                            color = Color(0x99000000),
                            modifier = Modifier.align(Alignment.Center),
                        )
                    }
                }
            }
        }
    }
}

/** [strokes] drawn [line] pixels wide in black on transparent, cropped to the ink; null if there are none */
private fun picture(strokes: List<List<Offset>>, line: Float): Bitmap? {
    val points = strokes.flatten().takeIf { it.isNotEmpty() } ?: return null
    val x0 = points.minOf { it.x } - line
    val y0 = points.minOf { it.y } - line
    val width = (points.maxOf { it.x } + line - x0).roundToInt().coerceAtLeast(1)
    val height = (points.maxOf { it.y } + line - y0).roundToInt().coerceAtLeast(1)
    val bitmap = createBitmap(width, height)
    val canvas = android.graphics.Canvas(bitmap)
    canvas.translate(-x0, -y0)
    val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = line
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
        color = android.graphics.Color.BLACK
    }
    for (stroke in strokes) {
        val path = android.graphics.Path()
        path.moveTo(stroke[0].x, stroke[0].y)
        for (p in stroke.drop(1)) path.lineTo(p.x, p.y)
        canvas.drawPath(path, paint)
    }
    return bitmap
}

/** The picture at [file], or null while it loads or if it can't be read */
@Composable
private fun pictureOf(file: File): ImageBitmap? =
    produceState<ImageBitmap?>(null, file) {
        value = withContext(Dispatchers.IO) { BitmapFactory.decodeFile(file.path)?.asImageBitmap() }
    }.value

/** How wide the picture at [file] is for its height; 0 if it can't be read */
internal suspend fun aspectOf(file: File): Float = withContext(Dispatchers.IO) {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(file.path, bounds)
    if (bounds.outWidth > 0 && bounds.outHeight > 0) bounds.outWidth / bounds.outHeight.toFloat() else 0f
}

/** The signatures kept, to [onPick] one to put on a page, [onDraw] another or delete some */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SignatureSheet(signatures: Signatures, onPick: (File) -> Unit, onDraw: () -> Unit, onDismiss: () -> Unit) {
    val sheet = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val scope = rememberCoroutineScope()
    var changes by remember { mutableIntStateOf(0) }
    val kept by produceState<List<File>?>(null, changes) { value = signatures.list() }
    val close: (() -> Unit) -> Unit = { then -> scope.launch { sheet.hide() }.invokeOnCompletion { then() } }
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = sheet) {
        Column(
            Modifier
                .fillMaxWidth()
                .padding(horizontal = 24.dp)
                .padding(bottom = 16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(stringResource(R.string.signatures), style = MaterialTheme.typography.titleLarge)
            val list = kept
            if (list != null && list.isEmpty()) {
                Text(stringResource(R.string.no_signatures), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            for (file in list.orEmpty()) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Box(
                        Modifier
                            .weight(1f)
                            .height(72.dp)
                            .clip(RoundedCornerShape(12.dp))
                            .background(Paper)
                            .clickable { close { onPick(file) } }
                            .padding(8.dp),
                    ) {
                        pictureOf(file)?.let { Image(it, contentDescription = stringResource(R.string.signature), contentScale = ContentScale.Fit, modifier = Modifier.fillMaxSize()) }
                    }
                    IconButton(onClick = {
                        scope.launch {
                            signatures.delete(file)
                            changes++
                        }
                    }) {
                        Icon(painterResource(R.drawable.ic_delete), contentDescription = stringResource(R.string.delete_signature))
                    }
                }
            }
            FilledTonalButton(onClick = { close(onDraw) }, modifier = Modifier.align(Alignment.End)) {
                Icon(painterResource(R.drawable.ic_draw), contentDescription = null, modifier = Modifier.padding(end = 8.dp))
                Text(stringResource(R.string.draw_signature))
            }
        }
    }
}

/**
 * A signature being put on [page] or moved there: a new one from [file] with [id] 0, else
 * the picture [id] was at [from]; its [box], x0, y0, x1, y1 in points, keeps [aspect] and
 * stays on the page, [size]
 */
@Stable
internal class Placing(val page: Int, val id: Int, val file: File?, val from: FloatArray, val aspect: Float, val size: SizeF) {
    var box by mutableStateOf(from)
        private set

    /** Moved by [dx], [dy] points, as far as the page goes */
    fun move(dx: Float, dy: Float) {
        val (x0, y0, x1, y1) = box
        val x = (x0 + dx).coerceIn(0f, maxOf(0f, size.width - (x1 - x0)))
        val y = (y0 + dy).coerceIn(0f, maxOf(0f, size.height - (y1 - y0)))
        box = floatArrayOf(x, y, x + x1 - x0, y + y1 - y0)
    }

    /** [by] points wider, and higher to keep its aspect, as far as the page goes */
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

/**
 * Over [placing], its box to drag where it goes, recolored as dark pages are if [dark], by its corner to size it, with [onDone]
 * to put it there, [onCancel] to leave it, and [onDelete] for one already on the page
 */
@Composable
internal fun BoxScope.SignaturePlacer(placing: Placing, placement: Placement, dark: Boolean, clearTop: Dp, onDone: () -> Unit, onCancel: () -> Unit, onDelete: (() -> Unit)?) {
    val density = LocalDensity.current
    val handle = with(density) { Handle.toPx() }
    val box = placing.box
    val picture = placing.file?.let { pictureOf(it) }
    val primary = MaterialTheme.colorScheme.primary
    with(density) {
        Box(
            Modifier
                .offset { IntOffset((placement.x(box[0]) - handle).roundToInt(), (placement.y(box[1]) - handle).roundToInt()) }
                .size(((box[2] - box[0]) * placement.scale + 2 * handle).toDp(), ((box[3] - box[1]) * placement.scale + 2 * handle).toDp())
                .pointerInput(placing, placement.scale) {
                    awaitEachGesture {
                        val down = awaitFirstDown()
                        down.consume()
                        // By the corner it's sized, anywhere else it's moved
                        val sizing = down.position.x > size.width - 3 * handle && down.position.y > size.height - 3 * handle
                        while (true) {
                            val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                            if (!change.pressed) break
                            change.consume()
                            val dx = (change.position.x - change.previousPosition.x) / placement.scale
                            val dy = (change.position.y - change.previousPosition.y) / placement.scale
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
                    // Black ink, as the page will show it
                    val ink = if (dark) ColorFilter.tint(Color(darkColor(android.graphics.Color.BLACK))) else null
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
    Surface(
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 6.dp,
        modifier = Modifier.floatBeside(placement, box, clearTop, below = Handle),
    ) {
        Row(Modifier.padding(4.dp)) {
            if (onDelete != null) {
                IconButton(onClick = onDelete) {
                    Icon(painterResource(R.drawable.ic_delete), contentDescription = stringResource(R.string.delete))
                }
            }
            IconButton(onClick = onCancel) {
                Icon(painterResource(R.drawable.ic_close), contentDescription = stringResource(android.R.string.cancel))
            }
            IconButton(onClick = onDone) {
                Icon(painterResource(R.drawable.ic_check), contentDescription = stringResource(R.string.done))
            }
        }
    }
}
