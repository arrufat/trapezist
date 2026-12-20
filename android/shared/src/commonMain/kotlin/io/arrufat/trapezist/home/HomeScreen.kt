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
import androidx.compose.material3.Card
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
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.TopAppBar
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.TooltipPosition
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
import androidx.navigationevent.NavigationEventInfo
import androidx.navigationevent.compose.NavigationBackHandler
import androidx.navigationevent.compose.rememberNavigationEventState
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Lru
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
import io.arrufat.trapezist.reader.Choice
import io.arrufat.trapezist.reader.ConnectedChoices
import io.arrufat.trapezist.reader.SearchOptionsPopup
import io.arrufat.trapezist.reader.ShortcutsDialog
import io.arrufat.trapezist.rememberWindowLayout
import io.arrufat.trapezist.resources.*
import kotlinx.coroutines.delay
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.pluralStringResource
import org.jetbrains.compose.resources.stringResource

/** Searching the recents' names or their text */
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

fun isBookRecent(recent: Recent): Boolean = extensionOf(recent) in BookExtensions

fun isPdfRecent(recent: Recent): Boolean {
    val ext = extensionOf(recent)
    return ext == "pdf" || ext == null
}

fun isInProgressRecent(recent: Recent): Boolean =
    recent.pageCount > 1 &&
        (recent.position.page > 0 || recent.position.offset > 0f) &&
        recent.position.page < recent.pageCount - 1

/** Pure helper filtering [recents] by [filter] and sorting according to [sort]. */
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

/**
 * The recent documents as covers or list rows, filtered by category, sorted newest first or by
 * name (A–Z / Z–A), each with reading progress, and searchable by name or full text; [failure],
 * if any, in a snackbar.
 */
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
    /** Opens a document holding the text looked for, at the first page with it */
    onPickFound: (Recent, String, SearchOptions, Int) -> Unit,
) {
    // A phone on its side has no height to spare for a large title, nor for tall covers
    val short = rememberWindowLayout().isCompactHeight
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
    // Kept while a document found is read, to come back to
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
    // Worked out again only as what it reads changes, not on each document the search goes through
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
    // Typing pauses before each search, in the order shown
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
        Tooltip(Res.string.search_recents, TooltipPosition.Below) {
            IconButton(onClick = { searching = true }, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_search), contentDescription = stringResource(Res.string.search_recents))
            }
        }
        val layoutDesc = if (settings.homeLayout == HomeLayout.Covers) Res.string.home_layout_list else Res.string.home_layout_covers
        Tooltip(layoutDesc, TooltipPosition.Below) {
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
            layout = settings.homeLayout,
            coverSize = settings.coverSize,
            sort = settings.homeSort,
            onLayout = { layout -> onSettings { it.copy(homeLayout = layout) } },
            onCoverSize = { size -> onSettings { it.copy(coverSize = size) } },
            onSort = { sort -> onSettings { it.copy(homeSort = sort) } },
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
        val cellMinWidth = when (settings.coverSize) {
            CoverSize.Small -> if (short) 104.dp else 120.dp
            CoverSize.Medium -> if (short) 128.dp else 160.dp
            CoverSize.Large -> if (short) 168.dp else 216.dp
        }
        when (settings.homeLayout) {
            HomeLayout.Covers -> {
                LazyVerticalGrid(
                    state = grid,
                    columns = GridCells.Adaptive(cellMinWidth),
                    contentPadding = PaddingValues(
                        start = 16.dp,
                        end = 16.dp,
                        top = padding.calculateTopPadding() + 4.dp,
                        // Clear of the button
                        bottom = padding.calculateBottomPadding() + 88.dp,
                    ),
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                    modifier = Modifier.fillMaxSize(),
                ) {
                    item(key = "filters", span = { GridItemSpan(maxLineSpan) }) {
                        HomeFilterRow(
                            selected = settings.homeFilter,
                            onSelect = { filter -> onSettings { it.copy(homeFilter = filter) } },
                        )
                    }
                    if (shown.isEmpty() && !(textQuery != null && fullText.running)) {
                        item(key = "empty", span = { GridItemSpan(maxLineSpan) }) {
                            Box(
                                Modifier.fillMaxWidth().padding(vertical = 64.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    stringResource(emptyMessage),
                                    style = MaterialTheme.typography.bodyLarge,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        }
                    } else {
                        items(shown, key = { it.uri }) { recent ->
                            val found = if (textQuery != null) fullText.found[recent.uri] else null
                            RecentCard(
                                recent,
                                found,
                                onClick = {
                                    if (found != null && textQuery != null) onPickFound(recent, textQuery, options, found.firstPage) else onPick(recent)
                                },
                                onForget = { onForget(recent) },
                                Modifier.animateItem(),
                            )
                        }
                    }
                }
            }
            HomeLayout.List -> {
                LazyColumn(
                    state = list,
                    contentPadding = PaddingValues(
                        start = 16.dp,
                        end = 16.dp,
                        top = padding.calculateTopPadding() + 4.dp,
                        bottom = padding.calculateBottomPadding() + 88.dp,
                    ),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                    modifier = Modifier.fillMaxSize(),
                ) {
                    item(key = "filters") {
                        HomeFilterRow(
                            selected = settings.homeFilter,
                            onSelect = { filter -> onSettings { it.copy(homeFilter = filter) } },
                        )
                    }
                    if (shown.isEmpty() && !(textQuery != null && fullText.running)) {
                        item(key = "empty") {
                            Box(
                                Modifier.fillMaxWidth().padding(vertical = 64.dp),
                                contentAlignment = Alignment.Center,
                            ) {
                                Text(
                                    stringResource(emptyMessage),
                                    style = MaterialTheme.typography.bodyLarge,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        }
                    } else {
                        items(shown, key = { it.uri }) { recent ->
                            val found = if (textQuery != null) fullText.found[recent.uri] else null
                            RecentListRow(
                                recent,
                                found,
                                onClick = {
                                    if (found != null && textQuery != null) onPickFound(recent, textQuery, options, found.firstPage) else onPick(recent)
                                },
                                onForget = { onForget(recent) },
                                Modifier.animateItem(),
                            )
                        }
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
private fun HomeFilterRow(selected: HomeFilter, onSelect: (HomeFilter) -> Unit) {
    Row(
        Modifier
            .fillMaxWidth()
            .horizontalScroll(rememberScrollState())
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp),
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
    }
}

/** Material 3 Expressive grouped Home menu: Layout, Cover Size, Sort, Preferences, Shortcuts & About. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun HomeMenu(
    layout: HomeLayout,
    coverSize: CoverSize,
    sort: HomeSort,
    onLayout: (HomeLayout) -> Unit,
    onCoverSize: (CoverSize) -> Unit,
    onSort: (HomeSort) -> Unit,
    onPreferences: () -> Unit,
    onShortcuts: () -> Unit,
    onAbout: () -> Unit,
) {
    var menu by remember { mutableStateOf(false) }
    val showCoverSizes = layout == HomeLayout.Covers
    val groupCount = if (showCoverSizes) 4 else 3
    var g = 0

    Box {
        Tooltip(Res.string.more_options, TooltipPosition.Below, enabled = !menu) {
            IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more_options))
            }
        }
        DropdownMenuPopup(expanded = menu, onDismissRequest = { menu = false }) {
            // Group 0: Layout (Covers / List)
            DropdownMenuGroup(shapes = MenuDefaults.groupShape(g++, groupCount)) {
                val layouts = listOf(
                    Triple(HomeLayout.Covers, Res.string.home_layout_covers, Res.drawable.ic_grid_view),
                    Triple(HomeLayout.List, Res.string.home_layout_list, Res.drawable.ic_list),
                )
                layouts.forEachIndexed { index, (value, label, icon) ->
                    SelectableDropdownMenuItem(
                        selected = layout == value,
                        onClick = {
                            menu = false
                            onLayout(value)
                        },
                        text = { Text(stringResource(label)) },
                        shapes = MenuDefaults.itemShape(index, layouts.size),
                        leadingIcon = { Icon(painterResource(icon), contentDescription = null) },
                        selectedLeadingIcon = { Icon(painterResource(Res.drawable.ic_check), contentDescription = null) },
                    )
                }
            }
            // Group 1 (optional): Cover size
            if (showCoverSizes) {
                Spacer(Modifier.height(MenuDefaults.GroupSpacing))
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
            }
            // Next group: Sort (Recent, Name A–Z, Name Z–A)
            Spacer(Modifier.height(MenuDefaults.GroupSpacing))
            DropdownMenuGroup(shapes = MenuDefaults.groupShape(g++, groupCount)) {
                val sorts = listOf(
                    HomeSort.Recent to Res.string.sort_recent,
                    HomeSort.Name to Res.string.sort_name_asc,
                    HomeSort.NameDesc to Res.string.sort_name_desc,
                )
                sorts.forEachIndexed { index, (value, label) ->
                    SelectableDropdownMenuItem(
                        selected = sort == value,
                        onClick = {
                            menu = false
                            onSort(value)
                        },
                        text = { Text(stringResource(label)) },
                        shapes = MenuDefaults.itemShape(index, sorts.size),
                        selectedLeadingIcon = { Icon(painterResource(Res.drawable.ic_check), contentDescription = null) },
                    )
                }
            }
            // Final group: App actions (Preferences, Shortcuts, About)
            Spacer(Modifier.height(MenuDefaults.GroupSpacing))
            DropdownMenuGroup(shapes = MenuDefaults.groupShape(g, groupCount)) {
                DropdownMenuItem(
                    onClick = {
                        menu = false
                        onPreferences()
                    },
                    text = { Text(stringResource(Res.string.preferences)) },
                    leadingIcon = { Icon(painterResource(Res.drawable.ic_tune), contentDescription = null) },
                    shape = MenuDefaults.itemShape(0, 3).shape,
                )
                DropdownMenuItem(
                    onClick = {
                        menu = false
                        onShortcuts()
                    },
                    text = { Text(stringResource(Res.string.keyboard_shortcuts)) },
                    leadingIcon = { Icon(painterResource(Res.drawable.ic_keyboard), contentDescription = null) },
                    shape = MenuDefaults.itemShape(1, 3).shape,
                )
                DropdownMenuItem(
                    onClick = {
                        menu = false
                        onAbout()
                    },
                    text = { Text(stringResource(Res.string.about_trapezist)) },
                    leadingIcon = { Icon(painterResource(Res.drawable.ic_info), contentDescription = null) },
                    shape = MenuDefaults.itemShape(2, 3).shape,
                )
            }
        }
    }
}

/**
 * In the top bar's place: the name or text being looked for, and a way out; where the search of the
 * text has got to, from [status]
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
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
    // Not over the results come back to
    LaunchedEffect(Unit) { if (query.isEmpty()) focus.requestFocus() }
    Surface(color = MaterialTheme.colorScheme.surfaceContainer, modifier = Modifier.fillMaxWidth()) {
        Column(Modifier.statusBarsPadding()) {
            Row(
                Modifier.fillMaxWidth().heightIn(min = 64.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Tooltip(Res.string.close_search, TooltipPosition.Below) {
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
                    colors = TextFieldDefaults.colors(
                        focusedContainerColor = Color.Transparent,
                        unfocusedContainerColor = Color.Transparent,
                        errorContainerColor = Color.Transparent,
                        focusedIndicatorColor = Color.Transparent,
                        unfocusedIndicatorColor = Color.Transparent,
                        errorIndicatorColor = Color.Transparent,
                    ),
                    modifier = Modifier.weight(1f).focusRequester(focus),
                )
                if (inText) SearchOptionsMenu(options, onOptions)
            }
            Box(Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp)) {
                ConnectedChoices(SearchIn, inText, onInText)
            }
            if (status != null) FullTextStatus(status)
        }
    }
}

/** Matching case, whole words, ignoring accents, and regular expression, as in a document */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SearchOptionsMenu(options: SearchOptions, onOptions: (SearchOptions) -> Unit) {
    var menu by remember { mutableStateOf(false) }
    Box(Modifier.padding(end = 4.dp)) {
        Tooltip(Res.string.search_options, TooltipPosition.Below, enabled = !menu) {
            IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                Icon(painterResource(Res.drawable.ic_tune), contentDescription = stringResource(Res.string.search_options))
            }
        }
        SearchOptionsPopup(
            expanded = menu,
            options = options,
            onOptions = onOptions,
            onDismiss = { menu = false },
        )
    }
}

/** Searching which of how many, with its progress; else invalid regex or those that couldn't be searched */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun FullTextStatus(fullText: FullText) {
    if (fullText.invalidRegex) {
        Row(
            Modifier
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
            )
        }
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
            // Wavy: work going on
            LinearWavyProgressIndicator(
                progress = { fullText.searched.toFloat() / fullText.total },
                modifier = Modifier.fillMaxWidth().padding(top = 8.dp),
            )
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun RecentOverflowMenu(expanded: Boolean, onDismiss: () -> Unit, onForget: () -> Unit) {
    DropdownMenuPopup(expanded = expanded, onDismissRequest = onDismiss) {
        DropdownMenuGroup(shapes = MenuDefaults.groupShape(0, 1)) {
            DropdownMenuItem(
                onClick = {
                    onDismiss()
                    onForget()
                },
                text = { Text(stringResource(Res.string.remove_recent)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_delete), contentDescription = null) },
                shape = MenuDefaults.itemShape(0, 1).shape,
            )
        }
    }
}

@OptIn(ExperimentalFoundationApi::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun RecentCard(recent: Recent, found: Found?, onClick: () -> Unit, onForget: () -> Unit, modifier: Modifier = Modifier) {
    var menu by remember { mutableStateOf(false) }
    Card(
        // Grows into the document as it opens, and the document shrinks back into it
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
                // Flat: a place in the document, not work going on
                LinearProgressIndicator(
                    progress = { recent.progress },
                    drawStopIndicator = {},
                    modifier = Modifier.fillMaxWidth().padding(top = 12.dp, end = 12.dp),
                )
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text(
                        if (found != null) {
                            pluralStringResource(Res.plurals.results_count, found.count, found.count)
                        } else {
                            stringResource(Res.string.page_of_count, recent.position.page + 1, recent.pageCount)
                        },
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.weight(1f),
                    )
                    Box {
                        Tooltip(Res.string.more, enabled = !menu) {
                            IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                                Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more))
                            }
                        }
                        RecentOverflowMenu(expanded = menu, onDismiss = { menu = false }, onForget = onForget)
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class, ExperimentalMaterial3ExpressiveApi::class)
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
                Text(
                    if (found != null) {
                        pluralStringResource(Res.plurals.results_count, found.count, found.count)
                    } else {
                        stringResource(Res.string.page_of_count, recent.position.page + 1, recent.pageCount)
                    },
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Box {
                Tooltip(Res.string.more, enabled = !menu) {
                    IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                        Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more))
                    }
                }
                RecentOverflowMenu(expanded = menu, onDismiss = { menu = false }, onForget = onForget)
            }
        }
    }
}

private val coverCache = Lru<String, ImageBitmap>(60)

/** The first page as last saved; an icon until drawn */
@Composable
private fun Cover(recent: Recent, modifier: Modifier = Modifier) {
    val platform = LocalPlatform.current
    // Drawn again: the one cached is stale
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

/** What Home looks for among the recent documents: by name, or [inText] */
@Stable
class HomeSearch {
    var searching by mutableStateOf(false)
    var query by mutableStateOf("")
    var inText by mutableStateOf(false)

    /** As the reader's */
    var options by mutableStateOf(SearchOptions())
}
