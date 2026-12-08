package io.arrufat.trapezist.home

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LargeFlexibleTopAppBar
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import io.arrufat.trapezist.canKeepScreenOn
import io.arrufat.trapezist.data.Flow
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.fullScreenDialog
import io.arrufat.trapezist.reader.BookFonts
import io.arrufat.trapezist.reader.Choice
import io.arrufat.trapezist.reader.ConnectedChoices
import io.arrufat.trapezist.reader.Flows
import io.arrufat.trapezist.reader.Section
import io.arrufat.trapezist.reader.SwitchRow
import io.arrufat.trapezist.reader.TextSize
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Dark pages follow the system's theme unless chosen */
private val Themes = listOf(
    Choice<Boolean?>(null, Res.string.theme_system),
    Choice<Boolean?>(false, Res.string.theme_light),
    Choice<Boolean?>(true, Res.string.theme_dark),
)

/** Books turn page by page on phones unless chosen */
private val BookFlows = listOf(
    Choice<Flow?>(null, Res.string.flow_automatic, Res.string.flow_automatic_detail),
    Choice<Flow?>(Flow.Continuous, Res.string.flow_continuous),
    Choice<Flow?>(Flow.Paged, Res.string.flow_paged),
)

/**
 * What every document opens with, rather than the one being read: dark pages, how pages scroll,
 * how books are laid out, and who annotations are by
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun Preferences(settings: Settings, onSettings: ((Settings) -> Settings) -> Unit, onDismiss: () -> Unit) {
    Dialog(onDismissRequest = onDismiss, properties = fullScreenDialog()) {
        val bar = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()
        Scaffold(
            modifier = Modifier.fillMaxSize().nestedScroll(bar.nestedScrollConnection),
            containerColor = MaterialTheme.colorScheme.surface,
            topBar = {
                LargeFlexibleTopAppBar(
                    title = { Text(stringResource(Res.string.preferences)) },
                    navigationIcon = {
                        IconButton(onClick = onDismiss, shapes = IconButtonDefaults.shapes()) {
                            Icon(painterResource(Res.drawable.ic_arrow_back), contentDescription = stringResource(Res.string.back))
                        }
                    },
                    scrollBehavior = bar,
                    colors = TopAppBarDefaults.topAppBarColors(
                        containerColor = MaterialTheme.colorScheme.surface,
                        scrolledContainerColor = MaterialTheme.colorScheme.surfaceContainer,
                    ),
                )
            },
        ) { padding ->
            Column(
                Modifier
                    .padding(padding)
                    .fillMaxSize()
                    .verticalScroll(rememberScrollState())
                    .windowInsetsPadding(WindowInsets.navigationBars),
                horizontalAlignment = Alignment.CenterHorizontally,
            ) {
                Column(
                    Modifier
                        .widthIn(max = 600.dp)
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp),
                    verticalArrangement = Arrangement.spacedBy(16.dp),
                ) {
                    Heading(Res.string.reading)
                    Section(Res.string.dark_pages) {
                        ConnectedChoices(Themes, settings.dark) { dark -> onSettings { it.copy(dark = dark) } }
                    }
                    Section(Res.string.pdfs_scroll) {
                        ConnectedChoices(Flows, settings.pdfFlow) { flow -> onSettings { it.copy(pdfFlow = flow) } }
                    }
                    Section(Res.string.books_scroll) {
                        ConnectedChoices(BookFlows, settings.bookFlow) { flow -> onSettings { it.copy(bookFlow = flow) } }
                    }
                    if (canKeepScreenOn) {
                        SwitchRow(Res.string.keep_screen_on, Res.string.keep_screen_on_detail, settings.keepScreenOn) { on ->
                            onSettings { it.copy(keepScreenOn = on) }
                        }
                    }

                    HorizontalDivider()
                    Heading(Res.string.books)
                    Text(
                        stringResource(Res.string.book_defaults),
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                    TextSize(settings.textSize) { size -> onSettings { it.copy(textSize = size) } }
                    Section(Res.string.typeface) {
                        ConnectedChoices(BookFonts, settings.bookFont) { font -> onSettings { it.copy(bookFont = font) } }
                    }
                    SwitchRow(Res.string.publisher_styles, Res.string.publisher_styles_detail, settings.publisherStyles) { on ->
                        onSettings { it.copy(publisherStyles = on) }
                    }

                    HorizontalDivider()
                    Heading(Res.string.annotations_heading)
                    Author(settings.author) { name -> onSettings { it.copy(author = name) } }
                }
            }
        }
    }
}

@Composable
private fun Heading(title: org.jetbrains.compose.resources.StringResource) {
    Text(stringResource(title), style = MaterialTheme.typography.titleMedium, color = MaterialTheme.colorScheme.primary)
}

/** Kept as typed, saved as it goes */
@Composable
private fun Author(author: String, onAuthor: (String) -> Unit) {
    var typed by remember { mutableStateOf(author) }
    OutlinedTextField(
        value = typed,
        onValueChange = {
            typed = it
            onAuthor(it)
        },
        label = { Text(stringResource(Res.string.author)) },
        supportingText = { Text(stringResource(Res.string.author_detail)) },
        singleLine = true,
        keyboardOptions = KeyboardOptions(capitalization = KeyboardCapitalization.Words, imeAction = ImeAction.Done),
        modifier = Modifier.fillMaxWidth(),
    )
}
