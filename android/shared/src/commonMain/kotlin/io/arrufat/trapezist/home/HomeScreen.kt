package io.arrufat.trapezist.home

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.AssistChip
import androidx.compose.material3.Card
import androidx.compose.material3.AssistChip
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.DropdownMenuGroup
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.DropdownMenuPopup
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LargeFlexibleTopAppBar
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SelectableDropdownMenuItem
import androidx.compose.material3.SmallExtendedFloatingActionButton
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TooltipAnchorPosition
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.navigationevent.NavigationEventInfo
import androidx.navigationevent.compose.NavigationBackHandler
import androidx.navigationevent.compose.rememberNavigationEventState
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Lru
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.Viewing
import io.arrufat.trapezist.core.SearchOptions
import io.arrufat.trapezist.data.CoverSize
import io.arrufat.trapezist.data.HomeFilter
import io.arrufat.trapezist.data.HomeLayout
import io.arrufat.trapezist.data.HomeSort
import io.arrufat.trapezist.data.Recent
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.documentBounds
import io.arrufat.trapezist.reader.AboutDialog
import io.arrufat.trapezist.reader.BarTextFieldColors
import io.arrufat.trapezist.reader.Choice
import io.arrufat.trapezist.reader.ConnectedChoices
import io.arrufat.trapezist.reader.SearchOptionsMenu
import io.arrufat.trapezist.reader.ShortcutsDialog
import io.arrufat.trapezist.rememberWindowLayout
import io.arrufat.trapezist.resources.*
import kotlinx.coroutines.delay
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.pluralStringResource
import org.jetbrains.compose.resources.stringResource

private val SearchIn = listOf(Choice(false, Res.string.by_name), Choice(true, Res.string.by_text))

private val BookExtensions = setOf("epub", "mobi", "fb2", "azw", "azw3", "cbz", "cbr", "xps", "oxps")

private fun extensionOf(recent: Recent): String? {
    fun extract(raw: String): String? {
        val cleaned = raw.substringBefore('?').substringBefore('#')
            .replace("%2e", ".", ignoreCase = true)
            .replace("%2f", "/", ignoreCase = true)
        val segment = cleaned.substringAfterLast('/')
        val dot = segment.lastIndexOf('.')
        if (dot <= 0 || dot == segment.lastIndex) return null
        return segment.substring(dot + 1).lowercase()
    }
    return extract(recent.uri) ?: extract(recent.name)
}

/** Returns `true` if [recent] has a recognized e-book or comic file extension. */
fun isBookRecent(recent: Recent): Boolean = extensionOf(recent) in BookExtensions

/** Returns `true` if [recent] is a PDF or has no recognized extension. */
fun isPdfRecent(recent: Recent): Boolean {
    val ext = extensionOf(recent)
    return ext == "pdf" || ext == null
}

/** Returns `true` if [recent] has reading progress past page 0 and before its final page. */
fun isInProgressRecent(recent: Recent): Boolean =
    recent.pageCount > 1 &&
        (recent.position.page > 0 || recent.position.offset > 0f) &&
        recent.position.page < recent.pageCount - 1

/** Filters [recents] by [filter] and sorts them according to [sort]. */
fun filterAndSortRecents(recents: List<Recent>, filter: HomeFilter, sort: HomeSort): List<Recent> {
    val filtered = when (filter) {
        HomeFilter.All -> recents
        HomeFilter.Pdf -> recents.filter(::isPdfRecent)
        HomeFilter.Books -> recents.filter(::isBookRecent)
        HomeFilter.InProgress -> recents.filter(::isInProgressRecent)
    }
    return when (sort) {
        HomeSort.Recent -> filtered
        HomeSort.Name -> filtered.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.name })
        HomeSort.NameDesc -> filtered.sortedWith(compareByDescending(String.CASE_INSENSITIVE_ORDER) { it.name })
    }
}

private val FilterEntries: List<Pair<HomeFilter, StringResource>> = listOf(
    HomeFilter.All to Res.string.filter_all,
    HomeFilter.Pdf to Res.string.filter_pdfs,
    HomeFilter.Books to Res.string.filter_books,
    HomeFilter.InProgress to Res.string.filter_in_progress,
)

/** Error banner displayed when a regular-expression search query fails to compile. */
@Composable
fun InvalidRegexBanner(modifier: Modifier = Modifier) {
    Row(
        modifier
            .fillMaxWidth()
            .background(MaterialTheme.colorScheme.errorContainer)
            .padding(horizontal = 16.dp, vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Icon(
            painterResource(Res.drawable.ic_regular_expression),
            contentDescription = null,
            tint = MaterialTheme.colorScheme.onErrorContainer,
            modifier = Modifier.size(16.dp),
        )
        Text(
            stringResource(Res.string.invalid_regex),
            style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.colorScheme.onErrorContainer,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

/** Start screen listing recent documents with filtering, sorting, name/full-text search, and preferences. */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class, ExperimentalComposeUiApi::class)
@Composable
fun Home(
    recents: List<Recent>,
    failure: Viewing.Failed?,
    settings: Settings,
    onSettings: ((Settings) -> Settings) -> Unit,
    onOpen: () -> Unit,
    onPick: (Recent) -> Unit,
    onForget: (Recent) -> Unit,
    onDismissFailure: () -> Unit,
    search: HomeSearch,
    fullText: FullText,
    onPickFound: (Recent, String, SearchOptions, Int) -> Unit,
) {
    val window = rememberWindowLayout()
    val short = window.isCompactHeight
    val bar = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()
    val grid = rememberLazyGridState()
    val list = rememberLazyListState()
    val atTop by remember(settings.homeLayout) {
        derivedStateOf {
            when (settings.homeLayout) {
                HomeLayout.Covers -> !grid.canScrollBackward
                HomeLayout.List -> !list.canScrollBackward
            }
        }
    }
    val snackbar = remember { SnackbarHostState() }
    var searching by search::searching
    var query by search::query
    var inText by search::inText
    var options by search::options
    val flags = options.flags
    val textQuery = query.trim().takeIf { searching && inText && it.isNotEmpty() }
    var preferences by rememberSaveable { mutableStateOf(false) }
    var showShortcuts by rememberSaveable { mutableStateOf(false) }
    var showAbout by rememberSaveable { mutableStateOf(false) }
    if (failure != null) {
        val message = stringResource(failure.message)
        LaunchedEffect(failure) {
            snackbar.showSnackbar(listOfNotNull(message, failure.detail).joinToString("\n"))
            onDismissFailure()
        }
    }
    val sorted = remember(recents, settings.homeFilter, settings.homeSort) {
        filterAndSortRecents(recents, settings.homeFilter, settings.homeSort)
    }
    val shown by remember(sorted, search, fullText) {
        derivedStateOf {
            val typed = search.query.trim()
            when {
                search.searching && search.inText && typed.isNotEmpty() -> sorted.filter { it.uri in fullText.found }
                typed.isEmpty() || search.inText -> sorted
                else -> sorted.filter { it.name.contains(typed, ignoreCase = true) }
            }
        }
    }
    LaunchedEffect(textQuery, flags, sorted) {
        if (textQuery == null) return@LaunchedEffect
        delay(300)
        fullText.search(sorted, textQuery, options)
    }
    val closeSearch = {
        searching = false
        query = ""
        fullText.clear()
    }
    NavigationBackHandler(
        state = rememberNavigationEventState(NavigationEventInfo.None),
        isBackEnabled = searching,
        onBackCompleted = closeSearch,
    )
    val title: @Composable () -> Unit = { Text(stringResource(Res.string.app_name)) }
    val subtitle: @Composable () -> Unit = { Text(stringResource(Res.string.recent)) }
    val actions: @Composable RowScope.() -> Unit = {
        Tooltip(Res.string.search_recents, TooltipAnchorPosition.Below) {
            IconButton(onClick = { searching = true }, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_search), contentDescription = stringResource(Res.string.search_recents))
            }
        }
        val layoutDesc = if (settings.homeLayout == HomeLayout.Covers) Res.string.home_layout_list else Res.string.home_layout_covers
        Tooltip(layoutDesc, TooltipAnchorPosition.Below) {
            IconButton(
                onClick = {
                    val next = if (settings.homeLayout == HomeLayout.Covers) HomeLayout.List else HomeLayout.Covers
                    onSettings { it.copy(homeLayout = next) }
                },
                shapes = IconButtonDefaults.shapes(),
            ) {
                Icon(
                    painterResource(if (settings.homeLayout == HomeLayout.Covers) Res.drawable.ic_list else Res.drawable.ic_grid_view),
                    contentDescription = stringResource(layoutDesc),
                )
            }
        }
        HomeMenu(
            showCoverSizes = settings.homeLayout == HomeLayout.Covers,
            coverSize = settings.coverSize,
            showShortcuts = !window.isPhone,
            onCoverSize = { size -> onSettings { it.copy(coverSize = size) } },
            onPreferences = { preferences = true },
            onShortcuts = { showShortcuts = true },
            onAbout = { showAbout = true },
        )
    }
    val colors = TopAppBarDefaults.topAppBarColors(
        containerColor = MaterialTheme.colorScheme.surface,
        scrolledContainerColor = MaterialTheme.colorScheme.surfaceContainer,
    )
    Scaffold(
        modifier = Modifier.nestedScroll(bar.nestedScrollConnection),
        containerColor = MaterialTheme.colorScheme.surface,
        topBar = {
            when {
                searching -> RecentSearch(
                    query,
                    onQuery = { query = it },
                    inText = inText,
                    onInText = {
                        inText = it
                        if (!it) fullText.clear()
                    },
                    options = options,
                    onOptions = { options = it },
                    status = if (textQuery != null) fullText else null,
                    onClose = closeSearch,
                )
                short -> TopAppBar(title = title, subtitle = subtitle, actions = actions, scrollBehavior = bar, colors = colors)
                else -> LargeFlexibleTopAppBar(title = title, subtitle = subtitle, actions = actions, scrollBehavior = bar, colors = colors)
            }
        },
        floatingActionButton = {
            SmallExtendedFloatingActionButton(
                onClick = onOpen,
                expanded = atTop,
                icon = { Icon(painterResource(Res.drawable.ic_folder_open), contentDescription = null) },
                text = { Text(stringResource(Res.string.open)) },
            )
        },
        snackbarHost = { SnackbarHost(snackbar) },
    ) { padding ->
        val emptyMessage = when {
            textQuery != null && fullText.invalidRegex -> Res.string.invalid_regex
            textQuery != null -> Res.string.no_recent_holds
            search.query.isNotBlank() -> Res.string.no_matches_recent
            else -> Res.string.no_filter_matches
        }
        val showEmpty = shown.isEmpty() && !(textQuery != null && fullText.running)
        val contentPadding = PaddingValues(
            start = 16.dp,
            end = 16.dp,
            top = padding.calculateTopPadding() + 4.dp,
            bottom = padding.calculateBottomPadding() + 88.dp,
        )
        val filterRow: @Composable () -> Unit = {
            HomeFilterRow(
                selected = settings.homeFilter,
                sort = settings.homeSort,
                onSelect = { filter -> onSettings { it.copy(homeFilter = filter) } },
                onSort = { sort -> onSettings { it.copy(homeSort = sort) } },
            )
        }
        val openRecent: (Recent, Found?) -> Unit = { recent, found ->
            if (found != null && textQuery != null) onPickFound(recent, textQuery, options, found.firstPage) else onPick(recent)
        }
        val cellMinWidth = when (settings.coverSize) {
            CoverSize.Small -> if (short) 96.dp else 112.dp
            CoverSize.Medium -> if (short) 120.dp else 144.dp
            CoverSize.Large -> if (short) 156.dp else 196.dp
        }
        when (settings.homeLayout) {
            HomeLayout.Covers -> LazyVerticalGrid(
                state = grid,
                columns = GridCells.Adaptive(cellMinWidth),
                contentPadding = contentPadding,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp),
                modifier = Modifier.fillMaxSize(),
            ) {
                item(key = "filters", span = { GridItemSpan(maxLineSpan) }) { filterRow() }
                if (showEmpty) {
                    item(key = "empty", span = { GridItemSpan(maxLineSpan) }) { EmptyRecents(emptyMessage) }
                } else {
                    items(shown, key = { it.uri }) { recent ->
                        val found = if (textQuery != null) fullText.found[recent.uri] else null
                        RecentCard(
                            recent,
                            found,
                            onClick = { openRecent(recent, found) },
                            onForget = { onForget(recent) },
                            Modifier.animateItem(),
                        )
                    }
                }
            }
            HomeLayout.List -> LazyColumn(
                state = list,
                contentPadding = contentPadding,
                verticalArrangement = Arrangement.spacedBy(8.dp),
                modifier = Modifier.fillMaxSize(),
            ) {
                item(key = "filters") { filterRow() }
                if (showEmpty) {
                    item(key = "empty") { EmptyRecents(emptyMessage) }
                } else {
                    items(shown, key = { it.uri }) { recent ->
                        val found = if (textQuery != null) fullText.found[recent.uri] else null
                        RecentListRow(
                            recent,
                            found,
                            onClick = { openRecent(recent, found) },
                            onForget = { onForget(recent) },
                            Modifier.animateItem(),
                        )
                    }
                }
            }
        }
    }
    if (preferences) Preferences(settings, onSettings, onDismiss = { preferences = false })
    if (showShortcuts) ShortcutsDialog(onDismiss = { showShortcuts = false })
    if (showAbout) AboutDialog(onDismiss = { showAbout = false })
}

@Composable
private fun EmptyRecents(message: StringResource) {
    Box(
        Modifier.fillMaxWidth().padding(vertical = 64.dp),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            stringResource(message),
            style = MaterialTheme.typography.bodyLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

private val SortEntries: List<Pair<HomeSort, StringResource>> = listOf(
    HomeSort.Recent to Res.string.sort_recent,
    HomeSort.Name to Res.string.sort_name_asc,
    HomeSort.NameDesc to Res.string.sort_name_desc,
)

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun HomeFilterRow(
    selected: HomeFilter,
    sort: HomeSort,
    onSelect: (HomeFilter) -> Unit,
    onSort: (HomeSort) -> Unit,
) {
    var sortMenu by remember { mutableStateOf(false) }
    val sortLabel = SortEntries.firstOrNull { it.first == sort }?.second ?: Res.string.sort_recent
    Row(
        Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        for ((filter, label) in FilterEntries) {
            val isSelected = selected == filter
            FilterChip(
                selected = isSelected,
                onClick = { onSelect(filter) },
                label = { Text(stringResource(label)) },
                leadingIcon = if (isSelected) {
                    { Icon(painterResource(Res.drawable.ic_check), contentDescription = null, modifier = Modifier.size(18.dp)) }
                } else {
                    null
                },
            )
        }
        Box {
            AssistChip(
                onClick = { sortMenu = true },
                label = { Text(stringResource(sortLabel)) },
                trailingIcon = {
                    Icon(painterResource(Res.drawable.ic_arrow_drop_down), contentDescription = stringResource(Res.string.sort_by), modifier = Modifier.size(18.dp))
                },
            )
            DropdownMenuPopup(expanded = sortMenu, onDismissRequest = { sortMenu = false }) {
                DropdownMenuGroup(shapes = MenuDefaults.groupShape(0, 1)) {
                    SortEntries.forEachIndexed { index, (value, label) ->
                        SelectableDropdownMenuItem(
                            selected = sort == value,
                            onClick = {
                                sortMenu = false
                                onSort(value)
                            },
                            text = { Text(stringResource(label)) },
                            shapes = MenuDefaults.itemShape(index, SortEntries.size),
                            selectedLeadingIcon = { Icon(painterResource(Res.drawable.ic_check), contentDescription = null) },
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun HomeMenu(
    showCoverSizes: Boolean,
    coverSize: CoverSize,
    showShortcuts: Boolean,
    onCoverSize: (CoverSize) -> Unit,
    onPreferences: () -> Unit,
    onShortcuts: () -> Unit,
    onAbout: () -> Unit,
) {
    var menu by remember { mutableStateOf(false) }
    val groupCount = if (showCoverSizes) 2 else 1
    var g = 0

    Box {
        Tooltip(Res.string.more_options, TooltipAnchorPosition.Below, enabled = !menu) {
            IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more_options))
            }
        }
        DropdownMenuPopup(expanded = menu, onDismissRequest = { menu = false }) {
            if (showCoverSizes) {
                DropdownMenuGroup(shapes = MenuDefaults.groupShape(g++, groupCount)) {
                    val sizes = listOf(
                        CoverSize.Small to Res.string.cover_size_small,
                        CoverSize.Medium to Res.string.cover_size_medium,
                        CoverSize.Large to Res.string.cover_size_large,
                    )
                    sizes.forEachIndexed { index, (value, label) ->
                        SelectableDropdownMenuItem(
                            selected = coverSize == value,
                            onClick = {
                                menu = false
                                onCoverSize(value)
                            },
                            text = { Text(stringResource(label)) },
                            shapes = MenuDefaults.itemShape(index, sizes.size),
                            selectedLeadingIcon = { Icon(painterResource(Res.drawable.ic_check), contentDescription = null) },
                        )
                    }
                }
                Spacer(Modifier.height(MenuDefaults.GroupSpacing))
            }
            val infoCount = if (showShortcuts) 3 else 2
            var itemIndex = 0
            DropdownMenuGroup(shapes = MenuDefaults.groupShape(g, groupCount)) {
                DropdownMenuItem(
                    onClick = {
                        menu = false
                        onPreferences()
                    },
                    text = { Text(stringResource(Res.string.preferences)) },
                    leadingIcon = { Icon(painterResource(Res.drawable.ic_tune), contentDescription = null) },
                    shape = MenuDefaults.itemShape(itemIndex++, infoCount).shape,
                )
                if (showShortcuts) {
                    DropdownMenuItem(
                        onClick = {
                            menu = false
                            onShortcuts()
                        },
                        text = { Text(stringResource(Res.string.keyboard_shortcuts)) },
                        leadingIcon = { Icon(painterResource(Res.drawable.ic_keyboard), contentDescription = null) },
                        shape = MenuDefaults.itemShape(itemIndex++, infoCount).shape,
                    )
                }
                DropdownMenuItem(
                    onClick = {
                        menu = false
                        onAbout()
                    },
                    text = { Text(stringResource(Res.string.about_trapezist)) },
                    leadingIcon = { Icon(painterResource(Res.drawable.ic_info), contentDescription = null) },
                    shape = MenuDefaults.itemShape(itemIndex, infoCount).shape,
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun RecentSearch(
    query: String,
    onQuery: (String) -> Unit,
    inText: Boolean,
    onInText: (Boolean) -> Unit,
    options: SearchOptions,
    onOptions: (SearchOptions) -> Unit,
    status: FullText?,
    onClose: () -> Unit,
) {
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { if (query.isEmpty()) focus.requestFocus() }
    Surface(color = MaterialTheme.colorScheme.surfaceContainer, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.statusBarsPadding()) {
            Row(
                Modifier.fillMaxWidth().heightIn(min = 64.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Tooltip(Res.string.close_search, TooltipAnchorPosition.Below) {
                    IconButton(onClick = onClose, shapes = IconButtonDefaults.shapes(), modifier = Modifier.padding(start = 4.dp)) {
                        Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = stringResource(Res.string.close_search))
                    }
                }
                TextField(
                    value = query,
                    onValueChange = onQuery,
                    placeholder = { Text(stringResource(if (inText) Res.string.search_recent_text else Res.string.search_recents)) },
                    isError = status?.invalidRegex == true,
                    singleLine = true,
                    colors = BarTextFieldColors,
                    modifier = Modifier.weight(1f).focusRequester(focus),
                )
                if (query.isNotEmpty()) {
                    Tooltip(Res.string.clear, TooltipAnchorPosition.Below) {
                        IconButton(
                            onClick = {
                                onQuery("")
                                focus.requestFocus()
                            },
                            shapes = IconButtonDefaults.shapes(),
                        ) {
                            Icon(painterResource(Res.drawable.ic_close), contentDescription = stringResource(Res.string.clear))
                        }
                    }
                }
                if (inText) SearchOptionsMenu(options, onOptions)
            }
            Box(Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp)) {
                ConnectedChoices(SearchIn, inText, onInText)
            }
            if (status != null) FullTextStatus(status)
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun FullTextStatus(fullText: FullText) {
    if (fullText.invalidRegex) {
        InvalidRegexBanner()
        return
    }
    val running = fullText.running && fullText.total > 0
    val text = when {
        running -> stringResource(Res.string.searching_of, minOf(fullText.searched + 1, fullText.total), fullText.total)
        fullText.failed > 0 -> pluralStringResource(Res.plurals.cant_search_count, fullText.failed, fullText.failed)
        else -> return
    }
    Column(Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, bottom = 12.dp)) {
        Text(text, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (running) {
            LinearWavyProgressIndicator(
                progress = { fullText.searched.toFloat() / fullText.total },
                modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
            )
        }
    }
}

@Composable
private fun RecentSubtitle(recent: Recent, found: Found?, modifier: Modifier = Modifier) {
    Text(
        if (found != null) {
            pluralStringResource(Res.plurals.results_count, found.count, found.count)
        } else {
            stringResource(Res.string.page_of_count, recent.position.page + 1, recent.pageCount)
        },
        style = MaterialTheme.typography.labelMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = modifier,
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun RecentOverflowButton(expanded: Boolean, onExpandedChange: (Boolean) -> Unit, onForget: () -> Unit) {
    Box {
        Tooltip(Res.string.more, enabled = !expanded) {
            IconButton(onClick = { onExpandedChange(true) }, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more))
            }
        }
        DropdownMenuPopup(expanded = expanded, onDismissRequest = { onExpandedChange(false) }) {
            DropdownMenuGroup(shapes = MenuDefaults.groupShape(0, 1)) {
                DropdownMenuItem(
                    onClick = {
                        onExpandedChange(false)
                        onForget()
                    },
                    text = { Text(stringResource(Res.string.remove_recent)) },
                    leadingIcon = { Icon(painterResource(Res.drawable.ic_delete), contentDescription = null) },
                    shape = MenuDefaults.itemShape(0, 1).shape,
                )
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun RecentCard(recent: Recent, found: Found?, onClick: () -> Unit, onForget: () -> Unit, modifier: Modifier = Modifier) {
    var menu by remember { mutableStateOf(false) }
    Card(
        modifier = modifier.documentBounds(recent.place, MaterialTheme.shapes.large),
        shape = MaterialTheme.shapes.large,
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
    ) {
        Column(Modifier.combinedClickable(onClick = onClick, onLongClick = { menu = true })) {
            Cover(recent, Modifier.fillMaxWidth().aspectRatio(3f / 4f))
            Column(Modifier.padding(start = 16.dp, top = 12.dp, end = 4.dp, bottom = 4.dp)) {
                Text(
                    recent.name,
                    style = MaterialTheme.typography.titleSmall,
                    minLines = 2,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.padding(end = 12.dp),
                )
                LinearProgressIndicator(
                    progress = { recent.progress },
                    drawStopIndicator = {},
                    modifier = Modifier.fillMaxWidth().padding(top = 12.dp, end = 12.dp),
                )
                Row(verticalAlignment = Alignment.CenterVertically) {
                    RecentSubtitle(recent, found, Modifier.weight(1f))
                    RecentOverflowButton(expanded = menu, onExpandedChange = { menu = it }, onForget = onForget)
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun RecentListRow(recent: Recent, found: Found?, onClick: () -> Unit, onForget: () -> Unit, modifier: Modifier = Modifier) {
    var menu by remember { mutableStateOf(false) }
    Card(
        modifier = modifier.fillMaxWidth().documentBounds(recent.place, MaterialTheme.shapes.large),
        shape = MaterialTheme.shapes.large,
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
    ) {
        Row(
            Modifier
                .fillMaxWidth()
                .combinedClickable(onClick = onClick, onLongClick = { menu = true })
                .padding(start = 12.dp, top = 10.dp, bottom = 10.dp, end = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Cover(
                recent,
                Modifier
                    .width(48.dp)
                    .aspectRatio(3f / 4f)
                    .clip(MaterialTheme.shapes.small),
            )
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    recent.name,
                    style = MaterialTheme.typography.titleSmall,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                )
                LinearProgressIndicator(
                    progress = { recent.progress },
                    drawStopIndicator = {},
                    modifier = Modifier.fillMaxWidth(),
                )
                RecentSubtitle(recent, found)
            }
            RecentOverflowButton(expanded = menu, onExpandedChange = { menu = it }, onForget = onForget)
        }
    }
}

private val coverCache = Lru<String, ImageBitmap>(60)

@Composable
private fun Cover(recent: Recent, modifier: Modifier = Modifier) {
    val platform = LocalPlatform.current
    val key = "${recent.cover}:${recent.uri}"
    val cover by produceState(remember(key) { coverCache[key] }, key) {
        if (value != null) return@produceState
        val decoded = platform.cover(recent.place)
        if (decoded != null) {
            coverCache.put(key, decoded)
            value = decoded
        }
    }
    Box(modifier.background(MaterialTheme.colorScheme.surfaceContainerHighest), contentAlignment = Alignment.Center) {
        val image = cover
        if (image != null) {
            Image(
                image,
                contentDescription = null,
                contentScale = ContentScale.Crop,
                alignment = Alignment.TopCenter,
                modifier = Modifier.fillMaxSize(),
            )
        } else {
            Icon(
                painterResource(Res.drawable.ic_description),
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(32.dp),
            )
        }
    }
}

/** Mutable search UI state for the Home screen. */
@Stable
class HomeSearch {
    var searching by mutableStateOf(false)
    var query by mutableStateOf("")
    var inText by mutableStateOf(false)
    var options by mutableStateOf(SearchOptions())
}
