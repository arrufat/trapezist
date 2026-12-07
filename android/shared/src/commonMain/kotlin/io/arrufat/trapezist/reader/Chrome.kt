package io.arrufat.trapezist.reader

import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.DrawableResource
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.FloatingToolbarDefaults.VibrantFloatingActionButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.HorizontalFloatingToolbar
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.IconToggleButton
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.data.Spreads

/**
 * [title] at the top and [toolbar] at the bottom, sliding in and out. A function of its
 * own, so only the pages' Box scope is about: the panel's Row would claim AnimatedVisibility.
 */
@Composable
internal fun BoxScope.Chrome(visible: Boolean, title: @Composable () -> Unit, toolbar: @Composable () -> Unit) {
    AnimatedVisibility(
        visible = visible,
        modifier = Modifier.align(Alignment.TopCenter),
        enter = slideInVertically(MaterialTheme.motionScheme.defaultSpatialSpec()) { -it } + fadeIn(),
        exit = slideOutVertically(MaterialTheme.motionScheme.fastSpatialSpec()) { -it } + fadeOut(),
    ) {
        title()
    }
    AnimatedVisibility(
        visible = visible,
        modifier = Modifier.align(Alignment.BottomCenter),
        enter = slideInVertically(MaterialTheme.motionScheme.defaultSpatialSpec()) { it } + fadeIn(),
        exit = slideOutVertically(MaterialTheme.motionScheme.fastSpatialSpec()) { it } + fadeOut(),
    ) {
        toolbar()
    }
}

/** Keeps the status bar's icons legible over pages of any color */
@Composable
internal fun StatusBarScrim(height: Dp) {
    val ground = MaterialTheme.colorScheme.surfaceContainer
    Box(
        Modifier
            .fillMaxWidth()
            .height(height + 16.dp)
            .background(Brush.verticalGradient(0.6f to ground, 1f to ground.copy(alpha = 0f))),
    )
}

private val SpreadLabels = listOf(
    Spreads.Auto to Res.string.pages_auto,
    Spreads.Single to Res.string.pages_single,
    Spreads.Pairs to Res.string.pages_pairs,
    Spreads.Cover to Res.string.pages_cover,
)

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun TitlePill(title: String, edits: Edits, onSave: () -> Unit, modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier,
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 3.dp,
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.animateContentSize()) {
            if (edits.unsaved) {
                val unsaved = stringResource(Res.string.unsaved)
                Box(
                    Modifier
                        .padding(start = 18.dp)
                        .size(8.dp)
                        .clip(CircleShape)
                        .background(MaterialTheme.colorScheme.primary)
                        .semantics { contentDescription = unsaved },
                )
            }
            Text(
                title,
                style = MaterialTheme.typography.titleMedium,
                color = MaterialTheme.colorScheme.onSurface,
                maxLines = 1,
                overflow = TextOverflow.MiddleEllipsis,
                modifier = Modifier
                    .weight(1f, fill = false)
                    .padding(start = if (edits.unsaved) 10.dp else 20.dp, end = if (edits.unsaved) 8.dp else 20.dp, top = 10.dp, bottom = 10.dp),
            )
            if (edits.unsaved) {
                FilledTonalButton(
                    onClick = onSave,
                    enabled = !edits.saving,
                    contentPadding = PaddingValues(horizontal = 16.dp),
                    modifier = Modifier.padding(end = 4.dp).heightIn(min = 40.dp),
                ) {
                    if (edits.saving) {
                        LoadingIndicator(Modifier.size(24.dp))
                    } else {
                        Text(stringResource(Res.string.save))
                    }
                }
            }
        }
    }
}

@Composable
internal fun Toolbar(
    page: Int,
    label: String?,
    pageCount: Int,
    panel: Boolean,
    onPanelChange: (Boolean) -> Unit,
    onCounter: () -> Unit,
    onSearch: () -> Unit,
    onTextSize: (() -> Unit)?,
    onSaveCopy: (() -> Unit)?,
    spreads: Spreads,
    onSpreads: (Spreads) -> Unit,
    dark: Boolean,
    onDarkChange: (Boolean) -> Unit,
    onOpen: () -> Unit,
    onAnnotate: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    var menu by remember { mutableStateOf(false) }
    HorizontalFloatingToolbar(
        expanded = true,
        modifier = modifier,
        colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors(),
        // Annotating PDFs; opening another document then moves to the menu
        floatingActionButton = {
            if (onAnnotate != null) {
                VibrantFloatingActionButton(onClick = onAnnotate) {
                    Icon(painterResource(Res.drawable.ic_draw), contentDescription = stringResource(Res.string.annotate))
                }
            } else {
                VibrantFloatingActionButton(onClick = onOpen) {
                    Icon(painterResource(Res.drawable.ic_folder_open), contentDescription = stringResource(Res.string.open))
                }
            }
        },
    ) {
        VibrantToggleButton(panel, onPanelChange, Res.drawable.ic_toc, Res.string.contents)
        TextButton(
            onClick = onCounter,
            shapes = ButtonDefaults.shapes(),
            colors = ButtonDefaults.textButtonColors(contentColor = LocalContentColor.current),
        ) {
            Text(
                // A label that says more than the number, as "iv", comes first
                if (label != null && label != (page + 1).toString()) {
                    stringResource(Res.string.label_page_of, label, page + 1, pageCount)
                } else {
                    stringResource(Res.string.page_of, page + 1, pageCount)
                },
                style = MaterialTheme.typography.labelLarge,
            )
        }
        IconButton(onClick = onSearch) {
            Icon(painterResource(Res.drawable.ic_search), contentDescription = stringResource(Res.string.search))
        }
        VibrantToggleButton(dark, onDarkChange, Res.drawable.ic_contrast, Res.string.dark_pages)
        Box {
            IconButton(onClick = { menu = true }) {
                Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more_options))
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                if (onAnnotate != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(Res.string.open)) },
                        leadingIcon = { Icon(painterResource(Res.drawable.ic_folder_open), contentDescription = null) },
                        onClick = {
                            menu = false
                            onOpen()
                        },
                    )
                }
                if (onTextSize != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(Res.string.text_size)) },
                        leadingIcon = { Icon(painterResource(Res.drawable.ic_format_size), contentDescription = null) },
                        onClick = {
                            menu = false
                            onTextSize()
                        },
                    )
                    HorizontalDivider()
                }
                if (onSaveCopy != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(Res.string.save_copy)) },
                        leadingIcon = { Icon(painterResource(Res.drawable.ic_save_as), contentDescription = null) },
                        onClick = {
                            menu = false
                            onSaveCopy()
                        },
                    )
                    HorizontalDivider()
                }
                for ((choice, label) in SpreadLabels) {
                    DropdownMenuItem(
                        text = { Text(stringResource(label)) },
                        leadingIcon = {
                            if (choice == spreads) Icon(painterResource(Res.drawable.ic_check), contentDescription = null)
                        },
                        onClick = {
                            menu = false
                            onSpreads(choice)
                        },
                    )
                }
            }
        }
    }
}

/** Toggle button in a vibrant toolbar, inverted when checked so the active state reads at a glance. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun VibrantToggleButton(
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    icon: DrawableResource,
    contentDescription: StringResource,
    enabled: Boolean = true,
) {
    IconToggleButton(
        checked = checked,
        onCheckedChange = onCheckedChange,
        enabled = enabled,
        shapes = IconButtonDefaults.toggleableShapes(),
        colors = IconButtonDefaults.iconToggleButtonVibrantColors(
            checkedContainerColor = MaterialTheme.colorScheme.onPrimaryContainer,
            checkedContentColor = MaterialTheme.colorScheme.primaryContainer,
        ),
    ) {
        Icon(painterResource(icon), contentDescription = stringResource(contentDescription))
    }
}
