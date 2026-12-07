package io.arrufat.trapezist

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialExpressiveTheme
import androidx.compose.material3.MotionScheme
import androidx.compose.runtime.Composable

/** Material 3 Expressive, in the wallpaper's colors where the platform has them */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun TrapezistTheme(content: @Composable () -> Unit) {
    MaterialExpressiveTheme(
        colorScheme = platformColorScheme(isSystemInDarkTheme()),
        motionScheme = MotionScheme.expressive(),
        content = content,
    )
}
