package io.arrufat.trapezist

import androidx.compose.material3.adaptive.currentWindowAdaptiveInfoV2
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.window.core.layout.WindowSizeClass

/**
 * How the window is shaped, as the app tells layouts apart. A phone is a compact width, or a
 * compact height, so a phone turned to landscape is still one; a tablet is everything bigger,
 * desktop browsers included.
 */
@Immutable
class WindowLayout(
    val isTablet: Boolean,
    /** Wide enough for a pane beside the pages: Material's expanded width */
    val isExpanded: Boolean,
    /** At least Material's medium width, where two pages side by side are still legible */
    val isMediumWidth: Boolean,
    val isLandscape: Boolean,
    /** Under Material's medium height, as a phone on its side */
    val isCompactHeight: Boolean = false,
) {
    val isPhone: Boolean get() = !isTablet
}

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
