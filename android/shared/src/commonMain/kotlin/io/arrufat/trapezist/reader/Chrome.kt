package io.arrufat.trapezist.reader

import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.DrawableResource
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import io.arrufat.trapezist.statusBarsAlways
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FloatingToolbarDefaults
import androidx.compose.material3.FloatingToolbarDefaults.VibrantFloatingActionButton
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
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.graphicsLayer
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/**
 * [title] at the top and [toolbar] at the bottom, sliding in and out. A function of its
 * own, so only the pages' Box scope is about: the panel's Row would claim AnimatedVisibility.
 */
@Composable
internal fun BoxScope.Chrome(visible: Boolean, title: @Composable () -> Unit, toolbar: @Composable () -> Unit) {
    AnimatedVisibility(
        visible = visible,
        modifier = Modifier.align(Alignment.TopCenter),
        enter = slideInVertically(MaterialTheme.motionScheme.defaultSpatialSpec()) { -it } + fadeIn(MaterialTheme.motionScheme.defaultEffectsSpec()),
        exit = slideOutVertically(MaterialTheme.motionScheme.fastSpatialSpec()) { -it } + fadeOut(MaterialTheme.motionScheme.fastEffectsSpec()),
    ) {
        title()
    }
    AnimatedVisibility(
        visible = visible,
        modifier = Modifier.align(Alignment.BottomCenter),
        enter = slideInVertically(MaterialTheme.motionScheme.defaultSpatialSpec()) { it } + fadeIn(MaterialTheme.motionScheme.defaultEffectsSpec()),
        exit = slideOutVertically(MaterialTheme.motionScheme.fastSpatialSpec()) { it } + fadeOut(MaterialTheme.motionScheme.fastEffectsSpec()),
    ) {
        toolbar()
    }
}

/** Keeps the status bar's icons legible over pages of any color, while the bar is [shown] */
@Composable
internal fun StatusBarScrim(height: Dp, shown: Boolean) {
    val ground = MaterialTheme.colorScheme.surfaceContainer
    val alpha by animateFloatAsState(if (shown) 1f else 0f, MaterialTheme.motionScheme.defaultEffectsSpec(), label = "scrim")
    Box(
        Modifier
            .fillMaxWidth()
            .height(height + 16.dp)
            .graphicsLayer { this.alpha = alpha }
            .background(Brush.verticalGradient(0.6f to ground, 1f to ground.copy(alpha = 0f))),
    )
}

/** The page being read, as the toolbar's counter shows it: a label that says more first */
@Composable
internal fun pageText(page: Int, label: String?, pageCount: Int): String =
    if (label != null && label != (page + 1).toString()) {
        stringResource(Res.string.label_page_of, label, page + 1, pageCount)
    } else {
        stringResource(Res.string.page_of, page + 1, pageCount)
    }

/** [text] in a small pill above the bottom edge, popping up while [visible]; a tap does [onClick] */
@Composable
internal fun BoxScope.PagePill(text: String, visible: Boolean, bottom: Dp, onClick: () -> Unit) {
    val motion = MaterialTheme.motionScheme
    AnimatedVisibility(
        visible = visible,
        modifier = Modifier.align(Alignment.BottomCenter).padding(bottom = bottom),
        enter = scaleIn(motion.fastSpatialSpec(), initialScale = 0.8f) + fadeIn(motion.fastEffectsSpec()),
        exit = scaleOut(motion.fastSpatialSpec(), targetScale = 0.8f) + fadeOut(motion.fastEffectsSpec()),
    ) {
        Surface(
            onClick = onClick,
            shape = CircleShape,
            color = MaterialTheme.colorScheme.inverseSurface.copy(alpha = 0.85f),
            contentColor = MaterialTheme.colorScheme.inverseOnSurface,
        ) {
            Text(
                text,
                style = MaterialTheme.typography.labelLarge,
                maxLines = 1,
                modifier = Modifier.padding(horizontal = 14.dp, vertical = 6.dp),
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ReaderTopBar(
    title: String,
    chapter: String?,
    edits: Edits,
    onBack: () -> Unit,
    onSave: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val motion = MaterialTheme.motionScheme
    TopAppBar(
        modifier = modifier,
        // Where the status bar is, shown or not, so the bar doesn't jump as it comes back
        windowInsets = WindowInsets.statusBarsAlways,
        colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
        navigationIcon = {
            IconButton(onClick = onBack, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = stringResource(Res.string.back))
            }
        },
        title = {
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.animateContentSize()) {
                if (edits.unsaved) {
                    val unsaved = stringResource(Res.string.unsaved)
                    Box(
                        Modifier
                            .padding(end = 8.dp)
                            .size(8.dp)
                            .clip(CircleShape)
                            .background(MaterialTheme.colorScheme.primary)
                            .semantics { contentDescription = unsaved },
                    )
                }
                Text(
                    title,
                    maxLines = 1,
                    overflow = TextOverflow.MiddleEllipsis,
                )
            }
        },
        // The chapter being read, changing as the pages go by
        subtitle = {
            AnimatedContent(
                targetState = chapter,
                transitionSpec = {
                    (fadeIn(motion.defaultEffectsSpec()) + slideInVertically(motion.defaultSpatialSpec()) { it / 2 }) togetherWith
                        fadeOut(motion.fastEffectsSpec())
                },
                label = "chapter",
            ) { shown ->
                if (shown != null) Text(shown, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        },
        actions = {
            if (edits.unsaved) {
                FilledTonalButton(
                    onClick = onSave,
                    enabled = !edits.saving,
                    shapes = ButtonDefaults.shapes(),
                    contentPadding = PaddingValues(horizontal = 16.dp),
                    modifier = Modifier.padding(end = 8.dp).heightIn(min = 40.dp),
                ) {
                    if (edits.saving) {
                        LoadingIndicator(Modifier.size(24.dp))
                    } else {
                        Text(stringResource(Res.string.save))
                    }
                }
            }
        },
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun Toolbar(
    page: Int,
    label: String?,
    pageCount: Int,
    panel: Boolean,
    onPanelChange: (Boolean) -> Unit,
    onCounter: () -> Unit,
    onSearch: () -> Unit,
    onDisplay: () -> Unit,
    onSaveCopy: (() -> Unit)?,
    onOrganize: (() -> Unit)?,
    onOpen: () -> Unit,
    onAnnotate: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    var menu by remember { mutableStateOf(false) }
    val hasMenu = onAnnotate != null || onSaveCopy != null || onOrganize != null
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
            contentPadding = PaddingValues(horizontal = 10.dp),
            modifier = Modifier.widthIn(max = 128.dp),
        ) {
            Text(
                pageText(page, label, pageCount),
                style = MaterialTheme.typography.labelLarge,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        IconButton(onClick = onSearch, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_search), contentDescription = stringResource(Res.string.search))
        }
        IconButton(onClick = onDisplay, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_tune), contentDescription = stringResource(Res.string.display_options))
        }
        if (hasMenu) {
            Box {
                IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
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
                    if (onSaveCopy != null) {
                        DropdownMenuItem(
                            text = { Text(stringResource(Res.string.save_copy)) },
                            leadingIcon = { Icon(painterResource(Res.drawable.ic_save_as), contentDescription = null) },
                            onClick = {
                                menu = false
                                onSaveCopy()
                            },
                        )
                    }
                    if (onOrganize != null) {
                        DropdownMenuItem(
                            text = { Text(stringResource(Res.string.organize_pages)) },
                            leadingIcon = { Icon(painterResource(Res.drawable.ic_edit_document), contentDescription = null) },
                            onClick = {
                                menu = false
                                onOrganize()
                            },
                        )
                    }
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
