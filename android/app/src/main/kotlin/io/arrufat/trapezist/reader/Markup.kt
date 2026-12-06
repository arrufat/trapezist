package io.arrufat.trapezist.reader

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
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.painterResource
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

/** Markup chosen on [page], to change: its [rects] as the lines it was made over, or its box */
internal class Picked(val page: Int, val id: Int, val kind: Markup, val color: Int, val rects: FloatArray)

/** The markup under [at], a point in the pages' box, topmost first; null if none */
internal suspend fun markupAt(document: Document, rows: Rows, list: LazyListState, zoom: ZoomState, at: Offset): Picked? {
    if (!document.isPdf) return null
    val point = pagePointAt(rows, list, zoom, at) ?: return null
    val annot = document.annots(point.page).lastOrNull { it.markup != null && it.contains(point.x, point.y) } ?: return null
    return annot.picked(point.page)
}

internal fun Annot.picked(page: Int): Picked {
    val color = if (hasColor) android.graphics.Color.rgb((red * 255).toInt(), (green * 255).toInt(), (blue * 255).toInt()) else MarkupColors[0]
    return Picked(page, id, markup ?: Markup.Highlight, color, floatArrayOf(x0, y0, x1, y1))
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
                    colors = IconButtonDefaults.iconToggleButtonColors(
                        checkedContainerColor = MaterialTheme.colorScheme.secondaryContainer,
                        checkedContentColor = MaterialTheme.colorScheme.onSecondaryContainer,
                    ),
                ) {
                    Icon(painterResource(choice.icon), contentDescription = stringResource(choice.label))
                }
            }
        }
        Row(horizontalArrangement = Arrangement.spacedBy(4.dp), modifier = Modifier.padding(horizontal = 4.dp)) {
            for (choice in MarkupColors) Swatch(choice, choice == color) { onColor(choice) }
        }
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
            .background(Color(color)),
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
    onColor: (Int) -> Unit,
    onDelete: () -> Unit,
) {
    Surface(
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 6.dp,
        modifier = Modifier.floatBeside(placement, picked.rects, clearTop),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(4.dp)) {
            MarkupChoices(picked.kind, picked.color, onKind, onColor)
            val delete = stringResource(R.string.delete)
            IconButton(onClick = onDelete, modifier = Modifier.semantics { contentDescription = delete }) {
                Icon(painterResource(R.drawable.ic_delete), contentDescription = null)
            }
        }
    }
}
