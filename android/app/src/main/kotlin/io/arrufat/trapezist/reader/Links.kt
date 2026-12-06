package io.arrufat.trapezist.reader

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.widget.Toast
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.snapshots.SnapshotStateList
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.net.toUri
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Link
import io.arrufat.trapezist.data.Position

/** Where reading was before each jump, last first to go back to */
internal typealias History = SnapshotStateList<Position>

/** Saves [History] as page and offset pairs */
internal val HistorySaver = listSaver<History, Float>(
    save = { history -> history.flatMap { listOf(it.page.toFloat(), it.offset) } },
    restore = { flat -> mutableStateListOf(*flat.chunked(2).map { Position(it[0].toInt(), it[1]) }.toTypedArray()) },
)

/** How many jumps back are kept */
internal const val HistoryDepth = 50

/** A finger's slack around a link, in pixels on screen */
private const val Slop = 24f

/**
 * The link under [at], a point in the pages' box: its page found among those laid out,
 * where the zoom puts it across
 */
internal suspend fun linkAt(document: Document, list: LazyListState, zoom: ZoomState, at: Offset): Link? {
    val info = list.layoutInfo
    val item = info.visibleItemsInfo.firstOrNull {
        val top = it.offset - info.viewportStartOffset
        at.y >= top && at.y < top + it.size
    } ?: return null
    val size = document.pageSizes[item.index]
    // Points per pixel
    val scale = size.width / zoom.pageWidth
    val x = (at.x - zoom.pageLeft) * scale
    val y = (at.y - (item.offset - info.viewportStartOffset)) * scale
    val links = document.links(item.index)
    return links.firstOrNull { it.contains(x, y) } ?: links.firstOrNull { it.contains(x, y, Slop * scale) }
}

/** Schemes opened without asking: the web and mail */
internal fun isSafe(uri: String): Boolean = uri.substringBefore(':').lowercase() in setOf("http", "https", "mailto")

internal fun openUri(context: Context, uri: String) {
    try {
        context.startActivity(Intent(Intent.ACTION_VIEW, uri.toUri()).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    } catch (_: ActivityNotFoundException) {
        Toast.makeText(context, R.string.no_app_for_link, Toast.LENGTH_SHORT).show()
    }
}

/** Asks before following a link to anything but the web or mail */
@Composable
internal fun ConfirmLink(uri: String, onOpen: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.open_link)) },
        text = { Text(uri) },
        confirmButton = { TextButton(onClick = onOpen) { Text(stringResource(R.string.open)) } },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(android.R.string.cancel)) } },
    )
}

/**
 * "Back to iv", above the toolbar while there's somewhere to go back to, which the back
 * gesture goes to as well; its cross forgets the way back
 */
@Composable
internal fun BoxScope.BackPill(label: String?, bottom: Dp, onBack: () -> Unit, onForget: () -> Unit) {
    // Kept while it hides, so the text doesn't vanish before the pill
    var shown by remember { mutableStateOf(label) }
    if (label != null) shown = label
    AnimatedVisibility(
        visible = label != null,
        modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = bottom),
        enter = fadeIn() + scaleIn(MaterialTheme.motionScheme.fastSpatialSpec()),
        exit = fadeOut() + scaleOut(),
    ) {
        Surface(
            shape = CircleShape,
            color = MaterialTheme.colorScheme.secondaryContainer,
            shadowElevation = 3.dp,
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.heightIn(min = 48.dp)) {
                Row(
                    Modifier
                        .clip(CircleShape)
                        .clickable(onClick = onBack)
                        .padding(start = 16.dp, end = 8.dp, top = 12.dp, bottom = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(painterResource(R.drawable.ic_arrow_back), contentDescription = null, Modifier.size(20.dp))
                    Spacer(Modifier.size(8.dp))
                    Text(stringResource(R.string.back_to, shown ?: ""), style = MaterialTheme.typography.labelLarge)
                }
                IconButton(onClick = onForget) {
                    Icon(painterResource(R.drawable.ic_close), contentDescription = stringResource(R.string.forget_back), Modifier.size(20.dp))
                }
            }
        }
    }
}
