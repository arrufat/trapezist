package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.ToggleButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.resources.*
import kotlinx.io.IOException
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.stringResource

/** Points in a millimetre, for sizes shown and asked in mm */
internal const val PointsPerMm = 72f / 25.4f

/** Margins in millimeters, as the desktop's: around the content, or off the edges */
private const val ContentMargin = 5f
private const val EdgeMargin = 0f

/** How to crop, as the sheet chose; [margin] in points */
internal class CropChoice(val pages: IntArray, val margin: Float, val toContent: Boolean, val sameSize: Boolean)

/**
 * As the desktop's Crop Margins: to the content with a margin around it, or in from the edges, where
 * no margin shows the full page again; on [page] or every page. [busy] while it measures and crops.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun CropSheet(document: Document, page: Int, busy: Boolean, onCrop: (CropChoice) -> Unit, onDismiss: () -> Unit) {
    var toContent by remember { mutableStateOf(true) }
    val margins = remember { floatArrayOf(EdgeMargin, ContentMargin) }
    var margin by remember { mutableFloatStateOf(ContentMargin) }
    var all by remember { mutableStateOf(false) }
    var sameSize by remember { mutableStateOf(false) }
    val cropped by produceState<BooleanArray?>(null, document) {
        value = try {
            document.croppedPages()
        } catch (e: IOException) {
            null
        }
    }
    val restoring = !toContent && margin == 0f
    // Unknown counts as cropped, to let it try
    val anyCropped = cropped?.let { crops -> if (all) crops.any { it } else crops.getOrElse(page) { true } } ?: true
    val nothingToRestore = restoring && !anyCropped
    ReaderSheet(stringResource(Res.string.crop_margins), onDismiss) {
        SwitchRow(
            Res.string.crop_to_content,
            when {
                toContent -> Res.string.crop_to_content_detail
                nothingToRestore && cropped?.none { it } == true -> Res.string.no_crops
                nothingToRestore -> if (all) Res.string.pages_not_cropped else Res.string.page_not_cropped
                restoring -> Res.string.restore_full_pages
                else -> Res.string.crop_edges_detail
            },
            toContent,
            onChange = {
                margins[if (toContent) 1 else 0] = margin
                toContent = it
                margin = margins[if (it) 1 else 0]
            },
        )
        Column {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(stringResource(Res.string.margin), style = MaterialTheme.typography.bodyLarge)
                    Text(
                        stringResource(if (toContent) Res.string.margin_around_content else Res.string.margin_off_edges),
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Text(stringResource(Res.string.size_mm_one, margin.roundToInt()), style = MaterialTheme.typography.labelLarge)
            }
            Slider(margin, onValueChange = { margin = it.roundToInt().toFloat() }, valueRange = 0f..50f)
        }
        Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
            listOf(false to Res.string.this_page, true to Res.string.all_pages).forEachIndexed { index, (value, label) ->
                ToggleButton(
                    checked = all == value,
                    onCheckedChange = { all = value },
                    shapes = connectedChoiceShapes(index, 1),
                    contentPadding = PaddingValues(horizontal = 16.dp),
                    modifier = Modifier.weight(1f),
                ) { Text(stringResource(label)) }
            }
        }
        AnimatedVisibility(toContent && all) {
            SwitchRow(Res.string.same_size, Res.string.same_size_detail, sameSize, onChange = { sameSize = it })
        }
        if (busy) LinearWavyProgressIndicator(Modifier.fillMaxWidth())
        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            Button(
                enabled = !busy && !nothingToRestore,
                onClick = {
                    val pages = if (all) IntArray(document.pageCount) { it } else intArrayOf(page)
                    onCrop(CropChoice(pages, margin * PointsPerMm, toContent, toContent && all && sameSize))
                },
            ) { Text(stringResource(if (restoring) Res.string.restore else Res.string.crop)) }
        }
    }
}
