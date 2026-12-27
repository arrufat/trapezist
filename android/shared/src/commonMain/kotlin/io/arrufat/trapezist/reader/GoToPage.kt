package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.rememberSliderState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.OutlineItem
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.stringResource

// A label wins over a number, as it's what the document prints
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun GoToPage(
    currentPage: Int,
    pageCount: Int,
    labels: List<String?>?,
    outline: List<OutlineItem>?,
    autoFocusInput: Boolean,
    onGo: (Int) -> Unit,
    onDismiss: () -> Unit,
) {
    val maxPage = (pageCount - 1).coerceAtLeast(0)
    val initialPage = currentPage.coerceIn(0, maxPage)
    var sliderPage by rememberSaveable(currentPage) { mutableIntStateOf(initialPage) }
    var text by rememberSaveable { mutableStateOf("") }
    var wrong by remember { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(autoFocusInput) { if (autoFocusInput) focus.requestFocus() }

    ReaderSheet(
        title = stringResource(Res.string.go_to_page),
        onDismiss = onDismiss,
        modifier = Modifier.imePadding().verticalScroll(rememberScrollState()),
    ) { close ->
        val submit = {
            if (text.isNotBlank()) {
                val page = findPage(text.trim(), pageCount, labels)
                if (page == null) wrong = true else close { onGo(page) }
            } else {
                close { onGo(sliderPage) }
            }
        }
        if (pageCount > 1) {
            val section = outline?.lastOrNull { it.page in 0..sliderPage }?.title?.takeIf { it.isNotBlank() }
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    pageText(sliderPage, labels?.getOrNull(sliderPage), pageCount),
                    style = MaterialTheme.typography.titleMedium,
                    color = MaterialTheme.colorScheme.primary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                if (section != null) {
                    Text(
                        section,
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            val sliderState = rememberSliderState(sliderPage.toFloat(), 0, 0f..maxPage.toFloat())
            LaunchedEffect(sliderPage) {
                val target = sliderPage.toFloat()
                if (sliderState.value != target) sliderState.value = target
            }
            Slider(
                state = sliderState,
                onValueChange = {
                    sliderState.value = it
                    sliderPage = it.roundToInt().coerceIn(0, maxPage)
                    wrong = false
                },
                modifier = Modifier.fillMaxWidth(),
            )
        }
        OutlinedTextField(
            value = text,
            onValueChange = {
                text = it
                wrong = false
            },
            label = { Text(stringResource(if (labels != null) Res.string.page_or_label else Res.string.page_number)) },
            supportingText = {
                Text(if (wrong) stringResource(Res.string.no_such_page) else stringResource(Res.string.page_range, pageCount))
            },
            isError = wrong,
            singleLine = true,
            keyboardOptions = KeyboardOptions(
                keyboardType = if (labels != null) KeyboardType.Text else KeyboardType.Number,
                imeAction = ImeAction.Go,
                autoCorrectEnabled = false,
            ),
            keyboardActions = KeyboardActions(onGo = { submit() }),
            modifier = Modifier.fillMaxWidth().focusRequester(focus),
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Spacer(Modifier.weight(1f))
            DismissButton({ close(onDismiss) })
            Button(
                onClick = submit,
                enabled = text.isNotBlank() || sliderPage != initialPage,
                shapes = ButtonDefaults.shapes(),
            ) {
                Text(stringResource(Res.string.go))
            }
        }
    }
}

private fun findPage(text: String, pageCount: Int, labels: List<String?>?): Int? {
    if (text.isEmpty()) return null
    labels?.indexOfFirst { it.equals(text, ignoreCase = true) }?.takeIf { it >= 0 }?.let { return it }
    return text.toIntOrNull()?.minus(1)?.takeIf { it in 0 until pageCount }
}
