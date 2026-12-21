package io.arrufat.trapezist

import androidx.compose.material3.adaptive.currentWindowAdaptiveInfoV2
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.window.core.layout.WindowSizeClass

/** Window size classification driving phone vs. tablet and side-pane vs. sheet layouts. */
@Immutable
class WindowLayout(
    val isTablet: Boolean,
    /** Material expanded width breakpoint; wide enough for a side pane beside pages. */
    val isExpanded: Boolean,
    /** Material medium width breakpoint; wide enough for two-page spreads. */
    val isMediumWidth: Boolean,
    val isLandscape: Boolean,
    /** Below Material medium height breakpoint (e.g. phone in landscape). */
    val isCompactHeight: Boolean = false,
) {
    val isPhone: Boolean get() = !isTablet
}

/** Computes the current [WindowLayout] from adaptive window size classes and container bounds. */
@Composable
fun rememberWindowLayout(): WindowLayout {
    val size = currentWindowAdaptiveInfoV2().windowSizeClass
    val window = LocalWindowInfo.current.containerSize
    val medium = size.isWidthAtLeastBreakpoint(WindowSizeClass.WIDTH_DP_MEDIUM_LOWER_BOUND)
    val tallEnough = size.isHeightAtLeastBreakpoint(WindowSizeClass.HEIGHT_DP_MEDIUM_LOWER_BOUND)
    return WindowLayout(
        isTablet = medium && tallEnough,
        isExpanded = size.isWidthAtLeastBreakpoint(WindowSizeClass.WIDTH_DP_EXPANDED_LOWER_BOUND),
        isMediumWidth = medium,
        isLandscape = window.width > window.height,
        isCompactHeight = !tallEnough,
    )
}
