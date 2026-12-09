package io.arrufat.trapezist.home

import io.arrufat.trapezist.documentBounds
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.Lru
import io.arrufat.trapezist.resources.*
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.grid.rememberLazyGridState
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LargeFlexibleTopAppBar
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SmallExtendedFloatingActionButton
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.layout.ContentScale
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Viewing
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.ToggleButton
import androidx.compose.runtime.Stable
import io.arrufat.trapezist.core.SearchOptions
import kotlinx.coroutines.delay
import org.jetbrains.compose.resources.pluralStringResource
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Surface
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.backhandler.BackHandler
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import io.arrufat.trapezist.data.HomeSort
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.rememberWindowLayout
import io.arrufat.trapezist.data.Recent
import io.arrufat.trapezist.reader.connectedChoiceShapes

/**
 * The recent documents as covers, newest first or by name, each with how far it's been read, and
 * found by name or by the text they hold; [failure], if any, in a snackbar. The preferences are in
 * its menu.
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
    val atTop by remember { derivedStateOf { !grid.canScrollBackward } }
    val snackbar = remember { SnackbarHostState() }
    // Kept while a document found is read, to come back to
    var searching by search::searching
    var query by search::query
    var inText by search::inText
    var options by search::options
    val flags = options.flags
    val textQuery = query.trim().takeIf { searching && inText && it.isNotEmpty() }
    var preferences by rememberSaveable { mutableStateOf(false) }
    if (failure != null) {
        val message = stringResource(failure.message)
        LaunchedEffect(failure) {
            snackbar.showSnackbar(listOfNotNull(message, failure.detail).joinToString("\n"))
            onDismissFailure()
        }
    }
    val sorted = remember(recents, settings.homeSort) {
        when (settings.homeSort) {
            HomeSort.Recent -> recents
            HomeSort.Name -> recents.sortedWith(compareBy(String.CASE_INSENSITIVE_ORDER) { it.name })
        }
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
    BackHandler(enabled = searching, onBack = closeSearch)
    val title: @Composable () -> Unit = { Text(stringResource(Res.string.app_name)) }
    val subtitle: @Composable () -> Unit = { Text(stringResource(Res.string.recent)) }
    val actions: @Composable RowScope.() -> Unit = {
        IconButton(onClick = { searching = true }, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_search), contentDescription = stringResource(Res.string.search_recents))
        }
        HomeMenu(settings.homeSort, onSort = { sort -> onSettings { it.copy(homeSort = sort) } }, onPreferences = { preferences = true })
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
        if (shown.isEmpty() && !(textQuery != null && fullText.running)) {
            Box(Modifier.fillMaxSize().padding(padding), contentAlignment = Alignment.Center) {
                Text(
                    stringResource(if (textQuery != null) Res.string.no_recent_holds else Res.string.no_matches_recent),
                    style = MaterialTheme.typography.bodyLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
        LazyVerticalGrid(
            state = grid,
            columns = GridCells.Adaptive(if (short) 120.dp else 160.dp),
            contentPadding = PaddingValues(
                start = 16.dp,
                end = 16.dp,
                top = padding.calculateTopPadding() + 8.dp,
                // Clear of the button
                bottom = padding.calculateBottomPadding() + 88.dp,
            ),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
            modifier = Modifier.fillMaxSize(),
        ) {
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
    if (preferences) Preferences(settings, onSettings, onDismiss = { preferences = false })
}

/** How the recents are sorted, and the preferences */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun HomeMenu(sort: HomeSort, onSort: (HomeSort) -> Unit, onPreferences: () -> Unit) {
    var menu by remember { mutableStateOf(false) }
    Box {
        IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more_options))
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            Text(
                stringResource(Res.string.sort_by),
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
            )
            for ((value, label) in listOf(HomeSort.Recent to Res.string.sort_recent, HomeSort.Name to Res.string.sort_name)) {
                DropdownMenuItem(
                    text = { Text(stringResource(label)) },
                    leadingIcon = { RadioButton(selected = sort == value, onClick = null) },
                    onClick = {
                        menu = false
                        onSort(value)
                    },
                )
            }
            HorizontalDivider()
            DropdownMenuItem(
                text = { Text(stringResource(Res.string.preferences)) },
                leadingIcon = { Icon(painterResource(Res.drawable.ic_tune), contentDescription = null) },
                onClick = {
                    menu = false
                    onPreferences()
                },
            )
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
                IconButton(onClick = onClose, shapes = IconButtonDefaults.shapes(), modifier = Modifier.padding(start = 4.dp)) {
                    Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = stringResource(Res.string.close_search))
                }
                TextField(
                    value = query,
                    onValueChange = onQuery,
                    placeholder = { Text(stringResource(if (inText) Res.string.search_recent_text else Res.string.search_recents)) },
                    singleLine = true,
                    colors = TextFieldDefaults.colors(
                        focusedContainerColor = Color.Transparent,
                        unfocusedContainerColor = Color.Transparent,
                        focusedIndicatorColor = Color.Transparent,
                        unfocusedIndicatorColor = Color.Transparent,
                    ),
                    modifier = Modifier.weight(1f).focusRequester(focus),
                )
                if (inText) SearchOptionsMenu(options, onOptions)
            }
            Row(
                Modifier.fillMaxWidth().padding(start = 16.dp, end = 16.dp, bottom = 12.dp),
                horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween),
            ) {
                listOf(false to Res.string.by_name, true to Res.string.by_text).forEachIndexed { index, (value, label) ->
                    ToggleButton(
                        checked = inText == value,
                        onCheckedChange = { onInText(value) },
                        shapes = connectedChoiceShapes(index, 1),
                        modifier = Modifier.weight(1f),
                    ) { Text(stringResource(label)) }
                }
            }
            if (status != null) FullTextStatus(status)
        }
    }
}

/** Matching case, whole words, and ignoring accents, as in a document */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun SearchOptionsMenu(options: SearchOptions, onOptions: (SearchOptions) -> Unit) {
    var menu by remember { mutableStateOf(false) }
    Box(Modifier.padding(end = 4.dp)) {
        IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
            Icon(painterResource(Res.drawable.ic_tune), contentDescription = stringResource(Res.string.search_options))
        }
        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
            for ((label, checked, change) in listOf(
                Triple(Res.string.match_case, options.matchCase) { it: Boolean -> options.copy(matchCase = it) },
                Triple(Res.string.whole_words, options.wholeWords) { it: Boolean -> options.copy(wholeWords = it) },
                Triple(Res.string.ignore_accents, options.ignoreAccents) { it: Boolean -> options.copy(ignoreAccents = it) },
            )) {
                DropdownMenuItem(
                    text = { Text(stringResource(label)) },
                    trailingIcon = { Checkbox(checked = checked, onCheckedChange = null) },
                    onClick = { onOptions(change(!checked)) },
                )
            }
        }
    }
}

/** Searching which of how many, with its progress; else those that couldn't be searched */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun FullTextStatus(fullText: FullText) {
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
                        IconButton(onClick = { menu = true }, shapes = IconButtonDefaults.shapes()) {
                            Icon(painterResource(Res.drawable.ic_more_vert), contentDescription = stringResource(Res.string.more))
                        }
                        DropdownMenu(expanded = menu, onDismissRequest = { menu = false }) {
                            DropdownMenuItem(
                                text = { Text(stringResource(Res.string.remove_recent)) },
                                onClick = {
                                    menu = false
                                    onForget()
                                },
                            )
                        }
                    }
                }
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
                modifier = Modifier.size(48.dp),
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
