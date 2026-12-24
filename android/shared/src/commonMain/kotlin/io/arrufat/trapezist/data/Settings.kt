package io.arrufat.trapezist.data

import io.arrufat.trapezist.core.FieldKind
import io.arrufat.trapezist.core.Markup
import io.arrufat.trapezist.core.Shape
import io.arrufat.trapezist.core.TextFont
import kotlinx.serialization.Serializable

/** Default reflowable book font size in points. */
const val DefaultTextSize = 11f

/** Allowed reflowable book font size range in points. */
val TextSizes = 6f..48f

/** Two-page spread display policy. */
enum class Spreads {
    /** Two pages side by side on landscape tablets when most pages are portrait. */
    Auto,
    Single,
    Pairs,
}

/** Page scrolling mode. */
enum class Flow {
    Continuous,
    Paged,
}

/** Sort order for recent documents on Home. */
enum class HomeSort { Recent, Name, NameDesc }

/** Visual layout for recent documents on Home. */
enum class HomeLayout { Covers, List }

/** Category filter for recent documents on Home. */
enum class HomeFilter { All, Pdf, Books, InProgress }

/** Cover grid card size on Home. */
enum class CoverSize { Small, Medium, Large }

/** Ink tint applied when saving or placing handwritten signatures. */
enum class SignatureInk(val color: Int?) {
    AsDrawn(null),
    Black(0xFF000000.toInt()),
    Blue(0xFF1A5FB4.toInt()),
    DarkBlue(0xFF1A3C8C.toInt()),
}

/** Base zoom fit mode. */
enum class Fit {
    Width,
    Page,
}

/** Book typeface override in `TPZ_BOOK_FONT_*` order. */
enum class BookFont { Original, Serif, Sans, Mono }

/** Preset ARGB colors for text markup annotations. */
val MarkupColors = listOf(0xFFF5D42E, 0xFFF57800, 0xFFE01C24, 0xFFBF61D9, 0xFF3685E3, 0xFF33D17A).map { it.toInt() }

/** Preset ARGB swatches for general annotations: pure black followed by [MarkupColors]. */
val AnnotColors = listOf(0xFF000000.toInt()) + MarkupColors

/** Preset ARGB colors for ink and shape strokes. */
val PenColors = listOf(0xFF000000, 0xFFE01C24, 0xFF3685E3, 0xFF33D17A, 0xFFF57800, 0xFFBF61D9).map { it.toInt() }

/** Preset stroke widths in points. */
val PenWidths = listOf(1f, 2f, 4f, 8f)

/** Persisted user preferences for reading, layout, Home view, and annotation tool defaults. */
@Serializable
data class Settings(
    val textSize: Float = DefaultTextSize,
    val bookFont: BookFont = BookFont.Original,
    val publisherStyles: Boolean = true,
    val spreads: Spreads = Spreads.Single,
    val coverAlone: Boolean = true,
    val rightToLeft: Boolean = false,
    val pdfFlow: Flow = Flow.Continuous,
    /** Reflowable book flow override; `null` selects paged on phones and continuous on tablets. */
    val bookFlow: Flow? = null,
    val fit: Fit = Fit.Width,
    /** Dark-page rendering override; `null` follows the system theme. */
    val dark: Boolean? = false,
    /** Default author metadata written on new annotations; blank omits author. */
    val author: String = "",
    val keepScreenOn: Boolean = false,
    val homeSort: HomeSort = HomeSort.Recent,
    val homeLayout: HomeLayout = HomeLayout.Covers,
    val homeFilter: HomeFilter = HomeFilter.All,
    val coverSize: CoverSize = CoverSize.Medium,
    val markKind: Markup = Markup.Highlight,
    val markColor: Int = MarkupColors[0],
    val noteColor: Int = MarkupColors[0],
    val caretColor: Int = MarkupColors[4],
    val redactColor: Int = AnnotColors[0],
    val redactOverlayText: String = "",
    val redactOverlayRepeat: Boolean = false,
    val fieldKind: FieldKind = FieldKind.Text,
    val signatureInk: SignatureInk = SignatureInk.AsDrawn,
    val ocrLanguage: String = "eng",
    val penWidth: Float = PenWidths[1],
    val penColor: Int = PenColors[0],
    val freeTextFont: TextFont = TextFont.Sans,
    val freeTextSize: Float = 12f,
    val freeTextColor: Int = PenColors[0],
    val shapeKind: Shape = Shape.Arrow,
    val shapeWidth: Float = PenWidths[1],
    val shapeColor: Int = PenColors[1],
) {
    /** Tuple of reflowable layout options that require reopening a book when changed. */
    val bookLayout: Triple<Float, BookFont, Boolean> get() = Triple(textSize, bookFont, publisherStyles)
}
