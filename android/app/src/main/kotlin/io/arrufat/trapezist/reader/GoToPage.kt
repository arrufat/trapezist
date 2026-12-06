package io.arrufat.trapezist.reader

import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import io.arrufat.trapezist.R

/**
 * Asks for a page by number, or by label where the document has them, as "iv". A label wins
 * over a number, as it's what the document prints.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun GoToPage(pageCount: Int, labels: List<String?>?, onGo: (Int) -> Unit, onDismiss: () -> Unit) {
    var text by rememberSaveable { mutableStateOf("") }
    var wrong by remember { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    val go = {
        val page = findPage(text.trim(), pageCount, labels)
        if (page == null) wrong = true else onGo(page)
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.go_to_page)) },
        text = {
            OutlinedTextField(
                value = text,
                onValueChange = {
                    text = it
                    wrong = false
                },
                label = { Text(stringResource(if (labels != null) R.string.page_or_label else R.string.page_number)) },
                supportingText = {
                    Text(if (wrong) stringResource(R.string.no_such_page) else stringResource(R.string.page_range, pageCount))
                },
                isError = wrong,
                singleLine = true,
                keyboardOptions = KeyboardOptions(
                    keyboardType = if (labels != null) KeyboardType.Text else KeyboardType.Number,
                    imeAction = ImeAction.Go,
                    autoCorrectEnabled = false,
                ),
                keyboardActions = KeyboardActions(onGo = { go() }),
                modifier = Modifier.focusRequester(focus),
            )
        },
        confirmButton = {
            TextButton(onClick = go, enabled = text.isNotBlank(), shapes = ButtonDefaults.shapes()) {
                Text(stringResource(R.string.go))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(android.R.string.cancel))
            }
        },
    )
}

/** The page labelled [text], ignoring case, else numbered so; null if none */
internal fun findPage(text: String, pageCount: Int, labels: List<String?>?): Int? {
    if (text.isEmpty()) return null
    labels?.indexOfFirst { it.equals(text, ignoreCase = true) }?.takeIf { it >= 0 }?.let { return it }
    return text.toIntOrNull()?.minus(1)?.takeIf { it in 0 until pageCount }
}
