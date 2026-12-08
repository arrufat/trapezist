package io.arrufat.trapezist.reader

import org.jetbrains.compose.resources.DrawableResource
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.StringResource
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ToggleButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.pluralStringResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.data.MarkupColors
import io.arrufat.trapezist.data.PenColors
import io.arrufat.trapezist.data.PenWidths
import kotlin.math.roundToInt

internal val Markup.icon: DrawableResource
    get() = when (this) {
        Markup.Highlight -> Res.drawable.ic_ink_highlighter
        Markup.StrikeOut -> Res.drawable.ic_format_strikethrough
        Markup.Underline -> Res.drawable.ic_format_underlined
        Markup.Squiggly -> Res.drawable.ic_format_underlined_squiggle
    }

internal val Markup.label: StringResource
    get() = when (this) {
        Markup.Highlight -> Res.string.highlight
        Markup.StrikeOut -> Res.string.strike_out
        Markup.Underline -> Res.string.underline
        Markup.Squiggly -> Res.string.squiggly
    }

/**
 * Markup or a drawing chosen to change: [kind] null for a drawing; [rects] the lines it was made
 * over, or its box
 */
internal class Picked(val page: Int, val id: Int, val kind: Markup?, val color: Int, val width: Float, val rects: FloatArray, val comment: String = "")

/** The markup, drawing, note or picture under [point], topmost first; null if none */
internal fun annotAt(annots: List<Annot>, point: PagePoint, density: Float): Listed? {
    // Some of a finger's width around thin strokes and small icons
    val slop = 8 * density * point.pointsPerPixel
    val annot = annots.lastOrNull {
        when {
            // Hidden, shown in what they answer
            it.inReplyTo != 0 -> false
            it.markup != null || it.type == Annot.STAMP -> it.contains(point.x, point.y)
            it.type == Annot.INK || it.type == Annot.NOTE -> it.contains(point.x, point.y, slop)
            it.type == Annot.FREE_TEXT -> it.contains(point.x, point.y, slop)
            else -> false
        }
    } ?: return null
    return Listed(point.page, annot)
}

internal suspend fun annotAt(document: Document, rows: Rows, list: LazyListState, zoom: ZoomState, at: Offset, density: Float): Listed? {
    if (!document.isPdf) return null
    val point = pagePointAt(rows, list, zoom, at) ?: return null
    return annotAt(document.annots(point.page), point, density)
}

internal fun Annot.picked(page: Int): Picked {
    val fallback = if (type == Annot.INK) PenColors[0] else MarkupColors[0]
    return Picked(page, id, markup, color ?: fallback, borderWidth, rect, contents.orEmpty())
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun MarkupChoices(kind: Markup, color: Int, onKind: (Markup) -> Unit, onColor: (Int) -> Unit, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
            Markup.entries.forEachIndexed { index, choice ->
                ToggleButton(
                    checked = choice == kind,
                    onCheckedChange = { onKind(choice) },
                    shapes = connectedChoiceShapes(index, Markup.entries.lastIndex),
                    contentPadding = PaddingValues(horizontal = 10.dp),
                ) {
                    Icon(painterResource(choice.icon), contentDescription = stringResource(choice.label))
                }
            }
        }
        ColorChoices(MarkupColors, color, onColor)
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun InkChoices(width: Float, color: Int, onWidth: (Float) -> Unit, onColor: (Int) -> Unit, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Row(horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)) {
            PenWidths.forEachIndexed { index, choice ->
                val label = pluralStringResource(Res.plurals.width_points, choice.roundToInt(), choice.roundToInt())
                ToggleButton(
                    checked = choice == width,
                    onCheckedChange = { onWidth(choice) },
                    shapes = connectedChoiceShapes(index, PenWidths.lastIndex),
                    contentPadding = PaddingValues(horizontal = 12.dp),
                    modifier = Modifier.semantics { contentDescription = label },
                ) {
                    Box(
                        Modifier
                            .size((3 + choice * 2).dp)
                            .clip(CircleShape)
                            .background(LocalContentColor.current),
                    )
                }
            }
        }
        ColorChoices(PenColors, color, onColor)
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun connectedChoiceShapes(index: Int, lastIndex: Int) = when (index) {
    0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
    lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
    else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
}

@Composable
internal fun ColorChoices(colors: List<Int>, color: Int, onColor: (Int) -> Unit) {
    Row(horizontalArrangement = Arrangement.spacedBy(4.dp), modifier = Modifier.padding(horizontal = 4.dp)) {
        for (choice in colors) Swatch(choice, choice == color) { onColor(choice) }
    }
}

@Composable
private fun Swatch(color: Int, chosen: Boolean, onClick: () -> Unit) {
    val ring = MaterialTheme.colorScheme.onSurface
    Box(
        Modifier
            .size(40.dp)
            .clip(CircleShape)
            .then(if (chosen) Modifier.border(2.dp, ring, CircleShape) else Modifier)
            .selectable(selected = chosen, role = Role.RadioButton, onClick = onClick)
            .padding(7.dp)
            .clip(CircleShape)
            .background(Color(color))
            // Black stays visible on dark menus
            .border(1.dp, MaterialTheme.colorScheme.outlineVariant, CircleShape),
    )
}

/** Over [picked], what it can become, and a way to delete it; every choice applies at once */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BoxScope.MarkupPicker(
    picked: Picked,
    placement: Placement,
    clearTop: Dp,
    onKind: (Markup) -> Unit,
    onWidth: (Float) -> Unit,
    onColor: (Int) -> Unit,
    onComment: () -> Unit,
    onDelete: () -> Unit,
) {
    FloatingBar(placement, picked.rects, clearTop, padding = PaddingValues(8.dp)) {
        if (picked.kind != null) {
            MarkupChoices(picked.kind, picked.color, onKind, onColor)
        } else {
            InkChoices(picked.width, picked.color, onWidth, onColor)
        }
        Column(Modifier.padding(start = 4.dp)) {
            IconButton(onClick = onComment, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_add_comment), contentDescription = stringResource(Res.string.comment))
            }
            IconButton(
                onClick = onDelete,
                shapes = IconButtonDefaults.shapes(),
                colors = IconButtonDefaults.iconButtonColors(contentColor = MaterialTheme.colorScheme.error),
            ) {
                Icon(painterResource(Res.drawable.ic_delete), contentDescription = stringResource(Res.string.delete))
            }
        }
    }
}
