package io.arrufat.trapezist.home

import io.arrufat.trapezist.resources.*
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.TextObfuscationMode
import androidx.compose.foundation.text.input.selectAll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedSecureTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import io.arrufat.trapezist.Tooltip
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
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Viewing

/**
 * After a wrong password the field keeps it, selected, so typing replaces it. The password is never
 * saved, not even across configuration changes.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun PasswordDialog(pending: Viewing.NeedsPassword, onSubmit: (String) -> Unit, onCancel: () -> Unit) {
    val password = remember(pending.name) { TextFieldState() }
    var visible by rememberSaveable { mutableStateOf(false) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(pending.wrong) {
        if (pending.wrong) password.edit { selectAll() }
        focus.requestFocus()
    }
    val submit = { if (password.text.isNotEmpty() && !pending.checking) onSubmit(password.text.toString()) }
    AlertDialog(
        onDismissRequest = onCancel,
        icon = { Icon(painterResource(Res.drawable.ic_lock), contentDescription = null) },
        title = { Text(stringResource(Res.string.password_title)) },
        text = {
            Column {
                Text(stringResource(Res.string.password_prompt, pending.name))
                OutlinedSecureTextField(
                    state = password,
                    label = { Text(stringResource(Res.string.password)) },
                    enabled = !pending.checking,
                    isError = pending.wrong,
                    supportingText = if (pending.wrong) {
                        { Text(stringResource(Res.string.wrong_password)) }
                    } else {
                        null
                    },
                    textObfuscationMode = if (visible) TextObfuscationMode.Visible else TextObfuscationMode.Hidden,
                    keyboardOptions = KeyboardOptions(
                        keyboardType = KeyboardType.Password,
                        imeAction = ImeAction.Done,
                        autoCorrectEnabled = false,
                    ),
                    onKeyboardAction = { submit() },
                    trailingIcon = {
                        val desc = if (visible) Res.string.hide_password else Res.string.show_password
                        Tooltip(desc) {
                            IconButton(onClick = { visible = !visible }, shapes = IconButtonDefaults.shapes()) {
                                Icon(
                                    painterResource(if (visible) Res.drawable.ic_visibility_off else Res.drawable.ic_visibility),
                                    contentDescription = stringResource(desc),
                                )
                            }
                        }
                    },
                    modifier = Modifier.fillMaxWidth().padding(top = 16.dp).focusRequester(focus),
                )
            }
        },
        confirmButton = {
            Button(onClick = submit, enabled = password.text.isNotEmpty() && !pending.checking, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.open))
            }
        },
        dismissButton = {
            TextButton(onClick = onCancel, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(Res.string.cancel))
            }
        },
        textContentColor = MaterialTheme.colorScheme.onSurfaceVariant,
    )
}
