package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.Checkbox
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Layer
import io.arrufat.trapezist.core.LayerKind

/**
 * A PDF's layers as its own list shows them: headings, check boxes, and radio buttons of which one
 * shows at a time; locked ones can't change
 */
@Composable
internal fun LayerList(layers: List<Layer>, onToggle: (Int) -> Unit, modifier: Modifier = Modifier) {
    LazyColumn(modifier, contentPadding = PaddingValues(vertical = 8.dp)) {
        itemsIndexed(layers) { index, layer ->
            val indent = (16 + 24 * layer.depth).dp
            if (layer.kind == LayerKind.Label) {
                Text(
                    layer.text,
                    style = MaterialTheme.typography.titleSmall,
                    color = MaterialTheme.colorScheme.primary,
                    modifier = Modifier.padding(start = indent, end = 16.dp, top = 12.dp, bottom = 4.dp),
                )
                return@itemsIndexed
            }
            val role = if (layer.kind == LayerKind.Radio) Role.RadioButton else Role.Checkbox
            Row(
                Modifier
                    .fillMaxWidth()
                    .heightIn(min = 48.dp)
                    .padding(horizontal = 8.dp)
                    .clip(MaterialTheme.shapes.large)
                    .toggleable(value = layer.shown, enabled = !layer.locked, role = role) { onToggle(index) }
                    .padding(start = indent - 8.dp, end = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                if (layer.kind == LayerKind.Radio) {
                    RadioButton(selected = layer.shown, onClick = null, enabled = !layer.locked)
                } else {
                    Checkbox(checked = layer.shown, onCheckedChange = null, enabled = !layer.locked)
                }
                Text(
                    layer.text,
                    style = MaterialTheme.typography.bodyLarge,
                    color = if (layer.locked) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface,
                )
            }
        }
    }
}
