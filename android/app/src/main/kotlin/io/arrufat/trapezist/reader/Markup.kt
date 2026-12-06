package io.arrufat.trapezist.reader

import android.content.res.Resources
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.R
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.Markup
import kotlin.math.roundToInt

/** Yellow, orange, red, purple, blue and green, as the desktop app offers them */
internal val MarkupColors = listOf(0xFFF5D42E, 0xFFF57800, 0xFFE01C24, 0xFFBF61D9, 0xFF3685E3, 0xFF33D17A).map { it.toInt() }

/** Each kind's icon and name */
internal val Markup.icon: Int
    get() = when (this) {
        Markup.Highlight -> R.drawable.ic_ink_highlighter
        Markup.StrikeOut -> R.drawable.ic_format_strikethrough
        Markup.Underline -> R.drawable.ic_format_underlined
        Markup.Squiggly -> R.drawable.ic_format_underlined_squiggle
    }

internal val Markup.label: Int
    get() = when (this) {
        Markup.Highlight -> R.string.highlight
        Markup.StrikeOut -> R.string.strike_out
        Markup.Underline -> R.string.underline
        Markup.Squiggly -> R.string.squiggly
    }

/**
 * Markup or a drawing chosen on [page], to change: [kind] null for a drawing, [width] its
 * stroke, [comment] what's written about it; its [rects] as the lines it was made over, or
 * its box
 */
internal class Picked(val page: Int, val id: Int, val kind: Markup?, val color: Int, val width: Float, val rects: FloatArray, val comment: String = "")

/** The markup, drawing, note or picture under [at], a point in the pages' box, topmost first; null if none */
internal suspend fun annotAt(document: Document, rows: Rows, list: LazyListState, zoom: ZoomState, at: Offset): Listed? {
    if (!document.isPdf) return null
    val point = pagePointAt(rows, list, zoom, at) ?: return null
    // Some of a finger's width around thin strokes and small icons
    val slop = 8 * Resources.getSystem().displayMetrics.density * point.pointsPerPixel
    val annot = document.annots(point.page).lastOrNull {
        when {
            it.markup != null || it.type == Annot.STAMP -> it.contains(point.x, point.y)
            it.type == Annot.INK || it.type == Annot.NOTE -> it.contains(point.x, point.y, slop)
            else -> false
        }
    } ?: return null
    return Listed(point.page, annot)
}

internal fun Annot.picked(page: Int): Picked {
    val fallback = if (type == Annot.INK) PenColors[0] else MarkupColors[0]
    val color = if (hasColor) android.graphics.Color.rgb((red * 255).toInt(), (green * 255).toInt(), (blue * 255).toInt()) else fallback
    return Picked(page, id, markup, color, borderWidth, floatArrayOf(x0, y0, x1, y1), contents.orEmpty())
}

/**
 * What markup can be: a row of kinds and one of colors, [kind] and [color] marked; in the
 * annotate toolbar's menu and over markup chosen
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun MarkupChoices(kind: Markup, color: Int, onKind: (Markup) -> Unit, onColor: (Int) -> Unit, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row {
            for (choice in Markup.entries) {
                IconToggleButton(
                    checked = choice == kind,
                    onCheckedChange = { onKind(choice) },
                    shapes = IconButtonDefaults.toggleableShapes(),
                    colors = choiceColors(),
                ) {
                    Icon(painterResource(choice.icon), contentDescription = stringResource(choice.label))
                }
            }
        }
        ColorChoices(MarkupColors, color, onColor)
    }
}

/** What a drawing can be: a row of widths and one of colors, [width] and [color] marked */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun InkChoices(width: Float, color: Int, onWidth: (Float) -> Unit, onColor: (Int) -> Unit, modifier: Modifier = Modifier) {
    Column(modifier, verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row {
            for (choice in PenWidths) {
                val label = pluralStringResource(R.plurals.width_points, choice.roundToInt(), choice.roundToInt())
                IconToggleButton(
                    checked = choice == width,
                    onCheckedChange = { onWidth(choice) },
                    shapes = IconButtonDefaults.toggleableShapes(),
                    colors = choiceColors(),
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

@Composable
private fun choiceColors() = IconButtonDefaults.iconToggleButtonColors(
    checkedContainerColor = MaterialTheme.colorScheme.secondaryContainer,
    checkedContentColor = MaterialTheme.colorScheme.onSecondaryContainer,
)

@Composable
private fun ColorChoices(colors: List<Int>, color: Int, onColor: (Int) -> Unit) {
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

/**
 * Over [picked], what it can become, and a way to delete it; every choice changes it at
 * once
 */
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
    Surface(
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 6.dp,
        modifier = Modifier.floatBeside(placement, picked.rects, clearTop),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(4.dp)) {
            if (picked.kind != null) {
                MarkupChoices(picked.kind, picked.color, onKind, onColor)
            } else {
                InkChoices(picked.width, picked.color, onWidth, onColor)
            }
            Column {
                IconButton(onClick = onComment) {
                    Icon(painterResource(R.drawable.ic_add_comment), contentDescription = stringResource(R.string.comment))
                }
                IconButton(onClick = onDelete) {
                    Icon(painterResource(R.drawable.ic_delete), contentDescription = stringResource(R.string.delete))
                }
            }
        }
    }
}
