package io.arrufat.trapezist.reader

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.LocalPlatform
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

private data class ShortcutGroup(
    val title: StringResource,
    val items: List<Pair<StringResource, String>>,
)

private val ShortcutGroups = listOf(
    ShortcutGroup(
        Res.string.shortcuts_nav,
        listOf(
            Res.string.shortcut_scroll to "↑ / ↓ / J / K",
            Res.string.shortcut_page_turn to "PgUp / PgDn / N / P",
            Res.string.shortcut_first_last to "Home / End / g / G",
            Res.string.shortcut_go_to to "Ctrl+L",
            Res.string.shortcut_history to "Alt+← / Alt+→  ([ / ])",
        ),
    ),
    ShortcutGroup(
        Res.string.shortcuts_view,
        listOf(
            Res.string.shortcut_zoom to "Ctrl++ / Ctrl+-",
            Res.string.shortcut_actual_size to "Ctrl+0 / 0",
            Res.string.shortcut_rotate to "R / Shift+R",
            Res.string.shortcut_links to "Shift+L",
            Res.string.sidebar to "Ctrl+B",
            Res.string.shortcut_chrome to "Ctrl+H",
            Res.string.shortcut_fullscreen to "F11",
        ),
    ),
    ShortcutGroup(
        Res.string.shortcuts_search,
        listOf(
            Res.string.shortcut_find to "Ctrl+F / /",
            Res.string.shortcut_find_next to "Ctrl+G / F3",
        ),
    ),
    ShortcutGroup(
        Res.string.shortcuts_annotate,
        listOf(
            Res.string.shortcut_toggle_annotate to "Ctrl+Shift+A",
            Res.string.shortcut_undo_redo to "Ctrl+Z / Ctrl+Y",
            Res.string.shortcut_clipboard to "Ctrl+C / X / V",
            Res.string.shortcut_text_style to "Ctrl+B / I / U / Shift+X",
            Res.string.shortcut_delete_annot to "Delete",
        ),
    ),
    ShortcutGroup(
        Res.string.shortcuts_document,
        listOf(
            Res.string.shortcut_open to "Ctrl+O",
            Res.string.shortcut_save to "Ctrl+S",
            Res.string.shortcut_organize to "Ctrl+Shift+O",
            Res.string.shortcut_close to "Ctrl+W",
            Res.string.shortcut_dismiss to "Esc",
            Res.string.shortcut_help to "Ctrl+?",
        ),
    ),
)

/** Categorized keyboard shortcuts matching `Keys.kt`. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun ShortcutsDialog(onDismiss: () -> Unit) {
    AlertDialog(
        onDismissRequest = onDismiss,
        icon = { Icon(painterResource(Res.drawable.ic_keyboard), contentDescription = null) },
        title = { Text(stringResource(Res.string.keyboard_shortcuts)) },
        text = {
            Column(
                Modifier
                    .fillMaxWidth()
                    .heightIn(max = 420.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                ShortcutGroups.forEachIndexed { index, group ->
                    if (index > 0) HorizontalDivider()
                    Text(
                        stringResource(group.title),
                        style = MaterialTheme.typography.titleSmall,
                        color = MaterialTheme.colorScheme.primary,
                    )
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        for ((label, keys) in group.items) {
                            Row(
                                Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                            ) {
                                Text(
                                    stringResource(label),
                                    style = MaterialTheme.typography.bodyMedium,
                                    modifier = Modifier.weight(1f),
                                )
                                Surface(
                                    shape = MaterialTheme.shapes.small,
                                    color = MaterialTheme.colorScheme.surfaceContainerHighest,
                                ) {
                                    Text(
                                        keys,
                                        style = MaterialTheme.typography.labelMedium,
                                        fontFamily = FontFamily.Monospace,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                                        modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp),
                                    )
                                }
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.close))
            }
        },
    )
}

/** App identity, version from `platform.documents.appVersion`, AGPL-3.0 license, and MuPDF attribution. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun AboutDialog(onDismiss: () -> Unit) {
    val version = LocalPlatform.current.documents.appVersion
    val colors = MaterialTheme.colorScheme
    AlertDialog(
        onDismissRequest = onDismiss,
        title = null,
        text = {
            Column(
                Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Box(
                    Modifier
                        .size(80.dp)
                        .clip(MaterialShapes.Cookie9Sided.toShape())
                        .background(colors.primaryContainer),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        painterResource(Res.drawable.ic_launcher_monochrome),
                        contentDescription = null,
                        modifier = Modifier.size(64.dp),
                        tint = colors.onPrimaryContainer,
                    )
                }
                Spacer(Modifier.height(4.dp))
                Text(stringResource(Res.string.app_name), style = MaterialTheme.typography.headlineSmall)
                Surface(
                    shape = MaterialTheme.shapes.small,
                    color = colors.secondaryContainer,
                ) {
                    Text(
                        stringResource(Res.string.about_version, version),
                        style = MaterialTheme.typography.labelMedium,
                        color = colors.onSecondaryContainer,
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                    )
                }
                Text(
                    stringResource(Res.string.about_description),
                    style = MaterialTheme.typography.bodyMedium,
                    color = colors.onSurfaceVariant,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.padding(top = 4.dp),
                )
                HorizontalDivider(Modifier.padding(vertical = 8.dp))
                AboutRow(stringResource(Res.string.about_license_label), stringResource(Res.string.about_license_value))
                AboutRow(stringResource(Res.string.about_engine_label), stringResource(Res.string.about_engine_value))
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.close))
            }
        },
    )
}

@Composable
private fun AboutRow(label: String, value: String) {
    Column(Modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(label, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        Text(value, style = MaterialTheme.typography.bodyMedium)
    }
}
