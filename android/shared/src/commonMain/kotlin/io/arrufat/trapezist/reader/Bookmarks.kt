package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.DropdownMenuGroup
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.DropdownMenuPopup
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MenuDefaults
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import io.arrufat.trapezist.core.BookmarkEdit
import io.arrufat.trapezist.resources.*
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.stringResource

/** What a PDF's contents can do to its bookmarks, as the desktop's outline menu */
internal class BookmarkActions(
    /** A bookmark at the line being read, named first */
    val add: () -> Unit,
    /** The edits bookmark index can take */
    val can: suspend (index: Int) -> Set<BookmarkEdit>,
    /** Renaming asks the name first */
    val edit: (index: Int, edit: BookmarkEdit) -> Unit,
    /** Where the last one added or edited went, to keep it in view */
    val last: () -> Int?,
)

/** A bookmark being named: [index] -1 for a new one at [y] points down [page] */
internal class Naming(val index: Int, val title: String, val page: Int = 0, val y: Float = 0f)

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BookmarkNameDialog(naming: Naming, onDone: (String) -> Unit, onDismiss: () -> Unit) {
    var name by rememberSaveable(naming.index, stateSaver = TextFieldValue.Saver) {
        // All of it chosen, to type over
        mutableStateOf(TextFieldValue(naming.title, TextRange(0, naming.title.length)))
    }
    val focus = remember { FocusRequester() }
    val done = { if (name.text.isNotBlank()) onDone(name.text.trim()) }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(if (naming.index < 0) Res.string.add_bookmark else Res.string.rename_bookmark)) },
        text = {
            OutlinedTextField(
                value = name,
                onValueChange = { name = it },
                singleLine = true,
                keyboardActions = androidx.compose.foundation.text.KeyboardActions(onDone = { done() }),
                keyboardOptions = androidx.compose.foundation.text.KeyboardOptions(imeAction = androidx.compose.ui.text.input.ImeAction.Done),
                modifier = Modifier.fillMaxWidth().focusRequester(focus),
            )
        },
        confirmButton = {
            Button(onClick = done, enabled = name.text.isNotBlank(), shapes = ButtonDefaults.shapes()) {
                Text(stringResource(if (naming.index < 0) Res.string.add else Res.string.rename))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) { Text(stringResource(Res.string.cancel)) }
        },
    )
    LaunchedEffect(Unit) { focus.requestFocus() }
}

private val BookmarkGroups: List<List<Pair<BookmarkEdit, StringResource>>> = listOf(
    listOf(BookmarkEdit.Rename to Res.string.rename),
    listOf(
        BookmarkEdit.MoveUp to Res.string.move_up,
        BookmarkEdit.MoveDown to Res.string.move_down,
        BookmarkEdit.Indent to Res.string.indent,
        BookmarkEdit.Outdent to Res.string.outdent,
    ),
    listOf(BookmarkEdit.Remove to Res.string.delete),
)

/** The edits bookmark [index] can take, those it can't greyed */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun BookmarkMenu(index: Int, actions: BookmarkActions, expanded: Boolean, onDismiss: () -> Unit) {
    DropdownMenuPopup(expanded = expanded, onDismissRequest = onDismiss) {
        val possible by produceState(emptySet<BookmarkEdit>(), index, expanded) {
            if (expanded) value = actions.can(index)
        }
        val groupCount = BookmarkGroups.size
        BookmarkGroups.forEachIndexed { groupIndex, group ->
            if (groupIndex > 0) Spacer(Modifier.height(MenuDefaults.GroupSpacing))
            DropdownMenuGroup(shapes = MenuDefaults.groupShape(groupIndex, groupCount)) {
                group.forEachIndexed { itemIndex, (edit, label) ->
                    val enabled = edit in possible
                    val destructive = edit == BookmarkEdit.Remove
                    DropdownMenuItem(
                        onClick = {
                            onDismiss()
                            actions.edit(index, edit)
                        },
                        text = {
                            Text(
                                stringResource(label),
                                color = if (destructive && enabled) {
                                    MaterialTheme.colorScheme.error
                                } else {
                                    androidx.compose.ui.graphics.Color.Unspecified
                                },
                            )
                        },
                        shape = MenuDefaults.itemShape(itemIndex, group.size).shape,
                        enabled = enabled,
                    )
                }
            }
        }
    }
}
