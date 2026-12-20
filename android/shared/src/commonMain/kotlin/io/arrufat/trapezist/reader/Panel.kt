package io.arrufat.trapezist.reader

import io.arrufat.trapezist.core.Size
import kotlinx.io.IOException
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.combinedClickable
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.WindowInsetsSides
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.only
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.DropdownMenuGroup
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.DropdownMenuPopup
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.PrimaryScrollableTabRow
import androidx.compose.material3.PrimaryTabRow
import androidx.compose.material3.SheetState
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Tab
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.TooltipPosition
import androidx.compose.material3.rememberBottomSheetState
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.ContentScale
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.core.Layer
import io.arrufat.trapezist.core.SignatureInfo
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

private val PaneWidth = 360.dp

/** Per-thumbnail page actions offered in the PDF page grid context menu. */
internal class PageMenuActions(
    val onRotateLeft: (Int) -> Unit,
    val onRotateRight: (Int) -> Unit,
    val onDelete: (Int) -> Unit,
    val onCrop: (Int) -> Unit,
    val onNumberFromHere: (Int) -> Unit,
    val onExtract: (Int) -> Unit,
    val onInsertHere: (Int) -> Unit,
    val onOrganize: (Int) -> Unit,
)

/** What the panel shows, as a pane beside the pages or a sheet over them */
internal class PanelContent(
    val outline: List<OutlineItem>?,
    val labels: List<String?>?,
    val page: Int,
    val sizes: List<Size>,
    val thumbnails: Thumbnails,
    val edits: Edits,
    val dark: Boolean,
    val search: SearchState?,
    val annots: (suspend (Int) -> List<Annot>)?,
    /** PDFs' pages can be organized */
    val onOrganize: (() -> Unit)?,
    /** PDFs' bookmarks can be edited */
    val bookmarks: BookmarkActions? = null,
    /** A PDF's layers, to show or hide; empty for none */
    val layers: List<Layer> = emptyList(),
    val onToggleLayer: (Int) -> Unit = {},
    /** Signed certificate signatures in the PDF; empty when unsigned */
    val signatures: List<SignatureInfo> = emptyList(),
    val onRemoveLatestSignature: (() -> Unit)? = null,
    /** Per-thumbnail context menu actions for PDFs */
    val pageMenu: PageMenuActions? = null,
) {
    fun label(page: Int): String = labels.pageLabel(page)
}

internal enum class PanelTab { Contents, Pages, Annotations, Layers, Signatures, Results }

/** Annotations only in PDFs, Layers only in those that have them, Signatures when signed, Results only while searching */
private fun PanelContent.tabs(): List<PanelTab> = PanelTab.entries.filter {
    (it != PanelTab.Results || search != null) &&
        (it != PanelTab.Annotations || annots != null) &&
        (it != PanelTab.Layers || layers.isNotEmpty()) &&
        (it != PanelTab.Signatures || signatures.isNotEmpty())
}

/** A page, and a point down it in points */
internal typealias Jump = (page: Int, y: Float) -> Unit

/** Beside the pages, at expanded widths: stays open while reading */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun PanelPane(
    content: PanelContent,
    tab: PanelTab,
    onTab: (PanelTab) -> Unit,
    onJump: Jump,
    onResult: (Int) -> Unit,
    onAnnot: (Listed) -> Unit,
    onClose: () -> Unit,
) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        modifier = Modifier
            .width(PaneWidth)
            .fillMaxHeight(),
    ) {
        Column(Modifier.windowInsetsPadding(WindowInsets.safeDrawing.only(WindowInsetsSides.Top + WindowInsetsSides.Start))) {
            Row(Modifier.fillMaxWidth().padding(end = 8.dp, top = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                Tabs(content, tab, onTab, Modifier.weight(1f))
                Tooltip(Res.string.close, TooltipPosition.Below) {
                    IconButton(onClick = onClose, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.close))
                    }
                }
            }
            Body(content, tab, onJump, onResult, onAnnot, Modifier.weight(1f))
        }
    }
}

/** Over the pages, on phones: a jump closes it */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun PanelSheet(
    content: PanelContent,
    tab: PanelTab,
    onTab: (PanelTab) -> Unit,
    onJump: Jump,
    onResult: (Int) -> Unit,
    onAnnot: (Listed) -> Unit,
    onClose: () -> Unit,
) {
    // Fully open: a table of contents wants the height
    val sheet = rememberSheet()
    ModalBottomSheet(onDismissRequest = onClose, sheetState = sheet.state) {
        val hide = { sheet.close(onClose) }
        Tabs(content, tab, onTab)
        Body(
            content,
            tab,
            onJump = { page, y ->
                onJump(page, y)
                hide()
            },
            onResult = {
                onResult(it)
                hide()
            },
            onAnnot = {
                onAnnot(it)
                hide()
            },
            Modifier.fillMaxHeight(),
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Tabs(content: PanelContent, tab: PanelTab, onTab: (PanelTab) -> Unit, modifier: Modifier = Modifier) {
    val tabs = content.tabs()
    val selected = tabs.indexOf(tab).coerceAtLeast(0)
    val tabItems: @Composable () -> Unit = {
        for (each in tabs) {
            Tab(
                selected = each == tab,
                onClick = { onTab(each) },
                text = {
                    Text(
                        stringResource(
                            when (each) {
                                PanelTab.Contents -> Res.string.contents
                                PanelTab.Pages -> Res.string.pages
                                PanelTab.Annotations -> Res.string.annotations
                                PanelTab.Layers -> Res.string.layers
                                PanelTab.Signatures -> Res.string.signatures
                                PanelTab.Results -> Res.string.results
                            },
                        ),
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
            )
        }
    }
    if (tabs.size > 3) {
        PrimaryScrollableTabRow(selectedTabIndex = selected, modifier = modifier, containerColor = Color.Transparent, edgePadding = 12.dp, tabs = tabItems)
    } else {
        PrimaryTabRow(selectedTabIndex = selected, modifier = modifier, containerColor = Color.Transparent, tabs = tabItems)
    }
}

@Composable
private fun Body(content: PanelContent, tab: PanelTab, onJump: Jump, onResult: (Int) -> Unit, onAnnot: (Listed) -> Unit, modifier: Modifier = Modifier) {
    val search = content.search
    val annots = content.annots
    when {
        tab == PanelTab.Annotations && annots != null -> AnnotationList(content, annots, onAnnot, modifier)
        tab == PanelTab.Pages -> PageGrid(content, onJump = { onJump(it, 0f) }, modifier)
        tab == PanelTab.Layers && content.layers.isNotEmpty() -> LayerList(content.layers, content.onToggleLayer, modifier)
        tab == PanelTab.Signatures && content.signatures.isNotEmpty() -> SignatureList(content, onJump = { onJump(it, 0f) }, modifier)
        tab == PanelTab.Results && search != null -> Results(search, content::label, onResult, modifier)
        else -> Contents(content, onJump = { onJump(it.page, it.y) }, modifier)
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun PageGrid(content: PanelContent, onJump: (Int) -> Unit, modifier: Modifier = Modifier) {
    val grid = rememberLazyGridState()
    // Past the button to organize them, if there is one
    LaunchedEffect(Unit) { grid.scrollToUpperThird(content.page + if (content.onOrganize != null) 1 else 0) }
    LazyVerticalGrid(
        state = grid,
        columns = GridCells.Adaptive(96.dp),
        modifier = modifier,
        contentPadding = panelListPadding(horizontal = 16.dp, top = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        val organize = content.onOrganize
        if (organize != null) {
            item(key = "organize", span = { GridItemSpan(maxLineSpan) }) {
                Box(contentAlignment = Alignment.CenterEnd) {
                    FilledTonalButton(onClick = organize, shapes = ButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_edit_document), contentDescription = null, modifier = Modifier.padding(end = 8.dp).size(18.dp))
                        Text(stringResource(Res.string.organize_pages))
                    }
                }
            }
        }
        items(content.sizes.size, key = { it }) { page ->
            Thumbnail(content, page, current = page == content.page, onClick = { onJump(page) })
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Thumbnail(content: PanelContent, page: Int, current: Boolean, onClick: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    val haptics = LocalHapticFeedback.current
    val pageMenu = content.pageMenu
    var menuOpen by remember { mutableStateOf(false) }
    val revision = content.edits.revision(page)
    // The page as it was stays until it's drawn again
    val image by produceState(remember(page, content.dark) { content.thumbnails.cached(page, content.dark) }, page, content.dark, revision) {
        value = content.thumbnails.cached(page, content.dark) ?: try {
            content.thumbnails.get(page, content.dark)
        } catch (_: IOException) {
            value
        }
    }
    val size = content.sizes[page]
    val shape = MaterialTheme.shapes.small
    Column(
        Modifier
            .clip(MaterialTheme.shapes.medium)
            .combinedClickable(
                onClick = onClick,
                onLongClick = pageMenu?.let {
                    {
                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        menuOpen = true
                    }
                },
            )
            .padding(4.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(
            Modifier
                .fillMaxWidth()
                .aspectRatio(size.width / size.height)
                .then(
                    when {
                        current -> Modifier.border(3.dp, colors.primary, shape)
                        !content.dark -> Modifier.border(1.dp, colors.outlineVariant, shape)
                        else -> Modifier
                    },
                )
                .padding(if (current) 3.dp else 0.dp)
                .clip(shape)
                .background(if (content.dark) DarkPaper else Color.White),
        ) {
            image?.let {
                Image(it, contentDescription = null, contentScale = ContentScale.FillBounds, modifier = Modifier.fillMaxSize())
            }
        }
        Row(
            Modifier.fillMaxWidth().padding(top = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.Center,
        ) {
            Text(
                content.label(page),
                style = MaterialTheme.typography.labelMedium,
                fontWeight = if (current) FontWeight.Bold else null,
                color = if (current) colors.primary else colors.onSurfaceVariant,
                maxLines = 1,
                modifier = if (pageMenu != null) Modifier.padding(start = 24.dp) else Modifier,
            )
            if (pageMenu != null) {
                Box {
                    Tooltip(Res.string.page_options, enabled = !menuOpen) {
                        IconButton(
                            onClick = { menuOpen = true },
                            shapes = IconButtonDefaults.shapes(),
                            modifier = Modifier.size(28.dp),
                        ) {
                            Icon(
                                painterResource(Res.drawable.ic_more_vert),
                                contentDescription = stringResource(Res.string.page_options),
                                modifier = Modifier.size(16.dp),
                                tint = colors.onSurfaceVariant,
                            )
                        }
                    }
                    ThumbnailContextMenu(
                        expanded = menuOpen,
                        page = page,
                        canDelete = content.sizes.size > 1,
                        actions = pageMenu,
                        onDismiss = { menuOpen = false },
                    )
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun ThumbnailContextMenu(
    expanded: Boolean,
    page: Int,
    canDelete: Boolean,
    actions: PageMenuActions,
    onDismiss: () -> Unit,
) {
    DropdownMenuPopup(expanded = expanded, onDismissRequest = onDismiss) {
        DropdownMenuGroup(shapes = MenuDefaults.groupShape(0, 4)) {
            DropdownMenuItem(
                onClick = {
                    onDismiss()
                    actions.onRotateLeft(page)
                },
                text = { Text(stringResource(Res.string.rotate_left)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_rotate_left), contentDescription = null) },
                shape = MenuDefaults.itemShape(0, 2).shape,
            )
            DropdownMenuItem(
                onClick = {
                    onDismiss()
                    actions.onRotateRight(page)
                },
                text = { Text(stringResource(Res.string.rotate_right)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_rotate_right), contentDescription = null) },
                shape = MenuDefaults.itemShape(1, 2).shape,
            )
        }
        Spacer(Modifier.height(MenuDefaults.GroupSpacing))
        DropdownMenuGroup(shapes = MenuDefaults.groupShape(1, 4)) {
            DropdownMenuItem(
                onClick = {
                    onDismiss()
                    actions.onCrop(page)
                },
                text = { Text(stringResource(Res.string.crop_page)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_crop), contentDescription = null) },
                shape = MenuDefaults.itemShape(0, 2).shape,
            )
            DropdownMenuItem(
                onClick = {
                    onDismiss()
                    actions.onNumberFromHere(page)
                },
                text = { Text(stringResource(Res.string.number_from_here)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_format_list_numbered), contentDescription = null) },
                shape = MenuDefaults.itemShape(1, 2).shape,
            )
        }
        Spacer(Modifier.height(MenuDefaults.GroupSpacing))
        DropdownMenuGroup(shapes = MenuDefaults.groupShape(2, 4)) {
            DropdownMenuItem(
                onClick = {
                    onDismiss()
                    actions.onExtract(page)
                },
                text = { Text(stringResource(Res.string.extract_page)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_file_export), contentDescription = null) },
                shape = MenuDefaults.itemShape(0, 3).shape,
            )
            DropdownMenuItem(
                onClick = {
                    onDismiss()
                    actions.onInsertHere(page)
                },
                text = { Text(stringResource(Res.string.insert_pages_here)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_add), contentDescription = null) },
                shape = MenuDefaults.itemShape(1, 3).shape,
            )
            DropdownMenuItem(
                onClick = {
                    onDismiss()
                    actions.onOrganize(page)
                },
                text = { Text(stringResource(Res.string.organize_pages)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_edit_document), contentDescription = null) },
                shape = MenuDefaults.itemShape(2, 3).shape,
            )
        }
        Spacer(Modifier.height(MenuDefaults.GroupSpacing))
        DropdownMenuGroup(shapes = MenuDefaults.groupShape(3, 4)) {
            DropdownMenuItem(
                onClick = {
                    onDismiss()
                    actions.onDelete(page)
                },
                text = {
                    Text(
                        stringResource(Res.string.delete_page),
                        color = if (canDelete) MaterialTheme.colorScheme.error else Color.Unspecified,
                    )
                },
                leadingIcon = {
                    Icon(
                        painterResource(Res.drawable.ic_delete),
                        contentDescription = null,
                        tint = if (canDelete) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurface.copy(alpha = 0.38f),
                    )
                },
                shape = MenuDefaults.itemShape(0, 1).shape,
                enabled = canDelete,
            )
        }
    }
}

/** Certificate signatures listed in the sidebar, with status badges and Remove Latest Signature. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SignatureList(content: PanelContent, onJump: (Int) -> Unit, modifier: Modifier = Modifier) {
    val signatures = content.signatures
    if (signatures.isEmpty()) {
        PanelEmptyState(Res.string.no_signatures_doc, modifier, icon = Res.drawable.ic_verified_user)
        return
    }
    val platform = LocalPlatform.current
    val colors = MaterialTheme.colorScheme
    var confirmRemove by remember { mutableStateOf(false) }

    LazyColumn(
        modifier = modifier,
        contentPadding = panelListPadding(horizontal = 12.dp, top = 8.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp),
    ) {
        items(signatures) { sig ->
            val (statusLabel, badgeBg, badgeFg) = when (sig.status) {
                SignatureInfo.STATUS_VALID -> Triple(Res.string.sig_status_valid, colors.primaryContainer, colors.onPrimaryContainer)
                SignatureInfo.STATUS_UNTRUSTED -> Triple(Res.string.sig_status_untrusted, colors.tertiaryContainer, colors.onTertiaryContainer)
                SignatureInfo.STATUS_INVALID -> Triple(Res.string.sig_status_invalid, colors.errorContainer, colors.onErrorContainer)
                else -> Triple(Res.string.sig_status_unchecked, colors.surfaceContainerHighest, colors.onSurfaceVariant)
            }
            Card(
                onClick = { if (sig.page >= 0) onJump(sig.page) },
                shape = MaterialTheme.shapes.large,
                colors = CardDefaults.cardColors(containerColor = colors.surfaceContainerHigh),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                    Row(
                        Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            painterResource(Res.drawable.ic_verified_user),
                            contentDescription = null,
                            tint = badgeFg,
                            modifier = Modifier.size(20.dp),
                        )
                        Text(
                            sig.signer.ifBlank { stringResource(Res.string.sig_unknown_signer) },
                            style = MaterialTheme.typography.titleSmall,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f),
                        )
                        if (sig.page >= 0) {
                            Text(
                                content.label(sig.page),
                                style = MaterialTheme.typography.labelMedium,
                                color = colors.onSurfaceVariant,
                            )
                        }
                    }
                    Surface(shape = MaterialTheme.shapes.small, color = badgeBg) {
                        Text(
                            stringResource(statusLabel),
                            style = MaterialTheme.typography.labelSmall,
                            color = badgeFg,
                            modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp),
                        )
                    }
                    if (sig.detail.isNotBlank()) {
                        Text(sig.detail, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
                    }
                    if (sig.date > 0L) {
                        Text(
                            stringResource(Res.string.sig_signed_on, platform.formatDateTime(sig.date)),
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.onSurfaceVariant,
                        )
                    }
                    if (sig.reason.isNotBlank()) {
                        Text(
                            stringResource(Res.string.sig_reason, sig.reason),
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.onSurfaceVariant,
                        )
                    }
                    if (sig.location.isNotBlank()) {
                        Text(
                            stringResource(Res.string.sig_location, sig.location),
                            style = MaterialTheme.typography.bodySmall,
                            color = colors.onSurfaceVariant,
                        )
                    }
                    val remove = content.onRemoveLatestSignature
                    if (sig.removable && remove != null) {
                        Row(Modifier.fillMaxWidth().padding(top = 4.dp), horizontalArrangement = Arrangement.End) {
                            FilledTonalButton(
                                onClick = { confirmRemove = true },
                                shapes = ButtonDefaults.shapes(),
                                colors = ButtonDefaults.filledTonalButtonColors(
                                    containerColor = colors.errorContainer,
                                    contentColor = colors.onErrorContainer,
                                ),
                            ) {
                                Icon(painterResource(Res.drawable.ic_delete), contentDescription = null, modifier = Modifier.size(18.dp))
                                Spacer(Modifier.size(6.dp))
                                Text(stringResource(Res.string.remove_latest_signature))
                            }
                        }
                    }
                }
            }
        }
    }

    if (confirmRemove) {
        AlertDialog(
            onDismissRequest = { confirmRemove = false },
            title = { Text(stringResource(Res.string.remove_signature_title)) },
            text = { Text(stringResource(Res.string.remove_signature_body)) },
            confirmButton = {
                Button(
                    onClick = {
                        confirmRemove = false
                        content.onRemoveLatestSignature?.invoke()
                    },
                    shapes = ButtonDefaults.shapes(),
                    colors = ButtonDefaults.buttonColors(
                        containerColor = colors.error,
                        contentColor = colors.onError,
                    ),
                ) {
                    Text(stringResource(Res.string.remove))
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmRemove = false }, shapes = ButtonDefaults.shapes()) {
                    Text(stringResource(Res.string.cancel))
                }
            },
        )
    }
}

/** The outline as a tree, opened down to the section being read, which stands out */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Contents(content: PanelContent, onJump: (OutlineItem) -> Unit, modifier: Modifier = Modifier) {
    val items = content.outline
    if (items == null) {
        Box(modifier.fillMaxSize(), contentAlignment = Alignment.Center) { LoadingIndicator() }
        return
    }
    val bookmarks = content.bookmarks
    if (items.isEmpty()) {
        Column(modifier.fillMaxSize()) {
            PanelEmptyState(Res.string.no_contents, Modifier.weight(1f), icon = Res.drawable.ic_toc)
            if (bookmarks != null) AddBookmark(bookmarks, Modifier.align(Alignment.CenterHorizontally))
        }
        return
    }
    val tree = remember(items) { Tree(items) }
    val current = remember(tree, content.page) { tree.current(content.page) }
    // Where a bookmark just added or edited went, which stays in view
    val edited = bookmarks?.last?.invoke()?.takeIf { it in items.indices }
    // Indices of open branches, opened down to the current section at first, and to the
    // bookmark edited
    var open by rememberSaveable(items) { mutableStateOf((tree.ancestors(current) + edited?.let(tree::ancestors).orEmpty()).distinct()) }
    val openSet = remember(open) { open.toSet() }
    val rows = remember(tree, openSet) { tree.visible(openSet) }
    val list = rememberLazyListState()
    LaunchedEffect(tree) {
        val row = rows.indexOf(edited ?: current)
        // Past the button to add one
        if (row >= 0) list.scrollToUpperThird(row + if (bookmarks != null) 1 else 0)
    }
    LazyColumn(
        state = list,
        modifier = modifier,
        contentPadding = panelListPadding(),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        if (bookmarks != null) {
            item(key = "add") { AddBookmark(bookmarks, Modifier.padding(bottom = 4.dp)) }
        }
        items(rows, key = { it }) { i ->
            val item = items[i]
            val isOpen = i in openSet
            val toggle = { open = if (isOpen) open - i else open + i }
            Entry(
                item = item,
                label = if (item.page < 0) null else content.label(item.page),
                branch = tree.hasChildren(i),
                isOpen = isOpen,
                current = i == current,
                onToggle = toggle,
                onClick = { if (item.page >= 0) onJump(item) else toggle() },
                index = i,
                bookmarks = bookmarks,
                modifier = Modifier.animateItem(),
            )
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun Entry(
    item: OutlineItem,
    label: String?,
    branch: Boolean,
    isOpen: Boolean,
    current: Boolean,
    onToggle: () -> Unit,
    onClick: () -> Unit,
    /** Its place in the outline, for [bookmarks] to edit it */
    index: Int,
    bookmarks: BookmarkActions?,
    modifier: Modifier = Modifier,
) {
    val colors = MaterialTheme.colorScheme
    val haptics = LocalHapticFeedback.current
    var menu by remember { mutableStateOf(false) }
    Row(
        modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .clip(CircleShape)
            .background(if (current) colors.secondaryContainer else Color.Transparent)
            .combinedClickable(
                onClick = onClick,
                onLongClick = bookmarks?.let {
                    {
                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        menu = true
                    }
                },
            )
            .padding(start = (item.depth.coerceAtMost(8) * 16).dp, end = 16.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (bookmarks != null) Box { BookmarkMenu(index, bookmarks, menu, onDismiss = { menu = false }) }
        if (branch) {
            val turn = animateFloatAsState(if (isOpen) 90f else 0f, MaterialTheme.motionScheme.fastSpatialSpec(), label = "chevron")
            val toggleDesc = if (isOpen) Res.string.collapse else Res.string.expand
            Tooltip(toggleDesc) {
                IconButton(onClick = onToggle, shapes = IconButtonDefaults.shapes()) {
                    Icon(
                        painterResource(Res.drawable.ic_chevron_right),
                        contentDescription = stringResource(toggleDesc),
                        modifier = Modifier.graphicsLayer { rotationZ = turn.value },
                    )
                }
            }
        } else {
            Spacer(Modifier.size(48.dp))
        }
        Text(
            item.title,
            style = MaterialTheme.typography.bodyLarge,
            fontWeight = if (current) FontWeight.SemiBold else null,
            color = if (current) colors.onSecondaryContainer else colors.onSurface,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f).padding(vertical = 8.dp),
        )
        if (label != null) {
            Text(
                label,
                style = MaterialTheme.typography.labelMedium,
                color = if (current) colors.onSecondaryContainer else colors.onSurfaceVariant,
                maxLines = 1,
                modifier = Modifier.padding(start = 12.dp),
            )
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun AddBookmark(bookmarks: BookmarkActions, modifier: Modifier = Modifier) {
    FilledTonalButton(onClick = bookmarks.add, shapes = ButtonDefaults.shapes(), modifier = modifier) {
        Icon(painterResource(Res.drawable.ic_bookmark_add), contentDescription = null, modifier = Modifier.size(ButtonDefaults.IconSize))
        Spacer(Modifier.size(ButtonDefaults.IconSpacing))
        Text(stringResource(Res.string.add_bookmark))
    }
}

private class Tree(private val items: List<OutlineItem>) {
    fun hasChildren(i: Int): Boolean = i + 1 < items.size && items[i + 1].depth > items[i].depth

    /** The last entry at or before [page]; -1 if none */
    fun current(page: Int): Int = items.indexOfLast { it.page in 0..page }

    /** The branches that must be open to show [i] */
    fun ancestors(i: Int): List<Int> {
        if (i < 0) return emptyList()
        val found = mutableListOf<Int>()
        var depth = items[i].depth
        for (j in i - 1 downTo 0) {
            if (items[j].depth < depth) {
                found += j
                depth = items[j].depth
            }
        }
        return found
    }

    fun visible(open: Set<Int>): List<Int> {
        val shown = mutableListOf<Int>()
        // Entries deeper than this are inside a closed branch
        var hiddenBelow = Int.MAX_VALUE
        for ((i, item) in items.withIndex()) {
            if (item.depth > hiddenBelow) continue
            hiddenBelow = Int.MAX_VALUE
            shown += i
            if (hasChildren(i) && i !in open) hiddenBelow = item.depth
        }
        return shown
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun PanelEmptyState(message: StringResource, modifier: Modifier = Modifier, icon: DrawableResource? = null) {
    Column(
        modifier.fillMaxSize().padding(32.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        if (icon != null) {
            Box(
                Modifier
                    .size(80.dp)
                    .clip(MaterialShapes.Cookie9Sided.toShape())
                    .background(MaterialTheme.colorScheme.surfaceContainerHighest),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    painterResource(icon),
                    contentDescription = null,
                    modifier = Modifier.size(32.dp),
                    tint = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
        Text(
            stringResource(message),
            style = MaterialTheme.typography.bodyLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

@Composable
internal fun panelListPadding(horizontal: Dp = 12.dp, top: Dp = 0.dp, extraBottom: Dp = 24.dp) = PaddingValues(
    start = horizontal,
    end = horizontal,
    top = top,
    bottom = WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding() + extraBottom,
)

@OptIn(ExperimentalMaterial3Api::class)
internal class Sheet(val state: SheetState, private val scope: CoroutineScope) {
    /** Slides it away, then [then], as closing it from inside should */
    fun close(then: () -> Unit) {
        scope.launch { state.hide() }.invokeOnCompletion { then() }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun rememberSheet(): Sheet {
    val state = rememberBottomSheetState(SheetValue.Hidden, setOf(SheetValue.Hidden, SheetValue.Expanded))
    val scope = rememberCoroutineScope()
    return remember(state, scope) { Sheet(state, scope) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun ReaderSheet(
    title: String,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable ColumnScope.(close: (() -> Unit) -> Unit) -> Unit,
) {
    val sheet = rememberSheet()
    ModalBottomSheet(onDismissRequest = onDismiss, sheetState = sheet.state) {
        Column(
            modifier
                .fillMaxWidth()
                .padding(horizontal = 24.dp)
                .padding(bottom = 16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(title, style = MaterialTheme.typography.titleLarge)
            content(sheet::close)
        }
    }
}
