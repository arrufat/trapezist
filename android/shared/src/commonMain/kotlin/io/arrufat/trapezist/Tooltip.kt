package io.arrufat.trapezist

import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.PlainTooltip
import androidx.compose.material3.Text
import androidx.compose.material3.TooltipAnchorPosition
import androidx.compose.material3.TooltipBox
import androidx.compose.material3.TooltipDefaults
import androidx.compose.material3.rememberTooltipState
import androidx.compose.runtime.Composable
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.stringResource

/** Where a [Tooltip] sits relative to its anchor */
enum class TooltipPosition { Above, Below, Start, End }

/**
 * Standard Material 3 plain tooltip that appears on pointer hover and touch long-press.
 * Pass [enabled] = false while a menu anchored to [content] is open so the tooltip doesn't
 * overlap the popup.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun Tooltip(
    text: String,
    position: TooltipPosition = TooltipPosition.Above,
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) {
    val anchor = when (position) {
        TooltipPosition.Above -> TooltipAnchorPosition.Above
        TooltipPosition.Below -> TooltipAnchorPosition.Below
        TooltipPosition.Start -> TooltipAnchorPosition.Start
        TooltipPosition.End -> TooltipAnchorPosition.End
    }
    TooltipBox(
        positionProvider = TooltipDefaults.rememberTooltipPositionProvider(anchor),
        tooltip = { PlainTooltip { Text(text) } },
        state = rememberTooltipState(),
        enableUserInput = enabled,
        content = content,
    )
}

@Composable
fun Tooltip(
    text: StringResource,
    position: TooltipPosition = TooltipPosition.Above,
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) = Tooltip(stringResource(text), position, enabled, content)
