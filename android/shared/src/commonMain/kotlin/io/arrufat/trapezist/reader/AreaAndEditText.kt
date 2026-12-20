package io.arrufat.trapezist.reader

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberSliderState
import io.arrufat.trapezist.Tooltip
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.AttachmentInfo
import io.arrufat.trapezist.core.Selection
import io.arrufat.trapezist.core.TextBlock
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.data.PenColors
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** A completed area selection on [page], [box] as `[x0, y0, x1, y1]` in page points */
internal class AreaSelection(
    val page: Int,
    val box: FloatArray,
    val hasTable: Boolean = false,
)

/** Live overlay for a completed Select Area box + M3 Expressive floating action bar */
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

/** State for editing existing PDF page text via `Document.replaceText` */
internal class EditingText(val page: Int, val block: TextBlock)

/** Sheet editing an existing line/block of PDF page text (Tool.EditText) */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun EditTextSheet(
    editing: EditingText,
    onSave: (text: String, font: TextFont?, size: Float?, color: Int?) -> Unit,
    onDismiss: () -> Unit,
) {
    val block = editing.block
    val key = "${editing.page}:${block.x0}:${block.y0}"
    var text by rememberSaveable(key) { mutableStateOf(block.text) }
    var font by rememberSaveable(key) { mutableStateOf(block.family) }
    val initSize = block.fontSize.takeIf { it in MinFreeTextSize..MaxFreeTextSize } ?: 12f
    var size by rememberSaveable(key) { mutableFloatStateOf(initSize) }
    var color by rememberSaveable(key) { mutableIntStateOf(block.color) }
    val focus = remember { FocusRequester() }

    ReaderSheet(stringResource(Res.string.edit_text_title), onDismiss, Modifier.imePadding().verticalScroll(rememberScrollState())) { close ->
        if (block.recognized) {
            Text(
                stringResource(Res.string.edit_text_recognized_hint),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        OutlinedTextField(
            value = text,
            onValueChange = { text = it },
            textStyle = MaterialTheme.typography.bodyLarge.copy(
                fontFamily = if (block.recognized) MaterialTheme.typography.bodyLarge.fontFamily else font.family(),
                fontWeight = if (block.bold) FontWeight.Bold else null,
                fontStyle = if (block.italic) FontStyle.Italic else null,
                color = if (block.recognized) MaterialTheme.colorScheme.onSurface else Color(color),
            ),
            // The text shows in its page colour, so it sits on paper white, not the sheet's surface
            colors = if (block.recognized) OutlinedTextFieldDefaults.colors() else OutlinedTextFieldDefaults.colors(
                focusedContainerColor = Color.White,
                unfocusedContainerColor = Color.White,
                cursorColor = Color.Black,
            ),
            minLines = 2,
            maxLines = 8,
            modifier = Modifier.fillMaxWidth().focusRequester(focus),
        )
        if (!block.recognized) {
            ConnectedChoices(TextFontChoices, font) { font = it }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                Text(
                    stringResource(Res.string.points, size.roundToInt()),
                    style = MaterialTheme.typography.labelLarge,
                    modifier = Modifier.fillMaxWidth(0.18f),
                )
                val sizeSlider = rememberSliderState(size.coerceIn(FreeTextSizes), 0, FreeTextSizes)
                LaunchedEffect(size) {
                    val clamped = size.coerceIn(FreeTextSizes)
                    if (sizeSlider.value != clamped) sizeSlider.value = clamped
                }
                Slider(
                    state = sizeSlider,
                    onValueChange = {
                        val rounded = it.roundToInt().toFloat()
                        sizeSlider.value = rounded
                        size = rounded
                    },
                    modifier = Modifier.weight(1f),
                )
            }
            ColorChoices(PenColors, color) { color = it }
        }
        // As GTK retypes: only what the user changed restyles the text, else it keeps its own fonts
        val newFont = font.takeIf { !block.recognized && it != block.family }
        val newSize = size.takeIf { !block.recognized && it != initSize }
        val newColor = color.takeIf { !block.recognized && it != block.color }
        val changed = text != block.text || newFont != null || newSize != null || newColor != null
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            Spacer(Modifier.weight(1f))
            TextButton(onClick = { close(onDismiss) }, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
            Button(
                enabled = changed,
                shapes = ButtonDefaults.shapes(),
                onClick = {
                    close {
                        onSave(text, newFont, newSize, newColor)
                    }
                },
            ) { Text(stringResource(Res.string.apply)) }
        }
    }
    LaunchedEffect(Unit) { focus.requestFocus() }
}

/** Dialog prompting for a URL to turn [selection] into clickable PDF links */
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

/** An embedded image located on [page] at ([x], [y]) in page points */
internal class EmbeddedImageHit(val page: Int, val x: Float, val y: Float) {
    val anchorRect: FloatArray get() = floatArrayOf(x - 12f, y - 12f, x + 12f, y + 12f)
}

/** Floating action bar over a long-pressed embedded PDF image */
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

/** A page-level file attachment annotation tapped on the page */
internal class PageAttachmentViewing(val page: Int, val annotId: Int, val info: AttachmentInfo)

/** Sheet to export or delete a page-level file attachment annotation */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun PageAttachmentSheet(
    viewing: PageAttachmentViewing,
    onSave: () -> Unit,
    onDelete: () -> Unit,
    onDismiss: () -> Unit,
) {
    val info = viewing.info
    ReaderSheet(stringResource(Res.string.attachment), onDismiss) { close ->
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Icon(painterResource(Res.drawable.ic_attach_file), contentDescription = null, tint = MaterialTheme.colorScheme.primary)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(info.name.ifBlank { stringResource(Res.string.attachment) }, style = MaterialTheme.typography.titleMedium)
                if (info.description.isNotBlank()) {
                    Text(info.description, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (info.size > 0L) {
                    Text(byteSize(info.size), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
        Row(
            Modifier.fillMaxWidth().padding(top = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            TextButton(
                onClick = { close(onDelete) },
                shapes = ButtonDefaults.shapes(),
                colors = ButtonDefaults.textButtonColors(contentColor = MaterialTheme.colorScheme.error),
            ) { Text(stringResource(Res.string.delete)) }
            Spacer(Modifier.weight(1f))
            TextButton(onClick = { close(onDismiss) }, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.close))
            }
            Button(onClick = { close(onSave) }, shapes = ButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_download), contentDescription = null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.size(6.dp))
                Text(stringResource(Res.string.save_attachment))
            }
        }
    }
}
