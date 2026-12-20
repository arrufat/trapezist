package io.arrufat.trapezist.reader

import io.arrufat.trapezist.resources.*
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
import io.arrufat.trapezist.Tooltip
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
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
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

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ConfirmLink(uri: String, onOpen: () -> Unit, onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(Res.string.open_link)) },
        text = { Text(uri) },
        confirmButton = { Button(onClick = onOpen, shapes = ButtonDefaults.shapes()) { Text(stringResource(Res.string.open)) } },
        dismissButton = { TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) { Text(stringResource(Res.string.cancel)) } },
    )
}

/**
 * "Back to iv" / "Forward to v" above the toolbar while there's somewhere in jump history;
 * its cross forgets the history.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BoxScope.BackPill(
    label: String?,
    forwardLabel: String? = null,
    bottom: Dp,
    onBack: () -> Unit,
    onForward: () -> Unit = {},
    onForget: () -> Unit,
) {
    val visible = label != null || forwardLabel != null
    // Kept while it hides, so the text doesn't vanish before the pill
    var shownBack by remember { mutableStateOf(label) }
    var shownForward by remember { mutableStateOf(forwardLabel) }
    if (visible) {
        shownBack = label
        shownForward = forwardLabel
    }
    AnimatedVisibility(
        visible = visible,
        modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = bottom),
        enter = fadeIn(MaterialTheme.motionScheme.fastEffectsSpec()) + scaleIn(MaterialTheme.motionScheme.fastSpatialSpec()),
        exit = fadeOut(MaterialTheme.motionScheme.fastEffectsSpec()) + scaleOut(MaterialTheme.motionScheme.fastSpatialSpec()),
    ) {
        Surface(
            shape = CircleShape,
            color = MaterialTheme.colorScheme.secondaryContainer,
            shadowElevation = 3.dp,
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.heightIn(min = 48.dp)) {
                val backText = shownBack
                if (backText != null) {
                    Row(
                        Modifier
                            .clip(CircleShape)
                            .clickable(onClick = onBack)
                            .padding(start = 16.dp, end = 8.dp, top = 12.dp, bottom = 12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = null, Modifier.size(20.dp))
                        Spacer(Modifier.size(8.dp))
                        Text(stringResource(Res.string.back_to, backText), style = MaterialTheme.typography.labelLarge)
                    }
                }
                val fwdText = shownForward
                if (fwdText != null) {
                    if (backText != null) {
                        val fwdDesc = stringResource(Res.string.forward_to, fwdText)
                        Tooltip(fwdDesc) {
                            IconButton(onClick = onForward, shapes = IconButtonDefaults.shapes()) {
                                Icon(
                                    painterResource(Res.drawable.ic_arrow_forward),
                                    contentDescription = fwdDesc,
                                    modifier = Modifier.size(20.dp),
                                )
                            }
                        }
                    } else {
                        Row(
                            Modifier
                                .clip(CircleShape)
                                .clickable(onClick = onForward)
                                .padding(start = 16.dp, end = 8.dp, top = 12.dp, bottom = 12.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(stringResource(Res.string.forward_to, fwdText), style = MaterialTheme.typography.labelLarge)
                            Spacer(Modifier.size(8.dp))
                            Icon(painterResource(Res.drawable.ic_arrow_forward), contentDescription = null, Modifier.size(20.dp))
                        }
                    }
                }
                Tooltip(Res.string.forget_back) {
                    IconButton(onClick = onForget, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.forget_back), Modifier.size(20.dp))
                    }
                }
            }
        }
    }
}
