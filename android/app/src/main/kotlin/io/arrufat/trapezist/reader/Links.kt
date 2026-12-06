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
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.SnapshotStateList
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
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

internal val HistorySaver = listSaver<History, Float>(
    save = { history -> history.flatMap { listOf(it.page.toFloat(), it.offset) } },
    restore = { flat -> mutableStateListOf(*flat.chunked(2).map { Position(it[0].toInt(), it[1]) }.toTypedArray()) },
)

internal const val HistoryDepth = 50

/** A finger's slack around a link, in pixels on screen */
private const val Slop = 24f
/** Opened without asking: the web and mail */
private val SafeSchemes = setOf("http", "https", "mailto")

internal suspend fun linkAt(document: Document, point: PagePoint): Link? {
    val links = document.links(point.page)
    return links.firstOrNull { it.contains(point.x, point.y) }
        ?: links.firstOrNull { it.contains(point.x, point.y, Slop * point.pointsPerPixel) }
}

internal fun isSafe(uri: String): Boolean = uri.substringBefore(':').lowercase() in SafeSchemes

internal fun openUri(context: Context, uri: String) {
    try {
        context.startActivity(Intent(Intent.ACTION_VIEW, uri.toUri()).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    } catch (_: ActivityNotFoundException) {
        Toast.makeText(context, R.string.no_app_for_link, Toast.LENGTH_SHORT).show()
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ConfirmLink(uri: String, onOpen: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.open_link)) },
        text = { Text(uri) },
        confirmButton = { Button(onClick = onOpen, shapes = ButtonDefaults.shapes()) { Text(stringResource(R.string.open)) } },
        dismissButton = { TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) { Text(stringResource(android.R.string.cancel)) } },
    )
}

/**
 * "Back to iv" above the toolbar while there's somewhere to go back to; its cross forgets the way
 * back
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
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
                IconButton(onClick = onForget, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(R.drawable.ic_close), contentDescription = stringResource(R.string.forget_back), Modifier.size(20.dp))
                }
            }
        }
    }
}
