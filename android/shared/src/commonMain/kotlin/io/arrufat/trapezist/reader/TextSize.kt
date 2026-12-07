package io.arrufat.trapezist.reader

import io.arrufat.trapezist.resources.*
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberSliderState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import io.arrufat.trapezist.data.DefaultTextSize
import io.arrufat.trapezist.data.TextSizes
import kotlin.math.roundToInt

/** A book's text size in points, applied when the finger lifts: laying it out again takes a moment */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun TextSizeSheet(size: Float, onSize: (Float) -> Unit, onDismiss: () -> Unit) {
    val sliderState = rememberSliderState(
        size,
        (TextSizes.endInclusive - TextSizes.start).roundToInt() - 1,
        TextSizes,
    )
    ReaderSheet(stringResource(Res.string.text_size), onDismiss) { close ->
        Text(
            stringResource(Res.string.points, sliderState.value.roundToInt()),
            style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            val smaller = stringResource(Res.string.smaller)
            val larger = stringResource(Res.string.larger)
            Text("A", fontSize = 14.sp, modifier = Modifier.semantics { contentDescription = smaller })
            Slider(
                state = sliderState,
                onValueChange = { sliderState.value = it },
                onValueChangeFinished = { close { onSize(sliderState.value) } },
                modifier = Modifier.weight(1f),
            )
            Text("A", fontSize = 24.sp, modifier = Modifier.semantics { contentDescription = larger })
        }
        TextButton(
            onClick = {
                sliderState.value = DefaultTextSize
                close { onSize(DefaultTextSize) }
            },
            enabled = sliderState.value != DefaultTextSize,
            modifier = Modifier.align(Alignment.End),
        ) {
            Text(stringResource(Res.string.default_size))
        }
    }
}
