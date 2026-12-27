package io.arrufat.trapezist.reader

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TooltipAnchorPosition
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
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.LocalToggleFullscreen
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.resources.*
import io.arrufat.trapezist.statusBarsAlways
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Top [title] and bottom [toolbar] overlays sliding vertically with [visible]. */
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

/** Top gradient scrim keeping status bar icons legible over pages while [shown]. */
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

/** Formats the page counter text, including custom [label] when distinct from `page + 1`. */
@Composable
internal fun pageText(page: Int, label: String?, pageCount: Int): String =
    if (label != null && label != (page + 1).toString()) {
        stringResource(Res.string.label_page_of, label, page + 1, pageCount)
    } else {
        stringResource(Res.string.page_of, page + 1, pageCount)
    }

/** Transient bottom page indicator pill shown briefly after page turns while chrome is hidden. */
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
        windowInsets = WindowInsets.statusBarsAlways,
        colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.surfaceContainer),
        navigationIcon = {
            Tooltip(Res.string.back, TooltipAnchorPosition.Below) {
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

/** Save action button shown when [edits] has unsaved changes. */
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

/** Persistent header bar for tablet and desktop layouts. */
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
                Tooltip(Res.string.back, TooltipAnchorPosition.Below) {
                    IconButton(onClick = onBack, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = stringResource(Res.string.back))
                    }
                }
                Tooltip(Res.string.sidebar, TooltipAnchorPosition.Below) {
                    IconToggleButton(checked = sidebar, onCheckedChange = onSidebar, shapes = IconButtonDefaults.toggleableShapes()) {
                        Icon(painterResource(Res.drawable.ic_toc), contentDescription = stringResource(Res.string.sidebar))
                    }
                }
                if (canGoForward) {
                    Tooltip(Res.string.forward, TooltipAnchorPosition.Below) {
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
            Tooltip(Res.string.go_to_page, TooltipAnchorPosition.Below) {
                TextButton(
                    onClick = onCounter,
                    shapes = ButtonDefaults.shapes(),
                    contentPadding = PaddingValues(horizontal = 12.dp),
                    modifier = Modifier.widthIn(max = 160.dp),
                ) {
                    Text(page, style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
                }
            }
            Tooltip(Res.string.zoom_out, TooltipAnchorPosition.Below) {
                IconButton(onClick = { onZoom(1 / ZoomStep) }, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_zoom_out), contentDescription = stringResource(Res.string.zoom_out))
                }
            }
            Tooltip(Res.string.zoom_in, TooltipAnchorPosition.Below) {
                IconButton(onClick = { onZoom(ZoomStep) }, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_zoom_in), contentDescription = stringResource(Res.string.zoom_in))
                }
            }
            Tooltip(Res.string.search, TooltipAnchorPosition.Below) {
                IconButton(onClick = onSearch, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_search), contentDescription = stringResource(Res.string.search))
                }
            }
            Tooltip(Res.string.display_options, TooltipAnchorPosition.Below) {
                IconButton(onClick = onDisplay, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_tune), contentDescription = stringResource(Res.string.display_options))
                }
            }
            if (onAnnotate != null) {
                Tooltip(Res.string.annotate, TooltipAnchorPosition.Below) {
                    IconButton(onClick = onAnnotate, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_draw), contentDescription = stringResource(Res.string.annotate))
                    }
                }
            }
            MoreMenu(menu, tooltipPosition = TooltipAnchorPosition.Below)
        },
    )
}

/** Overflow menu actions; `null` callbacks omit unsupported entries. */
internal class MenuActions(
    val open: () -> Unit,
    val saveCopy: (() -> Unit)?,
    val share: (() -> Unit)?,
    val print: (() -> Unit)?,
    val organize: (() -> Unit)?,
    val exportFormData: (() -> Unit)?,
    val importFormData: (() -> Unit)?,
    val tools: (() -> Unit)?,
    val actualSize: (() -> Unit)?,
    val properties: () -> Unit,
    val shortcuts: (() -> Unit)?,
    val about: () -> Unit,
)

private data class MenuEntry(
    val text: StringResource,
    val icon: DrawableResource,
    val action: () -> Unit,
)

private fun MenuActions.groups(withOpen: Boolean, toggleFullscreen: (() -> Unit)?): List<List<MenuEntry>> {
    val fileGroup = buildList {
        if (withOpen) add(MenuEntry(Res.string.open, Res.drawable.ic_folder_open, open))
        saveCopy?.let { add(MenuEntry(Res.string.save_copy, Res.drawable.ic_save_as, it)) }
        share?.let { add(MenuEntry(Res.string.share, Res.drawable.ic_share, it)) }
        print?.let { add(MenuEntry(Res.string.print, Res.drawable.ic_print, it)) }
    }
    val documentGroup = buildList {
        organize?.let { add(MenuEntry(Res.string.organize_pages, Res.drawable.ic_edit_document, it)) }
        exportFormData?.let { add(MenuEntry(Res.string.export_form_data, Res.drawable.ic_download, it)) }
        importFormData?.let { add(MenuEntry(Res.string.import_form_data, Res.drawable.ic_upload, it)) }
        tools?.let { add(MenuEntry(Res.string.tools, Res.drawable.ic_build, it)) }
    }
    val infoGroup = buildList {
        actualSize?.let { add(MenuEntry(Res.string.actual_size, Res.drawable.ic_zoom_reset, it)) }
        if (toggleFullscreen != null) {
            add(MenuEntry(Res.string.fullscreen, Res.drawable.ic_fullscreen, toggleFullscreen))
        }
        add(MenuEntry(Res.string.properties, Res.drawable.ic_description, properties))
        shortcuts?.let { add(MenuEntry(Res.string.keyboard_shortcuts, Res.drawable.ic_keyboard, it)) }
        add(MenuEntry(Res.string.about_trapezist, Res.drawable.ic_info, about))
    }
    return listOf(fileGroup, documentGroup, infoGroup).filter { it.isNotEmpty() }
}

/** Bottom sheet rendering [actions] in grouped Material 3 Expressive cards on phones. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ReaderMoreSheet(
    actions: MenuActions,
    withOpen: Boolean,
    onDismiss: () -> Unit,
) {
    val groups = actions.groups(withOpen, LocalToggleFullscreen.current)
    ReaderSheet(stringResource(Res.string.more_options), onDismiss, Modifier.verticalScroll(rememberScrollState())) { close ->
        Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            groups.forEach { entries ->
                Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
                    entries.forEachIndexed { itemIndex, entry ->
                        SegmentedListItem(
                            onClick = { close(entry.action) },
                            shapes = ListItemDefaults.segmentedShapes(itemIndex, entries.size),
                            colors = ListItemDefaults.segmentedColors(),
                            leadingContent = { Icon(painterResource(entry.icon), contentDescription = null) },
                            content = { Text(stringResource(entry.text)) },
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun MoreMenu(
    actions: MenuActions,
    withOpen: Boolean = true,
    tooltipPosition: TooltipAnchorPosition,
) {
    var menu by remember { mutableStateOf(false) }
    val groups = actions.groups(withOpen, LocalToggleFullscreen.current)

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

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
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
    onMore: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    HorizontalFloatingToolbar(
        expanded = true,
        modifier = modifier,
        colors = FloatingToolbarDefaults.vibrantFloatingToolbarColors(),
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
                contentPadding = PaddingValues(horizontal = 8.dp),
                modifier = Modifier.widthIn(max = 112.dp),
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
        if (onMore != null) {
            Tooltip(Res.string.more_options) {
                IconButton(onClick = onMore, shapes = IconButtonDefaults.shapes()) {
                    Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more_options))
                }
            }
        } else {
            MoreMenu(menu, withOpen = onAnnotate != null, tooltipPosition = TooltipAnchorPosition.Above)
        }
    }
}

/** Toggle button styled for a vibrant toolbar, inverted when [checked]. */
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
