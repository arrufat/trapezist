package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.arrufat.trapezist.R
import io.arrufat.trapezist.data.DefaultTextSize
import io.arrufat.trapezist.data.TextSizes
import kotlin.math.roundToInt

/** A book's text size in points, applied when the finger lifts: laying it out again takes a moment */
@Composable
internal fun TextSizeSheet(size: Float, onSize: (Float) -> Unit, onDismiss: () -> Unit) {
    var value by remember { mutableFloatStateOf(size) }
    ReaderSheet(stringResource(R.string.text_size), onDismiss) { close ->
        Text(
            stringResource(R.string.points, value.roundToInt()),
            style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            val smaller = stringResource(R.string.smaller)
            val larger = stringResource(R.string.larger)
            Text("A", fontSize = 14.sp, modifier = Modifier.semantics { contentDescription = smaller })
            Slider(
                value = value,
                onValueChange = { value = it },
                onValueChangeFinished = { close { onSize(value) } },
                valueRange = TextSizes,
                steps = (TextSizes.endInclusive - TextSizes.start).roundToInt() - 1,
                modifier = Modifier.weight(1f),
            )
            Text("A", fontSize = 24.sp, modifier = Modifier.semantics { contentDescription = larger })
        }
        TextButton(
            onClick = {
                value = DefaultTextSize
                close { onSize(DefaultTextSize) }
            },
            enabled = value != DefaultTextSize,
            modifier = Modifier.align(Alignment.End),
        ) {
            Text(stringResource(R.string.default_size))
        }
    }
}
