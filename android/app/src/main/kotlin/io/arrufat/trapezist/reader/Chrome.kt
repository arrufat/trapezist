package io.arrufat.trapezist.reader

import androidx.annotation.DrawableRes
import androidx.annotation.StringRes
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
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.R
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
    Spreads.Auto to R.string.pages_auto,
    Spreads.Single to R.string.pages_single,
    Spreads.Pairs to R.string.pages_pairs,
    Spreads.Cover to R.string.pages_cover,
)

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun TitlePill(title: String, edits: Edits, onBack: () -> Unit, onSave: () -> Unit, modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier,
        shape = CircleShape,
        color = MaterialTheme.colorScheme.surfaceContainerHighest,
        shadowElevation = 3.dp,
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.animateContentSize()) {
            IconButton(onClick = onBack, shapes = IconButtonDefaults.shapes(), modifier = Modifier.padding(start = 4.dp)) {
                Icon(painterResource(R.drawable.ic_arrow_back), contentDescription = stringResource(R.string.back))
            }
            if (edits.unsaved) {
                val unsaved = stringResource(R.string.unsaved)
                Box(
                    Modifier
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
                    .padding(start = if (edits.unsaved) 8.dp else 4.dp, end = if (edits.unsaved) 8.dp else 20.dp, top = 10.dp, bottom = 10.dp),
            )
            if (edits.unsaved) {
                FilledTonalButton(
                    onClick = onSave,
                    enabled = !edits.saving,
                    shapes = ButtonDefaults.shapes(),
                    contentPadding = PaddingValues(horizontal = 16.dp),
                    modifier = Modifier.padding(end = 6.dp).heightIn(min = 40.dp),
                ) {
                    if (edits.saving) {
                        LoadingIndicator(Modifier.size(24.dp))
                    } else {
                        Text(stringResource(R.string.save))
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
                    Icon(painterResource(R.drawable.ic_draw), contentDescription = stringResource(R.string.annotate))
                }
            } else {
                VibrantFloatingActionButton(onClick = onOpen) {
                    Icon(painterResource(R.drawable.ic_folder_open), contentDescription = stringResource(R.string.open))
                }
            }
        },
    ) {
        VibrantToggleButton(panel, onPanelChange, R.drawable.ic_toc, R.string.contents)
        TextButton(
            onClick = onCounter,
            shapes = ButtonDefaults.shapes(),
            colors = ButtonDefaults.textButtonColors(contentColor = LocalContentColor.current),
        ) {
            Text(
                // A label that says more than the number, as "iv", comes first
                if (label != null && label != (page + 1).toString()) {
                    stringResource(R.string.label_page_of, label, page + 1, pageCount)
                } else {
                    stringResource(R.string.page_of, page + 1, pageCount)
                },
                style = MaterialTheme.typography.labelLarge,
            )
        }
        IconButton(onClick = onSearch) {
            Icon(painterResource(R.drawable.ic_search), contentDescription = stringResource(R.string.search))
        }
        VibrantToggleButton(dark, onDarkChange, R.drawable.ic_contrast, R.string.dark_pages)
        Box {
            IconButton(onClick = { menu = true }) {
                Icon(painterResource(R.drawable.ic_more_vert), contentDescription = stringResource(R.string.more_options))
            }
            DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                if (onAnnotate != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.open)) },
                        leadingIcon = { Icon(painterResource(R.drawable.ic_folder_open), contentDescription = null) },
                        onClick = {
                            menu = false
                            onOpen()
                        },
                    )
                }
                if (onTextSize != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.text_size)) },
                        leadingIcon = { Icon(painterResource(R.drawable.ic_format_size), contentDescription = null) },
                        onClick = {
                            menu = false
                            onTextSize()
                        },
                    )
                    HorizontalDivider()
                }
                if (onSaveCopy != null) {
                    DropdownMenuItem(
                        text = { Text(stringResource(R.string.save_copy)) },
                        leadingIcon = { Icon(painterResource(R.drawable.ic_save_as), contentDescription = null) },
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
                            if (choice == spreads) Icon(painterResource(R.drawable.ic_check), contentDescription = null)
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
    @DrawableRes icon: Int,
    @StringRes contentDescription: Int,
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
