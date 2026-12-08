package io.arrufat.trapezist

import androidx.compose.animation.AnimatedVisibilityScope
import androidx.compose.animation.BoundsTransform
import androidx.compose.animation.SharedTransitionScope
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Shape

/** The screens' shared transition, and the screen in it being shown or leaving */
internal class ScreenScopes(val shared: SharedTransitionScope, val screen: AnimatedVisibilityScope)

internal val LocalScreenScopes = compositionLocalOf<ScreenScopes?> { null }

/**
 * The bounds of the document at [place], one for its card and its screen: going from one to the
 * other, the one grows or shrinks into the other, clipped to [shape] on the way, as Material's
 * container transform
 */
@Composable
internal fun Modifier.documentBounds(place: Place?, shape: Shape): Modifier {
    val scopes = LocalScreenScopes.current
    if (scopes == null || place == null) return this
    val motion = MaterialTheme.motionScheme
    val spatial = motion.slowSpatialSpec<Rect>()
    return with(scopes.shared) {
        this@documentBounds.sharedBounds(
            rememberSharedContentState("document:${place.key}"),
            scopes.screen,
            enter = fadeIn(motion.defaultEffectsSpec()),
            exit = fadeOut(motion.fastEffectsSpec()),
            boundsTransform = BoundsTransform { _, _ -> spatial },
            clipInOverlayDuringTransition = OverlayClip(shape),
        )
    }
}
