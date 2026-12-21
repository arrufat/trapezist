package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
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
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.SnapshotStateList
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Link
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Stack of saved [Position]s for back/forward jump history. */
internal typealias History = SnapshotStateList<Position>

internal val HistorySaver = listSaver<History, Float>(
    save = { history -> history.flatMap { listOf(it.page.toFloat(), it.offset) } },
    restore = { flat -> mutableStateListOf(*flat.chunked(2).map { Position(it[0].toInt(), it[1]) }.toTypedArray()) },
)

internal const val HistoryDepth = 50

private const val Slop = 24f
private val SafeSchemes = setOf("http", "https", "mailto")

/** Returns the link containing [point] (with touch slop fallback), or `null` if none. */
internal suspend fun linkAt(document: Document, point: PagePoint): Link? {
    val links = document.links(point.page)
    return links.firstOrNull { it.contains(point.x, point.y) }
        ?: links.firstOrNull { it.contains(point.x, point.y, Slop * point.pointsPerPixel) }
}

/** Returns `true` for URI schemes (`http`, `https`, `mailto`) opened without confirmation. */
internal fun isSafe(uri: String): Boolean = uri.substringBefore(':').lowercase() in SafeSchemes

/** Confirmation dialog before launching an external link with a non-standard scheme. */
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

/** Dialog prompting for a URL to turn [selection] into clickable PDF links. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AddLinkDialog(
    selection: Selection,
    onAdd: (uri: String) -> Unit,
    onDismiss: () -> Unit,
) {
    var uri by rememberSaveable(selection.page, selection.ax, selection.ay) { mutableStateOf("") }
    val trimmed = uri.trim()
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(painterResource(Res.drawable.ic_add_link), contentDescription = null) },
        title = { Text(stringResource(Res.string.add_link_title)) },
        text = {
            OutlinedTextField(
                value = uri,
                onValueChange = { uri = it },
                label = { Text(stringResource(Res.string.link_url_label)) },
                placeholder = { Text(stringResource(Res.string.link_url_placeholder)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        },
        confirmButton = {
            Button(
                enabled = trimmed.isNotEmpty(),
                shapes = ButtonDefaults.shapes(),
                onClick = {
                    val normalized = if (':' !in trimmed) "https://$trimmed" else trimmed
                    onAdd(normalized)
                },
            ) { Text(stringResource(Res.string.add)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
        },
    )
}

/** Floating back/forward jump-history pill shown above the bottom toolbar. */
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
