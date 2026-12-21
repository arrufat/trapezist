package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import kotlinx.io.IOException
import org.jetbrains.compose.resources.stringResource

private val Extents = listOf(Choice(false, Res.string.this_page), Choice(true, Res.string.all_pages))

/** PDF points per millimeter. */
internal const val PointsPerMm = 72f / 25.4f

private const val ContentMargin = 5f
private const val EdgeMargin = 0f

/** Crop parameters selected in [CropSheet]; [margin] is in PDF points. */
internal class CropChoice(val pages: IntArray, val margin: Float, val toContent: Boolean, val sameSize: Boolean)

/** Bottom sheet for cropping page margins to content or by fixed edge insets, or restoring full pages. */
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
        } catch (_: IOException) {
            null
        }
    }
    val restoring = !toContent && margin == 0f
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
        SliderRow(
            label = stringResource(Res.string.margin),
            detail = stringResource(if (toContent) Res.string.margin_around_content else Res.string.margin_off_edges),
            valueText = stringResource(Res.string.size_mm_one, margin.roundToInt()),
            value = margin,
            valueRange = 0f..50f,
            onValueChange = { margin = it.roundToInt().toFloat() },
        )
        ConnectedChoices(Extents, all) { all = it }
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
