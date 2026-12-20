package io.arrufat.trapezist

import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.FieldKind
import io.arrufat.trapezist.core.NumberStyle
import io.arrufat.trapezist.core.PosterOptions
import io.arrufat.trapezist.core.SearchOptions
import io.arrufat.trapezist.core.Zip
import io.arrufat.trapezist.data.AnnotColors
import io.arrufat.trapezist.data.BookFont
import io.arrufat.trapezist.data.CoverSize
import io.arrufat.trapezist.data.HomeFilter
import io.arrufat.trapezist.data.HomeLayout
import io.arrufat.trapezist.data.HomeSort
import io.arrufat.trapezist.data.MarkupColors
import io.arrufat.trapezist.data.Position
import io.arrufat.trapezist.data.Recent
import io.arrufat.trapezist.data.Settings
import io.arrufat.trapezist.data.SignatureInk
import io.arrufat.trapezist.data.StoreJson
import io.arrufat.trapezist.home.filterAndSortRecents
import io.arrufat.trapezist.reader.AnnotToolbarItem
import io.arrufat.trapezist.reader.AnnotationToolGroups
import io.arrufat.trapezist.reader.OptionsKind
import io.arrufat.trapezist.reader.Tool
import io.arrufat.trapezist.reader.ToolGroup
import io.arrufat.trapezist.reader.ToolId
import io.arrufat.trapezist.reader.ToolSections
import io.arrufat.trapezist.reader.epochSecondsToIsoDate
import io.arrufat.trapezist.reader.optionsKindFor
import io.arrufat.trapezist.reader.paperSizeName
import io.arrufat.trapezist.reader.tools.computePosterLayout
import io.arrufat.trapezist.reader.tools.formatBatesSample
import io.arrufat.trapezist.reader.tools.formatPageNumberSample
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

class ParityModelTest {

    // --- R2: Tools Menu 7-group / 19-tool GTK invariant ---

    @Test
    fun toolSectionsMatchGtkExactGroupsAndTools() {
        val sections = ToolSections.all
        assertEquals(7, sections.size, "GTK tool_sections has exactly 7 groups")
        assertEquals(19, sections.sumOf { it.tools.size }, "GTK tool_sections has exactly 19 tools")

        val expected = listOf(
            ToolGroup.Export to listOf(ToolId.Export),
            ToolGroup.CombineAndCompare to listOf(ToolId.MergePdfs, ToolId.SplitPdf, ToolId.CompareFiles),
            ToolGroup.PageLayout to listOf(ToolId.CropMargins, ToolId.PagesPerSheet, ToolId.CutPages, ToolId.Poster),
            ToolGroup.MarksAndNumbering to listOf(ToolId.NumberPages, ToolId.AddWatermark, ToolId.AddBatesNumbers),
            ToolGroup.TextRecognition to listOf(ToolId.RecognizeText, ToolId.RemoveRecognizedText),
            ToolGroup.OptimizeAndRepair to listOf(ToolId.Compress, ToolId.Flatten, ToolId.Repair),
            ToolGroup.SecurityAndSigning to listOf(ToolId.ProtectWithPassword, ToolId.RemovePassword, ToolId.SignWithCertificate),
        )
        assertEquals(expected.map { it.first }, sections.map { it.group })
        for ((index, pair) in expected.withIndex()) {
            assertEquals(pair.second, sections[index].tools, "Mismatch in group ${pair.first}")
        }
    }

    @Test
    fun toolSectionsVisibilityGatingForNonPdfAndCapabilities() {
        // Non-PDF documents (EPUB, CBZ, XPS) see Group 1 (Export) only
        val nonPdf = ToolSections.visible(isPdf = false, ocrAvailable = true, signingAvailable = true)
        assertEquals(1, nonPdf.size)
        assertEquals(ToolGroup.Export, nonPdf.single().group)
        assertEquals(listOf(ToolId.Export), nonPdf.single().tools)

        // Full-capability PDF sees all 7 groups & 19 tools
        val fullPdf = ToolSections.visible(isPdf = true, ocrAvailable = true, signingAvailable = true)
        assertEquals(7, fullPdf.size)
        assertEquals(19, fullPdf.sumOf { it.tools.size })

        // Without OCR or Signing (e.g. Android AAR / Wasm): RecognizeText & SignWithCertificate hidden,
        // while RemoveRecognizedText remains available on all PDF builds
        val minimalPdf = ToolSections.visible(isPdf = true, ocrAvailable = false, signingAvailable = false)
        assertEquals(7, minimalPdf.size)
        assertEquals(17, minimalPdf.sumOf { it.tools.size })
        val textRec = minimalPdf.first { it.group == ToolGroup.TextRecognition }.tools
        assertEquals(listOf(ToolId.RemoveRecognizedText), textRec)
        val security = minimalPdf.first { it.group == ToolGroup.SecurityAndSigning }.tools
        assertEquals(listOf(ToolId.ProtectWithPassword, ToolId.RemovePassword), security)
    }

    // --- R3: Annotation toolbar 4 groups & options bar kind invariant ---

    @Test
    fun annotationToolGroupsMatchGtkFourGroups() {
        val withoutSig = AnnotationToolGroups.groups(hasSignatures = false)
        assertEquals(listOf(2, 3, 5, 2), withoutSig.map { it.size })
        assertEquals(
            listOf(
                listOf(AnnotToolbarItem.Select, AnnotToolbarItem.SelectArea),
                listOf(AnnotToolbarItem.Marker, AnnotToolbarItem.Note, AnnotToolbarItem.Caret),
                listOf(
                    AnnotToolbarItem.Text,
                    AnnotToolbarItem.Pen,
                    AnnotToolbarItem.Shape,
                    AnnotToolbarItem.Image,
                    AnnotToolbarItem.FormField,
                ),
                listOf(AnnotToolbarItem.EditText, AnnotToolbarItem.Redact),
            ),
            withoutSig,
        )

        val withSig = AnnotationToolGroups.groups(hasSignatures = true)
        assertEquals(listOf(2, 3, 6, 2), withSig.map { it.size })
        assertTrue(AnnotToolbarItem.Signature in withSig[2])
        assertEquals(0xFF000000.toInt(), AnnotColors.first(), "Pure black must be first swatch matching GTK")
        assertEquals(MarkupColors, AnnotColors.drop(1))
    }

    @Test
    fun optionsKindForEveryToolSelectedAnnotAndPolygonDraft() {
        val byTool = listOf(
            Tool.Select to null,
            Tool.SelectArea to null,
            Tool.EditText to null,
            Tool.Marker to OptionsKind.Marker,
            Tool.Note to OptionsKind.Note,
            Tool.Caret to OptionsKind.Caret,
            Tool.Text to OptionsKind.Text,
            Tool.Pen to OptionsKind.Pen,
            Tool.Shape to OptionsKind.Shape,
            Tool.FormField to OptionsKind.FormField,
            Tool.Redact to OptionsKind.Redact,
        )
        for ((tool, expected) in byTool) {
            assertEquals(expected, optionsKindFor(tool), "Tool=$tool")
        }

        // Selected annotation drives options even while Tool.Select is active (matching GTK syncBar)
        val byAnnot = listOf(
            Annot.HIGHLIGHT to OptionsKind.Marker,
            Annot.STRIKE_OUT to OptionsKind.Marker,
            Annot.UNDERLINE to OptionsKind.Marker,
            Annot.SQUIGGLY to OptionsKind.Marker,
            Annot.NOTE to OptionsKind.Note,
            Annot.CARET to OptionsKind.Caret,
            Annot.FREE_TEXT to OptionsKind.Text,
            Annot.INK to OptionsKind.Pen,
            Annot.LINE to OptionsKind.Shape,
            Annot.SQUARE to OptionsKind.Shape,
            Annot.CIRCLE to OptionsKind.Shape,
            Annot.POLYGON to OptionsKind.Shape,
            Annot.POLYLINE to OptionsKind.Shape,
            Annot.REDACT to OptionsKind.Redact,
            Annot.STAMP to OptionsKind.Stamp,
            Annot.FILE_ATTACHMENT to null,
        )
        for ((annotType, expected) in byAnnot) {
            assertEquals(expected, optionsKindFor(Tool.Select, selectedAnnotType = annotType), "Annot=$annotType")
        }

        // Form field widget shows options only when FormField tool is active
        assertNull(optionsKindFor(Tool.Select, selectedAnnotType = Annot.WIDGET))
        assertEquals(OptionsKind.FormField, optionsKindFor(Tool.FormField, selectedAnnotType = Annot.WIDGET))

        // Active polygon draft overrides tool & selected annotation
        for (tool in Tool.entries) {
            assertEquals(
                OptionsKind.PolygonDraft,
                optionsKindFor(tool, selectedAnnotType = Annot.NOTE, hasPolygonDraft = true),
            )
        }
    }

    // --- SearchOptions bitmask ---

    @Test
    fun searchOptionsFlagsBitmask() {
        assertEquals(4, SearchOptions().flags)
        assertEquals(0, SearchOptions(matchCase = false, wholeWords = false, ignoreAccents = false, regex = false).flags)
        assertEquals(1, SearchOptions(matchCase = true, ignoreAccents = false).flags)
        assertEquals(2, SearchOptions(wholeWords = true, ignoreAccents = false).flags)
        assertEquals(4, SearchOptions(ignoreAccents = true).flags)
        assertEquals(8, SearchOptions(ignoreAccents = false, regex = true).flags)
        assertEquals(15, SearchOptions(matchCase = true, wholeWords = true, ignoreAccents = true, regex = true).flags)
    }

    // --- Settings JSON backwards compatibility & round-trip ---

    @Test
    fun settingsJsonBackwardsCompatibilityAndRoundTrip() {
        // Legacy JSON containing only pre-parity keys + an unknown legacy key
        val legacyJson = """{"textSize":14.0,"bookFont":"Serif","author":"Ada","unknownOldKey":true}"""
        val decoded = StoreJson.decodeFromString(Settings.serializer(), legacyJson)
        val defaults = Settings()
        assertEquals(14f, decoded.textSize)
        assertEquals(BookFont.Serif, decoded.bookFont)
        assertEquals("Ada", decoded.author)
        assertEquals(defaults.noteColor, decoded.noteColor)
        assertEquals(defaults.caretColor, decoded.caretColor)
        assertEquals(defaults.redactColor, decoded.redactColor)
        assertEquals(defaults.redactOverlayText, decoded.redactOverlayText)
        assertEquals(defaults.redactOverlayRepeat, decoded.redactOverlayRepeat)
        assertEquals(defaults.fieldKind, decoded.fieldKind)
        assertEquals(defaults.signatureInk, decoded.signatureInk)
        assertEquals(defaults.homeLayout, decoded.homeLayout)
        assertEquals(defaults.homeFilter, decoded.homeFilter)
        assertEquals(defaults.coverSize, decoded.coverSize)
        assertEquals(defaults.ocrLanguage, decoded.ocrLanguage)

        val customized = Settings(
            homeSort = HomeSort.NameDesc,
            homeLayout = HomeLayout.List,
            homeFilter = HomeFilter.InProgress,
            coverSize = CoverSize.Large,
            noteColor = MarkupColors[2],
            caretColor = MarkupColors[3],
            redactColor = AnnotColors[1],
            redactOverlayText = "CONFIDENTIAL",
            redactOverlayRepeat = true,
            fieldKind = FieldKind.Dropdown,
            signatureInk = SignatureInk.Blue,
            ocrLanguage = "fra",
        )
        val encoded = StoreJson.encodeToString(Settings.serializer(), customized)
        val roundTripped = StoreJson.decodeFromString(Settings.serializer(), encoded)
        assertEquals(customized, roundTripped)
    }

    // --- Home filtering and sorting ---

    @Test
    fun filterAndSortRecentsCoversAllFiltersAndSorts() {
        val recents = listOf(
            Recent("file:///docs/Zebra.pdf", "Zebra", pageCount = 10, position = Position(page = 4)),
            Recent("file:///books/alpha.epub", "alpha", pageCount = 200, position = Position(page = 0)),
            Recent("file:///docs/Beta.pdf", "Beta", pageCount = 1, position = Position(page = 0)),
            Recent("file:///books/gamma.cbz", "Gamma", pageCount = 20, position = Position(page = 19)),
            Recent("file:///books/delta.mobi", "Delta", pageCount = 50, position = Position(page = 12)),
        )

        assertEquals(recents.map { it.name }, filterAndSortRecents(recents, HomeFilter.All, HomeSort.Recent).map { it.name })
        assertEquals(
            listOf("alpha", "Beta", "Delta", "Gamma", "Zebra"),
            filterAndSortRecents(recents, HomeFilter.All, HomeSort.Name).map { it.name },
        )
        assertEquals(
            listOf("Zebra", "Gamma", "Delta", "Beta", "alpha"),
            filterAndSortRecents(recents, HomeFilter.All, HomeSort.NameDesc).map { it.name },
        )
        assertEquals(
            listOf("Zebra", "Beta"),
            filterAndSortRecents(recents, HomeFilter.Pdf, HomeSort.Recent).map { it.name },
        )
        assertEquals(
            listOf("alpha", "Gamma", "Delta"),
            filterAndSortRecents(recents, HomeFilter.Books, HomeSort.Recent).map { it.name },
        )
        // InProgress excludes page 0 with offset 0, single-page docs, and docs on their last page
        assertEquals(
            listOf("Zebra", "Delta"),
            filterAndSortRecents(recents, HomeFilter.InProgress, HomeSort.Recent).map { it.name },
        )
    }

    // --- Poster layout, Bates & page number formatting, paper names, date formatting ---

    @Test
    fun computePosterLayoutScaleAndFitAxes() {
        val a4W = 595.28f
        val a4H = 841.89f
        // 100% scale with zero margin fits on 1x1 sheet
        val oneSheet = computePosterLayout(
            PosterOptions(sheetWidth = a4W, sheetHeight = a4H, scale = 1f, fitAxis = 0, margin = 0f, overlap = 0f),
            pageWidth = a4W,
            pageHeight = a4H,
        )
        assertEquals(1, oneSheet.cols)
        assertEquals(1, oneSheet.rows)
        assertEquals(1, oneSheet.totalSheets)

        // 200% scale with zero margin/overlap tiles cleanly into 2x2 sheets
        val twoByTwo = computePosterLayout(
            PosterOptions(sheetWidth = a4W, sheetHeight = a4H, scale = 2f, fitAxis = 0, margin = 0f, overlap = 0f),
            pageWidth = a4W,
            pageHeight = a4H,
        )
        assertEquals(2, twoByTwo.cols)
        assertEquals(2, twoByTwo.rows)
        assertEquals(4, twoByTwo.totalSheets)

        // Fit across 3 sheets produces 3 columns
        val fitAcross = computePosterLayout(
            PosterOptions(sheetWidth = a4W, sheetHeight = a4H, fitAxis = 1, fitCount = 3, margin = 20f, overlap = 10f),
            pageWidth = a4W,
            pageHeight = a4H,
        )
        assertTrue(fitAcross.cols >= 3 || fitAcross.rows >= 3)
        assertTrue(fitAcross.scale > 2f)

        // Fit down 2 sheets produces >= 2 sheets
        val fitDown = computePosterLayout(
            PosterOptions(sheetWidth = a4W, sheetHeight = a4H, fitAxis = 2, fitCount = 2, margin = 20f, overlap = 10f),
            pageWidth = a4W,
            pageHeight = a4H,
        )
        assertTrue(fitDown.totalSheets >= 2)
    }

    @Test
    fun formatBatesSampleAndPageNumberSample() {
        assertEquals("EX-000001", formatBatesSample("EX-", 1L, 6))
        assertEquals("0042", formatBatesSample("", 42L, 4))
        assertEquals("DOC-000000000000", formatBatesSample("DOC-", -5L, 99))
        assertEquals("999", formatBatesSample("", 999L, 1))

        assertEquals("i, ii, iii", formatPageNumberSample(NumberStyle.RomanLower, "", 1))
        assertEquals("A-1, A-2, A-3", formatPageNumberSample(NumberStyle.Decimal, "A-", 1))
        assertEquals("Cover", formatPageNumberSample(NumberStyle.None, "Cover", 1))
    }

    @Test
    fun paperSizeNameAndIsoDateFormatting() {
        val cases = listOf(
            Triple(595.28f, 841.89f, "A4"),
            Triple(841.89f, 595.28f, "A4"), // landscape A4
            Triple(612f, 792f, "Letter"),
            Triple(612f, 1008f, "Legal"),
            Triple(842f, 1191f, "A3"),
            Triple(420f, 595f, "A5"),
            Triple(499f, 709f, "B5"),
            Triple(522f, 756f, "Executive"),
            Triple(792f, 1224f, "Tabloid"),
            Triple(200f, 100f, null),
        )
        for ((w, h, expected) in cases) {
            assertEquals(expected, paperSizeName(w, h), "Size ${w}x$h")
        }

        assertEquals("1970-01-01", epochSecondsToIsoDate(0L))
        assertEquals("2024-02-29", epochSecondsToIsoDate(1709164800L))
    }

    // --- Pure-Kotlin PKZIP & IEEE CRC-32 ---

    @Test
    fun zipCrc32AndPkzipStructure() {
        // Standard IEEE 802.3 CRC-32 check value for ASCII "123456789"
        assertEquals(0xCBF43926.toInt(), Zip.crc32("123456789".encodeToByteArray()))
        assertEquals(0, Zip.crc32(ByteArray(0)))

        val payload1 = "Hello Trapezist!".encodeToByteArray()
        val payload2 = ByteArray(256) { it.toByte() }
        val archive = Zip.write(listOf("page-01.txt" to payload1, "dir/page-02.bin" to payload2))

        fun u16(off: Int): Int = (archive[off].toInt() and 0xFF) or ((archive[off + 1].toInt() and 0xFF) shl 8)
        fun u32(off: Int): Int =
            (archive[off].toInt() and 0xFF) or
                ((archive[off + 1].toInt() and 0xFF) shl 8) or
                ((archive[off + 2].toInt() and 0xFF) shl 16) or
                ((archive[off + 3].toInt() and 0xFF) shl 24)

        // Local file header 1
        assertEquals(0x04034B50, u32(0))
        assertEquals(Zip.crc32(payload1), u32(14))
        assertEquals(payload1.size, u32(18))
        val name1Len = u16(26)
        assertEquals("page-01.txt", archive.copyOfRange(30, 30 + name1Len).decodeToString())
        assertContentEquals(payload1, archive.copyOfRange(30 + name1Len, 30 + name1Len + payload1.size))

        // End of central directory at tail (22 bytes, no comment)
        val eocd = archive.size - 22
        assertEquals(0x06054B50, u32(eocd))
        assertEquals(2, u16(eocd + 8))
        assertEquals(2, u16(eocd + 10))
        val cdOffset = u32(eocd + 16)
        assertEquals(0x02014B50, u32(cdOffset))
    }
}
