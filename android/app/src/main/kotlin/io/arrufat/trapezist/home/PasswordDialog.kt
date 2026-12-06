package io.arrufat.trapezist.home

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
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.R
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
        icon = { Icon(painterResource(R.drawable.ic_lock), contentDescription = null) },
        title = { Text(stringResource(R.string.password_title)) },
        text = {
            Column {
                Text(stringResource(R.string.password_prompt, pending.name))
                OutlinedSecureTextField(
                    state = password,
                    label = { Text(stringResource(R.string.password)) },
                    enabled = !pending.checking,
                    isError = pending.wrong,
                    supportingText = if (pending.wrong) {
                        { Text(stringResource(R.string.wrong_password)) }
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
                        IconButton(onClick = { visible = !visible }, shapes = IconButtonDefaults.shapes()) {
                            Icon(
                                painterResource(if (visible) R.drawable.ic_visibility_off else R.drawable.ic_visibility),
                                contentDescription = stringResource(if (visible) R.string.hide_password else R.string.show_password),
                            )
                        }
                    },
                    modifier = Modifier.fillMaxWidth().padding(top = 16.dp).focusRequester(focus),
                )
            }
        },
        confirmButton = {
            Button(onClick = submit, enabled = password.text.isNotEmpty() && !pending.checking, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(R.string.open))
            }
        },
        dismissButton = {
            TextButton(onClick = onCancel, shapes = ButtonDefaults.shapes()) {
                Text(stringResource(android.R.string.cancel))
            }
        },
        textContentColor = MaterialTheme.colorScheme.onSurfaceVariant,
    )
}
