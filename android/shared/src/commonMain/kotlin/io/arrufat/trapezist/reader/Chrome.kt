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
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import io.arrufat.trapezist.LocalToggleFullscreen
import io.arrufat.trapezist.statusBarsAlways
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenuGroup
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.DropdownMenuPopup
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
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import io.arrufat.trapezist.TooltipPosition
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import io.arrufat.trapezist.Tooltip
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

/**
 * [text] in a small pill above the bottom edge, popping up while [visible]; a tap does [onClick].
 * Both are read here, so only the pill follows the pages turning.
 */
@Composable
internal fun BoxScope.PagePill(text: @Composable () -> String, visible: () -> Boolean, bottom: Dp, onClick: () -> Unit) {
    val motion = MaterialTheme.motionScheme
    AnimatedVisibility(
        visible = visible(),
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
                text(),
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
    TopAppBar(
        modifier = modifier,
        // Where the status bar is, shown or not, so the bar doesn't jump as it comes back
        windowInsets = WindowInsets.statusBarsAlways,
        colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
        navigationIcon = {
            Tooltip(Res.string.back, TooltipPosition.Below) {
                IconButton(onClick = onBack, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = stringResource(Res.string.back))
                }
            }
        },
        title = { UnsavedTitle(title, edits) },
        subtitle = { Chapter(chapter) },
        actions = { SaveButton(edits, onSave) },
    )
}

/** The document's name, after a dot while it has changes not saved */
@Composable
private fun UnsavedTitle(title: String, edits: Edits) {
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
        Text(title, maxLines = 1, overflow = TextOverflow.MiddleEllipsis)
    }
}

/** The chapter being read, changing as the pages go by */
@Composable
private fun Chapter(chapter: String?) {
    val motion = MaterialTheme.motionScheme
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
}

/** While there are changes not saved */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun SaveButton(edits: Edits, onSave: () -> Unit) {
    if (!edits.unsaved) return
    FilledTonalButton(
        onClick = onSave,
        enabled = !edits.saving,
        shapes = ButtonDefaults.shapes(),
        contentPadding = PaddingValues(horizontal = 16.dp),
        modifier = Modifier.padding(horizontal = 8.dp).heightIn(min = 40.dp),
    ) {
        if (edits.saving) {
            LoadingIndicator(Modifier.size(24.dp))
        } else {
            Text(stringResource(Res.string.save))
        }
    }
}

/**
 * As the desktop's header bar, always there: the sidebar, the document and its chapter, the page,
 * zoom, search, display, annotating, saving and the rest in a menu
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun TabletTopBar(
    title: String,
    chapter: String?,
    edits: Edits,
    page: String,
    sidebar: Boolean,
    onSidebar: (Boolean) -> Unit,
    onBack: () -> Unit,
    canGoForward: Boolean = false,
    onForward: () -> Unit = {},
    onSave: () -> Unit,
    onCounter: () -> Unit,
    onZoom: (Float) -> Unit,
    onSearch: () -> Unit,
    onDisplay: () -> Unit,
    onAnnotate: (() -> Unit)?,
    menu: MenuActions,
) {
    TopAppBar(
        windowInsets = WindowInsets.statusBarsAlways,
        colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
        navigationIcon = {
            Row {
                Tooltip(Res.string.back, TooltipPosition.Below) {
                    IconButton(onClick = onBack, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = stringResource(Res.string.back))
                    }
                }
                Tooltip(Res.string.sidebar, TooltipPosition.Below) {
                    IconToggleButton(checked = sidebar, onCheckedChange = onSidebar, shapes = IconButtonDefaults.toggleableShapes()) {
                        Icon(painterResource(Res.drawable.ic_toc), contentDescription = stringResource(Res.string.sidebar))
                    }
                }
                if (canGoForward) {
                    Tooltip(Res.string.forward, TooltipPosition.Below) {
                        IconButton(onClick = onForward, shapes = IconButtonDefaults.shapes()) {
                            Icon(painterResource(Res.drawable.ic_arrow_forward), contentDescription = stringResource(Res.string.forward))
                        }
                    }
                }
            }
        },
        title = { UnsavedTitle(title, edits) },
        subtitle = { Chapter(chapter) },
        actions = {
            SaveButton(edits, onSave)
            Tooltip(Res.string.go_to_page, TooltipPosition.Below) {
                TextButton(
                    onClick = onCounter,
                    shapes = ButtonDefaults.shapes(),
                    contentPadding = PaddingValues(horizontal = 12.dp),
                    modifier = Modifier.widthIn(max = 160.dp),
                ) {
                    Text(page, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            Tooltip(Res.string.zoom_out, TooltipPosition.Below) {
                IconButton(onClick = { onZoom(1 / ZoomStep) }, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_zoom_out), contentDescription = stringResource(Res.string.zoom_out))
                }
            }
            Tooltip(Res.string.zoom_in, TooltipPosition.Below) {
                IconButton(onClick = { onZoom(ZoomStep) }, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_zoom_in), contentDescription = stringResource(Res.string.zoom_in))
                }
            }
            Tooltip(Res.string.search, TooltipPosition.Below) {
                IconButton(onClick = onSearch, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_search), contentDescription = stringResource(Res.string.search))
                }
            }
            Tooltip(Res.string.display_options, TooltipPosition.Below) {
                IconButton(onClick = onDisplay, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_tune), contentDescription = stringResource(Res.string.display_options))
                }
            }
            if (onAnnotate != null) {
                Tooltip(Res.string.annotate, TooltipPosition.Below) {
                    IconButton(onClick = onAnnotate, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_draw), contentDescription = stringResource(Res.string.annotate))
                    }
                }
            }
            MoreMenu(menu, tooltipPosition = TooltipPosition.Below)
        },
    )
}

/** What the more menu offers; null where the document or platform doesn't support it */
internal class MenuActions(
    val open: () -> Unit,
    val saveCopy: (() -> Unit)?,
    val share: (() -> Unit)?,
    val print: (() -> Unit)?,
    val organize: (() -> Unit)?,
    val exportFormData: (() -> Unit)?,
    val importFormData: (() -> Unit)?,
    val tools: (() -> Unit)?,
    val actualSize: () -> Unit,
    val properties: () -> Unit,
    val shortcuts: () -> Unit,
    val about: () -> Unit,
)

private data class MenuEntry(
    val text: StringResource,
    val icon: DrawableResource,
    val action: () -> Unit,
)

/**
 * Material 3 Expressive grouped menu:
 * - Group 1: File actions (Open, Save a copy, Share, Print)
 * - Group 2: Page / Form / Tools actions (Organize pages, Export/Import Form Data, Tools)
 * - Group 3: View / Info / App actions (Actual Size, Fullscreen, Properties, Keyboard Shortcuts, About)
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun MoreMenu(
    actions: MenuActions,
    withOpen: Boolean = true,
    tooltipPosition: TooltipPosition = TooltipPosition.Above,
) {
    var menu by remember { mutableStateOf(false) }
    val toggleFullscreen = LocalToggleFullscreen.current
    val fileGroup = buildList {
        if (withOpen) add(MenuEntry(Res.string.open, Res.drawable.ic_folder_open, actions.open))
        actions.saveCopy?.let { add(MenuEntry(Res.string.save_copy, Res.drawable.ic_save_as, it)) }
        actions.share?.let { add(MenuEntry(Res.string.share, Res.drawable.ic_share, it)) }
        actions.print?.let { add(MenuEntry(Res.string.print, Res.drawable.ic_print, it)) }
    }
    val documentGroup = buildList {
        actions.organize?.let { add(MenuEntry(Res.string.organize_pages, Res.drawable.ic_edit_document, it)) }
        actions.exportFormData?.let { add(MenuEntry(Res.string.export_form_data, Res.drawable.ic_download, it)) }
        actions.importFormData?.let { add(MenuEntry(Res.string.import_form_data, Res.drawable.ic_upload, it)) }
        actions.tools?.let { add(MenuEntry(Res.string.tools, Res.drawable.ic_build, it)) }
    }
    val infoGroup = buildList {
        add(MenuEntry(Res.string.actual_size, Res.drawable.ic_zoom_reset, actions.actualSize))
        if (toggleFullscreen != null) {
            add(MenuEntry(Res.string.fullscreen, Res.drawable.ic_fullscreen, toggleFullscreen))
        }
        add(MenuEntry(Res.string.properties, Res.drawable.ic_description, actions.properties))
        add(MenuEntry(Res.string.keyboard_shortcuts, Res.drawable.ic_keyboard, actions.shortcuts))
        add(MenuEntry(Res.string.about_trapezist, Res.drawable.ic_info, actions.about))
    }
    val groups = listOf(fileGroup, documentGroup, infoGroup).filter { it.isNotEmpty() }

    Box {
        Tooltip(Res.string.more_options, tooltipPosition, enabled = !menu) {
            IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more_options))
            }
        }
        DropdownMenuPopup(expanded = menu, onDismissRequest = { menu = false }) {
            groups.forEachIndexed { groupIndex, entries ->
                if (groupIndex > 0) Spacer(Modifier.height(MenuDefaults.GroupSpacing))
                DropdownMenuGroup(shapes = MenuDefaults.groupShape(groupIndex, groups.size)) {
                    entries.forEachIndexed { itemIndex, entry ->
                        DropdownMenuItem(
                            onClick = {
                                menu = false
                                entry.action()
                            },
                            text = { Text(stringResource(entry.text)) },
                            leadingIcon = { Icon(painterResource(entry.icon), contentDescription = null) },
                            shape = MenuDefaults.itemShape(itemIndex, entries.size).shape,
                        )
                    }
                }
            }
        }
    }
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
    onAnnotate: (() -> Unit)?,
    menu: MenuActions,
    modifier: Modifier = Modifier,
) {
    HorizontalFloatingToolbar(
        expanded = true,
        modifier = modifier,
        colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors(),
        // Annotating PDFs; opening another document then moves to the menu
        floatingActionButton = {
            if (onAnnotate != null) {
                Tooltip(Res.string.annotate) {
                    VibrantFloatingActionButton(onClick = onAnnotate) {
                        Icon(painterResource(Res.drawable.ic_draw), contentDescription = stringResource(Res.string.annotate))
                    }
                }
            } else {
                Tooltip(Res.string.open) {
                    VibrantFloatingActionButton(onClick = menu.open) {
                        Icon(painterResource(Res.drawable.ic_folder_open), contentDescription = stringResource(Res.string.open))
                    }
                }
            }
        },
    ) {
        Tooltip(Res.string.contents) {
            VibrantToggleButton(panel, onPanelChange, Res.drawable.ic_toc, Res.string.contents)
        }
        Tooltip(Res.string.go_to_page) {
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
        }
        Tooltip(Res.string.search) {
            IconButton(onClick = onSearch, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_search), contentDescription = stringResource(Res.string.search))
            }
        }
        Tooltip(Res.string.display_options) {
            IconButton(onClick = onDisplay, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_tune), contentDescription = stringResource(Res.string.display_options))
            }
        }
        // Open moves to the menu when the button is annotating's
        MoreMenu(menu, withOpen = onAnnotate != null)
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
