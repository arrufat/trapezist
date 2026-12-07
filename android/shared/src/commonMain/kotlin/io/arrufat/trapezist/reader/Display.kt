package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.rememberSliderState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.arrufat.trapezist.resources.*
import io.arrufat.trapezist.data.DefaultTextSize
import io.arrufat.trapezist.data.Spreads
import io.arrufat.trapezist.data.TextSizes
import kotlin.math.roundToInt

private val SpreadChoices = listOf(
    Triple(Spreads.Auto, Res.string.pages_auto_short, Res.string.pages_auto),
    Triple(Spreads.Single, Res.string.pages_single_short, Res.string.pages_single),
    Triple(Spreads.Pairs, Res.string.pages_pairs_short, Res.string.pages_pairs),
    Triple(Spreads.Cover, Res.string.pages_cover_short, Res.string.pages_cover),
)

/**
 * Reading display options: dark pages, page layout spreads, and text size for reflowable books.
 * A text size closes the sheet first: the book is laid out again, which takes a moment
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun DisplaySheet(
    dark: Boolean,
    onDarkChange: (Boolean) -> Unit,
    spreads: Spreads,
    onSpreads: (Spreads) -> Unit,
    textSize: Float?,
    onTextSize: ((Float) -> Unit)?,
    onDismiss: () -> Unit,
) {
    ReaderSheet(stringResource(Res.string.display_options), onDismiss) { close ->
        Row(
            Modifier
                .fillMaxWidth()
                .heightIn(min = 52.dp)
                .clip(MaterialTheme.shapes.large)
                .toggleable(value = dark, role = Role.Switch, onValueChange = onDarkChange)
                .padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Icon(painterResource(Res.drawable.ic_contrast), contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
            Text(stringResource(Res.string.dark_pages), style = MaterialTheme.typography.bodyLarge, modifier = Modifier.weight(1f))
            Switch(checked = dark, onCheckedChange = null)
        }

        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text(
                stringResource(Res.string.page_layout),
                style = MaterialTheme.typography.labelLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Row(
                Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween),
            ) {
                SpreadChoices.forEachIndexed { index, (choice, shortLabel, fullLabel) ->
                    val description = stringResource(fullLabel)
                    ToggleButton(
                        checked = choice == spreads,
                        onCheckedChange = { if (it) onSpreads(choice) },
                        shapes = when (index) {
                            0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
                            SpreadChoices.lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
                            else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
                        },
                        contentPadding = PaddingValues(horizontal = 8.dp, vertical = 8.dp),
                        modifier = Modifier
                            .weight(1f)
                            .semantics { contentDescription = description },
                    ) {
                        Text(
                            stringResource(shortLabel),
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
            }
        }

        if (textSize != null && onTextSize != null) {
            HorizontalDivider(Modifier.padding(vertical = 4.dp))
            val sliderState = rememberSliderState(
                textSize,
                (TextSizes.endInclusive - TextSizes.start).roundToInt() - 1,
                TextSizes,
            )
            Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        stringResource(Res.string.text_size),
                        style = MaterialTheme.typography.labelLarge,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    Text(
                        stringResource(Res.string.points, sliderState.value.roundToInt()),
                        style = MaterialTheme.typography.labelLarge,
                        color = MaterialTheme.colorScheme.primary,
                        modifier = Modifier.padding(start = 8.dp).weight(1f),
                    )
                    TextButton(
                        onClick = {
                            sliderState.value = DefaultTextSize
                            close { onTextSize(DefaultTextSize) }
                        },
                        enabled = sliderState.value != DefaultTextSize,
                        shapes = ButtonDefaults.shapes(),
                    ) {
                        Text(stringResource(Res.string.default_size))
                    }
                }
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    val smaller = stringResource(Res.string.smaller)
                    val larger = stringResource(Res.string.larger)
                    Text("A", fontSize = 14.sp, modifier = Modifier.semantics { contentDescription = smaller })
                    Slider(
                        state = sliderState,
                        onValueChange = { sliderState.value = it },
                        onValueChangeFinished = { close { onTextSize(sliderState.value) } },
                        modifier = Modifier.weight(1f),
                    )
                    Text("A", fontSize = 24.sp, modifier = Modifier.semantics { contentDescription = larger })
                }
            }
        }
    }
}
