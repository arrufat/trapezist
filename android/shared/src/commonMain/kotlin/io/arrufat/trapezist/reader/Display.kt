package io.arrufat.trapezist.reader

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.rememberSliderState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.arrufat.trapezist.Tooltip
import io.arrufat.trapezist.WindowLayout
import io.arrufat.trapezist.data.BookFont
import io.arrufat.trapezist.data.DefaultTextSize
import io.arrufat.trapezist.data.Fit
import io.arrufat.trapezist.data.Flow
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.Spreads
import io.arrufat.trapezist.data.TextSizes
import io.arrufat.trapezist.resources.*
import kotlin.math.roundToInt
import org.jetbrains.compose.resources.DrawableResource
import org.jetbrains.compose.resources.StringResource
import org.jetbrains.compose.resources.painterResource
import org.jetbrains.compose.resources.stringResource

/** Option in a [ConnectedChoices] segmented button row. */
internal class Choice<T>(val value: T, val label: StringResource, val description: StringResource = label)

private val TabletSpreads = listOf(
    Choice(Spreads.Auto, Res.string.pages_auto_short, Res.string.pages_auto),
    Choice(Spreads.Single, Res.string.pages_single_short, Res.string.pages_single),
    Choice(Spreads.Pairs, Res.string.pages_pairs_short, Res.string.pages_pairs),
)

private val PhoneSpreads = listOf(
    Choice(Spreads.Auto, Res.string.pages_single_short, Res.string.pages_single),
    Choice(Spreads.Pairs, Res.string.pages_pairs_short, Res.string.pages_pairs),
)

internal val Flows = listOf(
    Choice(Flow.Continuous, Res.string.flow_continuous),
    Choice(Flow.Paged, Res.string.flow_paged),
)

private val Fits = listOf(
    Choice(Fit.Width, Res.string.fit_width_short, Res.string.fit_width),
    Choice(Fit.Page, Res.string.fit_page_short, Res.string.fit_page),
)

internal val BookFonts = listOf(
    Choice(BookFont.Original, Res.string.font_original),
    Choice(BookFont.Serif, Res.string.font_serif),
    Choice(BookFont.Sans, Res.string.font_sans),
    Choice(BookFont.Mono, Res.string.font_mono),
)

/** Display options bottom sheet for theme, links, zoom, rotation, layout, and reflowable book styling. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun DisplaySheet(
    settings: Settings,
    dark: Boolean,
    window: WindowLayout,
    dual: Boolean,
    flow: Flow,
    onFlow: (Flow) -> Unit,
    onSettings: ((Settings) -> Settings) -> Unit,
    onBookLayout: (((Settings) -> Settings) -> Unit)?,
    showLinks: Boolean?,
    onShowLinks: (Boolean) -> Unit,
    onRotate: ((Int) -> Unit)?,
    zoom: Float = 1f,
    onResetZoom: (() -> Unit)? = null,
    onDismiss: () -> Unit,
) {
    ReaderSheet(stringResource(Res.string.display_options), onDismiss, Modifier.verticalScroll(rememberScrollState())) { close ->
        SwitchRow(Res.string.dark_pages, checked = dark, icon = Res.drawable.ic_contrast) { on -> onSettings { it.copy(dark = on) } }
        if (showLinks != null) SwitchRow(Res.string.highlight_links, checked = showLinks, icon = Res.drawable.ic_link, onChange = onShowLinks)
        if (onResetZoom != null) ActualSizeRow(zoom, onResetZoom)
        if (onRotate != null) RotateRow(onRotate)

        Section(Res.string.scrolling) {
            ConnectedChoices(Flows, flow, onChoice = onFlow)
        }

        if (window.isMediumWidth) {
            val spreads = if (window.isTablet) TabletSpreads else PhoneSpreads
            val chosen = if (window.isTablet) settings.spreads else settings.spreads.takeIf { it == Spreads.Pairs } ?: Spreads.Auto
            Section(Res.string.page_layout) {
                ConnectedChoices(spreads, chosen) { choice -> onSettings { it.copy(spreads = choice) } }
            }
            if (dual) {
                SwitchRow(Res.string.cover_alone, Res.string.cover_alone_detail, settings.coverAlone) { on -> onSettings { it.copy(coverAlone = on) } }
                SwitchRow(Res.string.right_to_left, Res.string.right_to_left_detail, settings.rightToLeft) { on -> onSettings { it.copy(rightToLeft = on) } }
            }
        }

        if (window.isTablet) {
            Section(Res.string.fit) {
                ConnectedChoices(Fits, settings.fit) { choice -> onSettings { it.copy(fit = choice) } }
            }
        }

        if (onBookLayout != null) {
            HorizontalDivider(Modifier.padding(vertical = 4.dp))
            BookLayout(settings) { change -> close { onBookLayout(change) } }
        }
    }
}

/** Labeled vertical section container. */
@Composable
internal fun Section(title: StringResource, content: @Composable () -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(
            stringResource(title),
            style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        content()
    }
}

/** Full-width toggleable row with optional leading [icon] and secondary [detail] line. */
@Composable
internal fun SwitchRow(
    label: StringResource,
    detail: StringResource? = null,
    checked: Boolean,
    icon: DrawableResource? = null,
    onChange: (Boolean) -> Unit,
) {
    val haptics = LocalHapticFeedback.current
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = 52.dp)
            .clip(MaterialTheme.shapes.large)
            .toggleable(value = checked, role = Role.Switch) {
                haptics.performHapticFeedback(if (it) HapticFeedbackType.ToggleOn else HapticFeedbackType.ToggleOff)
                onChange(it)
            }
            .padding(horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        if (icon != null) Icon(painterResource(icon), contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Column(Modifier.weight(1f)) {
            Text(stringResource(label), style = MaterialTheme.typography.bodyLarge)
            if (detail != null) {
                Text(stringResource(detail), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        Switch(checked = checked, onCheckedChange = null)
    }
}

/** Labeled slider with optional [detail] and right-aligned formatted [valueText]. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun SliderRow(
    label: String,
    detail: String? = null,
    valueText: String,
    value: Float,
    valueRange: ClosedFloatingPointRange<Float>,
    onValueChange: (Float) -> Unit,
    enabled: Boolean = true,
    steps: Int = 0,
) {
    val sliderState = rememberSliderState(value, steps, valueRange)
    LaunchedEffect(value) {
        if (sliderState.value != value) sliderState.value = value
    }
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text(label, style = MaterialTheme.typography.bodyLarge)
                if (detail != null) {
                    Text(detail, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
            Text(valueText, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
        }
        Slider(
            state = sliderState,
            onValueChange = {
                sliderState.value = it
                onValueChange(it)
            },
            enabled = enabled,
        )
    }
}

/** Compact single-row slider showing [size] in points over [FreeTextSizes]. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
internal fun PointSizeSlider(size: Float, onSize: (Float) -> Unit) {
    val clamped = size.coerceIn(FreeTextSizes)
    val sliderState = rememberSliderState(clamped, 0, FreeTextSizes)
    LaunchedEffect(clamped) {
        if (sliderState.value != clamped) sliderState.value = clamped
    }
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Text(
            stringResource(Res.string.points, size.roundToInt()),
            style = MaterialTheme.typography.labelLarge,
            modifier = Modifier.fillMaxWidth(0.18f),
        )
        Slider(
            state = sliderState,
            onValueChange = {
                val rounded = it.roundToInt().toFloat()
                sliderState.value = rounded
                onSize(rounded)
            },
            modifier = Modifier.weight(1f),
        )
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun ActualSizeRow(zoom: Float, onResetZoom: () -> Unit) {
    val percent = (zoom * 100f).roundToInt()
    val isDefault = percent == 100
    Row(
        Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(painterResource(Res.drawable.ic_zoom_reset), contentDescription = null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
        Column(Modifier.weight(1f)) {
            Text(stringResource(Res.string.actual_size), style = MaterialTheme.typography.bodyLarge)
            Text(
                stringResource(Res.string.zoom_percent, percent),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        FilledTonalButton(
            onClick = onResetZoom,
            enabled = !isDefault,
            shapes = ButtonDefaults.shapes(),
        ) {
            Icon(painterResource(Res.drawable.ic_zoom_reset), contentDescription = null, modifier = Modifier.size(18.dp))
            Spacer(Modifier.size(6.dp))
            Text(stringResource(Res.string.zoom_percent, 100))
        }
    }
}

@Composable
private fun RotateRow(onRotate: (Int) -> Unit) {
    val haptics = LocalHapticFeedback.current
    Row(
        Modifier.fillMaxWidth().heightIn(min = 52.dp).padding(horizontal = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Text(stringResource(Res.string.rotate_view), style = MaterialTheme.typography.bodyLarge, modifier = Modifier.weight(1f))
        for ((by, icon, label) in listOf(
            Triple(-90, Res.drawable.ic_rotate_left, Res.string.rotate_left),
            Triple(90, Res.drawable.ic_rotate_right, Res.string.rotate_right),
        )) {
            Tooltip(label) {
                FilledTonalIconButton(onClick = {
                    haptics.performHapticFeedback(HapticFeedbackType.SegmentTick)
                    onRotate(by)
                }) {
                    Icon(painterResource(icon), contentDescription = stringResource(label))
                }
            }
        }
    }
}

/** Connected toggle-button group for arbitrary [items] with custom [label] rendering. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun <T> ConnectedToggleRow(
    items: List<T>,
    chosen: T?,
    onChoice: (T) -> Unit,
    enabled: Boolean = true,
    fillWidth: Boolean = true,
    contentPadding: PaddingValues = PaddingValues(horizontal = 8.dp, vertical = 8.dp),
    hapticTick: Boolean = true,
    description: (@Composable (T) -> String)? = null,
    label: @Composable (T) -> Unit,
) {
    val haptics = LocalHapticFeedback.current
    Row(
        if (fillWidth) Modifier.fillMaxWidth() else Modifier,
        horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween),
    ) {
        items.forEachIndexed { index, item ->
            val desc = description?.invoke(item)
            ToggleButton(
                checked = item == chosen,
                onCheckedChange = { checked ->
                    if (checked && enabled) {
                        if (hapticTick) haptics.performHapticFeedback(HapticFeedbackType.SegmentTick)
                        onChoice(item)
                    }
                },
                enabled = enabled,
                shapes = connectedChoiceShapes(index, items.lastIndex),
                contentPadding = contentPadding,
                modifier = Modifier
                    .then(if (fillWidth) Modifier.weight(1f) else Modifier)
                    .then(if (desc != null) Modifier.semantics { contentDescription = desc } else Modifier),
            ) {
                label(item)
            }
        }
    }
}

/** Full-width connected button group displaying [choices] with localized labels and descriptions. */
@Composable
internal fun <T> ConnectedChoices(
    choices: List<Choice<T>>,
    chosen: T,
    onChoice: (T) -> Unit,
) = ConnectedChoices(choices, chosen, enabled = true, onChoice = onChoice)

/** Full-width connected button group displaying [choices] with an explicit [enabled] toggle. */
@Composable
internal fun <T> ConnectedChoices(
    choices: List<Choice<T>>,
    chosen: T,
    enabled: Boolean,
    onChoice: (T) -> Unit,
) {
    ConnectedToggleRow(
        items = choices,
        chosen = choices.firstOrNull { it.value == chosen },
        onChoice = { onChoice(it.value) },
        enabled = enabled,
        description = { stringResource(it.description) },
    ) { choice ->
        Text(stringResource(choice.label), maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

/** Reflowable book typography controls: text size, typeface, and publisher styles. */
@Composable
internal fun BookLayout(settings: Settings, onChange: ((Settings) -> Settings) -> Unit) {
    TextSize(settings.textSize) { size -> onChange { it.copy(textSize = size) } }
    Section(Res.string.typeface) {
        ConnectedChoices(BookFonts, settings.bookFont) { font -> onChange { it.copy(bookFont = font) } }
    }
    SwitchRow(Res.string.publisher_styles, Res.string.publisher_styles_detail, settings.publisherStyles) { on ->
        onChange { it.copy(publisherStyles = on) }
    }
}

/** Whole-point book text size slider committing via [onSize] on release or reset. */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun TextSize(size: Float, onSize: (Float) -> Unit) {
    val sliderState = rememberSliderState(
        size,
        (TextSizes.endInclusive - TextSizes.start).roundToInt() - 1,
        TextSizes,
    )
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(
                stringResource(Res.string.text_size),
                style = MaterialTheme.typography.labelLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Text(
                stringResource(Res.string.points, sliderState.value.roundToInt()),
                style = MaterialTheme.typography.labelLarge,
                color = MaterialTheme.colorScheme.primary,
                modifier = Modifier.padding(start = 8.dp).weight(1f),
            )
            TextButton(
                onClick = {
                    sliderState.value = DefaultTextSize
                    onSize(DefaultTextSize)
                },
                enabled = sliderState.value != DefaultTextSize,
                shapes = ButtonDefaults.shapes(),
            ) {
                Text(stringResource(Res.string.default_size))
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            Icon(
                painterResource(Res.drawable.ic_text_decrease),
                contentDescription = stringResource(Res.string.smaller),
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            Slider(
                state = sliderState,
                onValueChange = { sliderState.value = it },
                onValueChangeFinished = { onSize(sliderState.value) },
                modifier = Modifier.weight(1f),
            )
            Icon(
                painterResource(Res.drawable.ic_text_increase),
                contentDescription = stringResource(Res.string.larger),
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}
