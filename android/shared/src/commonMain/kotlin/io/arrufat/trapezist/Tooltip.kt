@file:OptIn(ExperimentalMaterial3Api::class)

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

/** Temporary bridge enum for pre-M7 callers; use [TooltipAnchorPosition] directly. Removed in M7. */
enum class TooltipPosition { Above, Below, Start, End }

/**
 * Material 3 plain tooltip displayed above [content] on pointer hover and touch long-press.
 * Pass `enabled = false` while an anchored menu is expanded to prevent popup overlap.
 */
@Composable
fun Tooltip(
    text: String,
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) = Tooltip(text, TooltipAnchorPosition.Above, enabled, content)

/** Overload accepting a localized [StringResource] anchored above [content]. */
@Composable
fun Tooltip(
    text: StringResource,
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) = Tooltip(stringResource(text), TooltipAnchorPosition.Above, enabled, content)

/**
 * Material 3 plain tooltip anchored at [position] relative to [content].
 * Pass `enabled = false` while an anchored menu is expanded to prevent popup overlap.
 */
@Composable
fun Tooltip(
    text: String,
    position: TooltipAnchorPosition,
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) {
    TooltipBox(
        positionProvider = TooltipDefaults.rememberTooltipPositionProvider(position),
        tooltip = { PlainTooltip { Text(text) } },
        state = rememberTooltipState(),
        enableUserInput = enabled,
        content = content,
    )
}

/** Overload accepting a localized [StringResource] anchored at [position]. */
@Composable
fun Tooltip(
    text: StringResource,
    position: TooltipAnchorPosition,
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) = Tooltip(stringResource(text), position, enabled, content)

/** Temporary bridge overload for pre-M7 callers; removed in M7. */
@Composable
fun Tooltip(
    text: String,
    position: TooltipPosition,
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) = Tooltip(text, position.toAnchorPosition(), enabled, content)

/** Temporary bridge overload for pre-M7 callers; removed in M7. */
@Composable
fun Tooltip(
    text: StringResource,
    position: TooltipPosition,
    enabled: Boolean = true,
    content: @Composable () -> Unit,
) = Tooltip(stringResource(text), position.toAnchorPosition(), enabled, content)

private fun TooltipPosition.toAnchorPosition(): TooltipAnchorPosition = when (this) {
    TooltipPosition.Above -> TooltipAnchorPosition.Above
    TooltipPosition.Below -> TooltipAnchorPosition.Below
    TooltipPosition.Start -> TooltipAnchorPosition.Start
    TooltipPosition.End -> TooltipAnchorPosition.End
}
