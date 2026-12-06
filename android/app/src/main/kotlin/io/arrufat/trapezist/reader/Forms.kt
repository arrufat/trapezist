package io.arrufat.trapezist.reader

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.MaterialTheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.TextFieldValue
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Document
import kotlin.math.roundToInt

/** A form field a tap fills in or toggles: a text field, a checkbox or a radio button, not read-only */
internal suspend fun fieldAt(document: Document, rows: Rows, list: LazyListState, zoom: ZoomState, at: Offset): Listed? {
    if (!document.isPdf) return null
    val point = pagePointAt(rows, list, zoom, at) ?: return null
    val annot = document.annots(point.page).lastOrNull {
        it.type == Annot.WIDGET && !it.readonly && it.widget in Fillable && it.contains(point.x, point.y)
    } ?: return null
    return Listed(point.page, annot)
}

private val Fillable = setOf(Annot.WIDGET_TEXT, Annot.WIDGET_CHECKBOX, Annot.WIDGET_RADIO)

/** Taller than this, in points, a text field takes lines */
private const val OneLine = 30f

/**
 * Over [field], a text field, where it's laid out: its value to change, then [onDone] with
 * it when the keyboard's done or it loses focus
 */
@Composable
internal fun BoxScope.FieldEditor(field: Listed, placement: Placement, dark: Boolean, onDone: (String) -> Unit) {
    val annot = field.annot
    val density = LocalDensity.current
    var value by rememberSaveable(field.page, annot.id, stateSaver = TextFieldValue.Saver) {
        val text = annot.contents.orEmpty()
        mutableStateOf(TextFieldValue(text, TextRange(text.length)))
    }
    val focus = remember { FocusRequester() }
    var focused by remember { mutableStateOf(false) }
    val height = (annot.y1 - annot.y0) * placement.scale
    val multiline = annot.y1 - annot.y0 > OneLine
    // The field's own size, else most of its height
    val fontPoints = if (annot.fontSize > 0) annot.fontSize else minOf(annot.y1 - annot.y0, OneLine) * 0.65f
    val color = if (dark) Color(0xFFE8E8E4) else Color.Black
    with(density) {
        BasicTextField(
            value = value,
            onValueChange = { value = it },
            singleLine = !multiline,
            textStyle = TextStyle(color = color, fontSize = (fontPoints * placement.scale).toSp()),
            cursorBrush = SolidColor(MaterialTheme.colorScheme.primary),
            keyboardOptions = KeyboardOptions(imeAction = if (multiline) ImeAction.Default else ImeAction.Done),
            keyboardActions = KeyboardActions(onDone = { onDone(value.text) }),
            modifier = Modifier
                .offset { IntOffset(placement.x(annot.x0).roundToInt(), placement.y(annot.y0).roundToInt()) }
                .size(((annot.x1 - annot.x0) * placement.scale).toDp(), height.toDp())
                .background(if (dark) Color(0xFF2A2A30) else Color(0xFFEFF4FF))
                .border(2.dp, MaterialTheme.colorScheme.primary)
                .padding(horizontal = 4.dp)
                .focusRequester(focus)
                .onFocusChanged {
                    if (focused && !it.isFocused) onDone(value.text)
                    focused = it.isFocused
                },
            decorationBox = { text ->
                Box(contentAlignment = if (multiline) Alignment.TopStart else Alignment.CenterStart) { text() }
            },
        )
    }
    LaunchedEffect(Unit) { focus.requestFocus() }
}

/** Scrolls [field] up to the top quarter of the screen if it's well below, where the keyboard won't cover it */
internal suspend fun revealField(list: LazyListState, rows: Rows, zoom: ZoomState, field: Listed) {
    val placement = placementOf(rows, list, zoom, field.page) ?: return
    val top = placement.y(field.annot.y0)
    val target = list.layoutInfo.viewportSize.height / 4f
    if (top > target * 1.5f) list.animateScrollBy(top - target)
}
