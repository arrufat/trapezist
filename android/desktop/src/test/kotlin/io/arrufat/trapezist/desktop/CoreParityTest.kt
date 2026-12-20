package io.arrufat.trapezist.desktop

import io.arrufat.trapezist.DesktopPlatform
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.core.Annot
import io.arrufat.trapezist.core.Copy
import io.arrufat.trapezist.core.CustomCompress
import io.arrufat.trapezist.core.CutOptions
import io.arrufat.trapezist.core.Document
import io.arrufat.trapezist.core.ExportFormat
import io.arrufat.trapezist.core.FieldKind
import io.arrufat.trapezist.core.FormDataFormat
import io.arrufat.trapezist.core.MarkPlacement
import io.arrufat.trapezist.core.NUpOptions
import io.arrufat.trapezist.core.NumberStyle
import io.arrufat.trapezist.core.PasswordChange
import io.arrufat.trapezist.core.PosterOptions
import io.arrufat.trapezist.core.Rewrite
import io.arrufat.trapezist.core.SearchOptions
import io.arrufat.trapezist.core.SignatureInfo
import io.arrufat.trapezist.core.SplitMode
import io.arrufat.trapezist.core.StyleRun
import io.arrufat.trapezist.core.TextFont
import io.arrufat.trapezist.core.TextMark
import java.io.ByteArrayInputStream
import org.jetbrains.skia.Data
import org.jetbrains.skia.FontMgr
import java.io.File
import java.io.IOException
import java.nio.file.Files
import java.util.zip.ZipInputStream
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.runBlocking

class CoreParityTest {

    private fun withSandbox(block: suspend (root: File, platform: DesktopPlatform) -> Unit) = runBlocking {
        val root = Files.createTempDirectory("tpz-parity-test").toFile()
        try {
            val platform = DesktopPlatform(
                dataDir = File(root, "data"),
                configDir = File(root, "config"),
                cacheDir = File(root, "cache"),
                onNotify = {},
            )
            block(root, platform)
        } finally {
            root.deleteRecursively()
        }
    }

    private suspend fun writeCopyBytes(root: File, platform: DesktopPlatform, copy: Copy, name: String): ByteArray {
        val target = File(root, name)
        platform.documents.write(copy, Place(target.absolutePath))
        return target.readBytes()
    }

    @Test
    fun mergeAndSplitPdfsEndToEnd() = withSandbox { root, platform ->
        val pdfA = File(root, "a.pdf").apply { writeBytes(textPdf(listOf("Alpha One", "Alpha Two"))) }
        val pdfB = File(root, "b.pdf").apply { writeBytes(textPdf(listOf("Beta One", "Beta Two", "Beta Three"))) }

        val copyA = platform.documents.fetch(Place(pdfA.absolutePath))
        val copyB = platform.documents.fetch(Place(pdfB.absolutePath))
        val mergedCopy = try {
            platform.documents.mergePdfs(listOf(copyA, copyB), listOf(null, null))
        } finally {
            copyA.close()
            copyB.close()
        }
        val mergedFile = File(root, "merged.pdf")
        platform.documents.write(mergedCopy, Place(mergedFile.absolutePath))
        mergedCopy.close()

        // Verify combined page count = 5
        platform.documents.open(platform.documents.fetch(Place(mergedFile.absolutePath)), null, Document.Options()).use { doc ->
            assertEquals(5, doc.pageCount)
        }

        // Split: PageRange (0, 2, 4 -> 1 file with 3 pages)
        val rangeSrc = platform.documents.fetch(Place(mergedFile.absolutePath))
        try {
            val rangeOut = platform.documents.splitPdf(rangeSrc, null, SplitMode.Range(intArrayOf(0, 2, 4)))
            assertEquals(1, rangeOut.size)
            val (rangeName, rangeCopy) = rangeOut.single()
            assertTrue(rangeName.endsWith(".pdf"))
            platform.documents.open(rangeCopy, null, Document.Options()).use { doc ->
                assertEquals(3, doc.pageCount)
            }
        } finally {
            rangeSrc.close()
        }

        // Split: EveryN(2) on 5 pages -> 3 files (2, 2, 1 pages)
        val everySrc = platform.documents.fetch(Place(mergedFile.absolutePath))
        try {
            val everyOut = platform.documents.splitPdf(everySrc, null, SplitMode.EveryN(2))
            assertEquals(3, everyOut.size)
            val counts = everyOut.map { (name, c) ->
                assertTrue(name.endsWith(".pdf"))
                platform.documents.open(c, null, Document.Options()).use { it.pageCount }
            }
            assertEquals(listOf(2, 2, 1), counts)
        } finally {
            everySrc.close()
        }

        // Split: EachPage on 5 pages -> 5 single-page files
        val eachSrc = platform.documents.fetch(Place(mergedFile.absolutePath))
        try {
            val eachOut = platform.documents.splitPdf(eachSrc, null, SplitMode.EachPage)
            assertEquals(5, eachOut.size)
            for ((name, c) in eachOut) {
                assertTrue(name.endsWith(".pdf"))
                platform.documents.open(c, null, Document.Options()).use { doc ->
                    assertEquals(1, doc.pageCount)
                }
            }
        } finally {
            eachSrc.close()
        }
    }

    @Test
    fun exportFormatsProduceValidOutputs() = withSandbox { root, platform ->
        val src = File(root, "export.pdf").apply {
            writeBytes(textPdf(listOf("Export Page One 1234", "Export Page Two 5678")))
        }
        platform.documents.open(platform.documents.fetch(Place(src.absolutePath)), null, Document.Options()).use { doc ->
            // Plain text
            doc.export(ExportFormat.Text, null, 150).use { copy ->
                val txt = writeCopyBytes(root, platform, copy, "out.txt").decodeToString()
                assertTrue(txt.contains("Export Page One"), "PlainText missing page 1: $txt")
                assertTrue(txt.contains("Export Page Two"), "PlainText missing page 2: $txt")
            }

            // HTML
            doc.export(ExportFormat.Html, null, 150).use { copy ->
                val html = writeCopyBytes(root, platform, copy, "out.html").decodeToString()
                assertTrue(html.contains("<", ignoreCase = true) && html.contains("Export Page One"), "Invalid HTML: $html")
            }

            // PDF subset
            doc.export(ExportFormat.Pdf, intArrayOf(0), 150).use { copy ->
                val pdfBytes = writeCopyBytes(root, platform, copy, "out.pdf")
                assertTrue(pdfBytes.decodeToString(0, 5).startsWith("%PDF-"))
                platform.documents.open(platform.documents.fetch(Place(File(root, "out.pdf").absolutePath)), null, Document.Options()).use { out ->
                    assertEquals(1, out.pageCount)
                }
            }

            // Single-page PNG (raw PNG magic)
            doc.export(ExportFormat.Png, intArrayOf(0), 72).use { copy ->
                val png = writeCopyBytes(root, platform, copy, "single.png")
                assertPngMagic(png)
            }

            // Multi-page PNG (ZIP archive with 2 PNG entries)
            doc.export(ExportFormat.Png, null, 72).use { copy ->
                val zipBytes = writeCopyBytes(root, platform, copy, "pages-png.zip")
                val entries = readZipEntries(zipBytes)
                assertEquals(2, entries.size)
                assertTrue(entries.all { it.first.endsWith(".png") })
                entries.forEach { (_, bytes) -> assertPngMagic(bytes) }
            }

            // Single-page & multi-page SVG
            doc.export(ExportFormat.Svg, intArrayOf(0), 72).use { copy ->
                val svg = writeCopyBytes(root, platform, copy, "single.svg").decodeToString()
                assertTrue(svg.contains("<svg"), "Single SVG missing <svg")
            }
            doc.export(ExportFormat.Svg, null, 72).use { copy ->
                val entries = readZipEntries(writeCopyBytes(root, platform, copy, "pages-svg.zip"))
                assertEquals(2, entries.size)
                assertTrue(entries.all { it.first.endsWith(".svg") && it.second.decodeToString().contains("<svg") })
            }
        }
    }

    @Test
    fun compareTwoPdfsReportsDiffsAndBuildsReportPdf() = withSandbox { root, platform ->
        val oldPdf = File(root, "old.pdf").apply {
            writeBytes(textPdf(listOf("The quick brown fox jumps over the lazy dog")))
        }
        val newPdf = File(root, "new.pdf").apply {
            writeBytes(textPdf(listOf("The fast crimson fox leaps over the sleepy hound")))
        }

        val oldCopy = platform.documents.fetch(Place(oldPdf.absolutePath))
        val newCopy = platform.documents.fetch(Place(newPdf.absolutePath))
        val comparison = try {
            platform.documents.compare(oldCopy, null, newCopy, null, owned = listOf(oldCopy, newCopy))
        } catch (e: Exception) {
            oldCopy.close()
            newCopy.close()
            throw e
        }
        comparison.use {
            val result = comparison.result
            assertFalse(result.summary.identical, "Modified PDFs must report differences")
            assertTrue(result.summary.totalChanges > 0, "Expected totalChanges > 0, got ${result.summary}")
            assertTrue(result.changes.isNotEmpty(), "Expected non-empty change list")

            // Twice from the one analysis, with the copies it holds
            for (name in listOf("report.pdf", "again.pdf")) {
                val reportCopy = comparison.report()
                val reportFile = File(root, name)
                platform.documents.write(reportCopy, Place(reportFile.absolutePath))
                reportCopy.close()
                assertTrue(reportFile.length() > 100L)
                platform.documents.open(platform.documents.fetch(Place(reportFile.absolutePath)), null, Document.Options()).use { doc ->
                    assertTrue(doc.pageCount >= 1)
                }
            }
        }
        assertFalse(File(oldCopy.key).exists(), "Closing the comparison closes the copies it took")
        assertFailsWith<IOException> { comparison.report() }
    }

    @Test
    fun rewriteLayoutMarksAndCustomCompressionTools() = withSandbox { root, platform ->
        val src = File(root, "four.pdf").apply {
            writeBytes(textPdf(listOf("Page 1", "Page 2", "Page 3", "Page 4")))
        }
        platform.documents.open(platform.documents.fetch(Place(src.absolutePath)), null, Document.Options()).use { doc ->
            // N-up 2-up: 4 pages -> 2 sheets
            doc.rewrite(Rewrite(nUp = NUpOptions(perSheet = 2, borders = true))).let { copy ->
                platform.documents.open(copy, null, Document.Options()).use { out ->
                    assertEquals(2, out.pageCount)
                }
            }

            // Cut in half: 4 pages -> 8 pages
            doc.rewrite(Rewrite(cut = CutOptions(cols = 0, rows = 0))).let { copy ->
                platform.documents.open(copy, null, Document.Options()).use { out ->
                    assertEquals(8, out.pageCount)
                }
            }

            // Cut into 2x2 grid: 4 pages -> 16 pages
            doc.rewrite(Rewrite(cut = CutOptions(cols = 2, rows = 2, overlap = 5f))).let { copy ->
                platform.documents.open(copy, null, Document.Options()).use { out ->
                    assertEquals(16, out.pageCount)
                }
            }

            // Poster by scale (200% on A4): 4 pages -> >= 16 sheets
            doc.rewrite(
                Rewrite(
                    poster = PosterOptions(
                        sheetWidth = 595.28f,
                        sheetHeight = 841.89f,
                        scale = 2f,
                        fitAxis = 0,
                        margin = 0f,
                        overlap = 0f,
                        marks = true,
                    ),
                ),
            ).let { copy ->
                platform.documents.open(copy, null, Document.Options()).use { out ->
                    assertTrue(out.pageCount >= 16, "Expected >= 16 poster sheets, got ${out.pageCount}")
                }
            }

            // Poster fit across 2 sheets
            doc.rewrite(
                Rewrite(
                    poster = PosterOptions(
                        sheetWidth = 595.28f,
                        sheetHeight = 841.89f,
                        fitAxis = 1,
                        fitCount = 2,
                        margin = 10f,
                        overlap = 10f,
                        marks = false,
                    ),
                ),
            ).let { copy ->
                platform.documents.open(copy, null, Document.Options()).use { out ->
                    assertTrue(out.pageCount >= 8, "Expected >= 8 fit-across sheets, got ${out.pageCount}")
                }
            }

            // Watermark
            doc.rewrite(
                Rewrite(
                    marks = TextMark(
                        text = "CONFIDENTIAL",
                        size = 48f,
                        color = 0xFFCC0000.toInt(),
                        opacity = 0.4f,
                        placement = MarkPlacement.Diagonal,
                    ),
                ),
            ).let { copy ->
                platform.documents.open(copy, null, Document.Options()).use { out ->
                    assertEquals(4, out.pageCount)
                    assertTrue(out.search(0, "CONFIDENTIAL", SearchOptions()).isNotEmpty())
                }
            }

            // Bates numbers
            doc.rewrite(
                Rewrite(
                    marks = TextMark(
                        text = "EX-",
                        size = 12f,
                        color = 0xFF000000.toInt(),
                        opacity = 1f,
                        placement = MarkPlacement.BottomRight,
                        batesStart = 1L,
                        batesDigits = 6,
                    ),
                ),
            ).let { copy ->
                platform.documents.open(copy, null, Document.Options()).use { out ->
                    assertEquals(4, out.pageCount)
                    assertTrue(out.search(0, "EX-000001", SearchOptions()).isNotEmpty())
                    assertTrue(out.search(3, "EX-000004", SearchOptions()).isNotEmpty())
                }
            }

            // Custom compression
            doc.rewrite(
                Rewrite(
                    customCompress = CustomCompress(
                        garbage = 3,
                        objectStreams = true,
                        cleanContent = true,
                        sanitize = false,
                        subsetFonts = false,
                    ),
                ),
            ).let { copy ->
                platform.documents.open(copy, null, Document.Options()).use { out ->
                    assertEquals(4, out.pageCount)
                }
            }
        }
    }

    @Test
    fun recognizeTextReportsProgressAndCancelledAddsNothing() = withSandbox { root, platform ->
        if (!platform.documents.ocrAvailable) return@withSandbox
        val src = File(root, "ocr.pdf").apply { writeBytes(textPdf((1..30).map { "Page $it of text to read" })) }
        platform.documents.open(platform.documents.fetch(Place(src.absolutePath)), null, Document.Options()).use { doc ->
            val all = IntArray(doc.pageCount) { it }
            coroutineScope {
                val job = async {
                    doc.recognizePages(all, "eng", skipText = false) { done -> if (done >= 1) coroutineContext.cancel() }
                }
                assertFailsWith<CancellationException> { job.await() }
            }
            assertFalse(doc.hasRecognizedText())

            val seen = mutableListOf<Int>()
            assertEquals(1, doc.recognizePages(intArrayOf(0), "eng", skipText = false) { seen += it })
            assertTrue(seen.zipWithNext().all { (a, b) -> a <= b })
            assertTrue(doc.hasRecognizedText())
        }
    }

    @Test
    fun pageNumberingWithUndoRedo() = withSandbox { root, platform ->
        val src = File(root, "num.pdf").apply { writeBytes(textPdf(listOf("One", "Two", "Three"))) }
        platform.documents.open(platform.documents.fetch(Place(src.absolutePath)), null, Document.Options()).use { doc ->
            doc.setPageNumbering(0, NumberStyle.RomanLower, "", 1)
            doc.setPageNumbering(2, NumberStyle.Decimal, "A-", 10)

            assertEquals(listOf("i", "ii", "A-10"), doc.pageLabels())
            val range0 = assertNotNull(doc.pageNumbering(0))
            assertEquals(NumberStyle.RomanLower, range0.style)
            val range2 = assertNotNull(doc.pageNumbering(2))
            assertEquals(2, range2.firstPage)
            assertEquals("A-", range2.prefix)
            assertEquals(10, range2.start)

            // Undo reverts the second numbering range (page 2 reverts to RomanLower continuation)
            doc.undo()
            assertEquals(listOf("i", "ii", "iii"), doc.pageLabels())

            // Remove numbering on page 0 resets to default Decimal 1, 2, 3
            doc.removePageNumbering(0)
            assertEquals(NumberStyle.Decimal, doc.pageNumbering(0)?.style)

            // Undo restores RomanLower; redo restores default Decimal
            doc.undo()
            assertEquals(NumberStyle.RomanLower, doc.pageNumbering(0)?.style)
            assertEquals(listOf("i", "ii", "iii"), doc.pageLabels())
            doc.redo()
            assertEquals(NumberStyle.Decimal, doc.pageNumbering(0)?.style)
        }
    }

    @Test
    fun annotationsPolygonCaretRedactionLinksCopyPasteAndBlankPage() = withSandbox { root, platform ->
        val src = File(root, "annots.pdf").apply {
            writeBytes(textPdf(listOf("Sensitive 987654 data line")))
        }
        platform.documents.open(platform.documents.fetch(Place(src.absolutePath)), null, Document.Options()).use { doc ->
            // Polygon
            val polyId = doc.addPolygon(0, floatArrayOf(50f, 50f, 150f, 50f, 100f, 130f), 0xFF0000FF.toInt(), 2f)
            assertTrue(doc.annots(0).any { it.id == polyId && it.type == Annot.POLYGON })

            // Caret
            val caretId = doc.addCaret(0, 60f, 160f, 80f, 180f, 0xFF3685E3.toInt(), "Insert word")
            assertTrue(doc.annots(0).any { it.id == caretId && it.type == Annot.CARET && it.contents == "Insert word" })

            // Copy & Paste annotation
            val copied = doc.copyAnnot(0, caretId)
            assertTrue(copied.isNotEmpty())
            val pastedId = doc.pasteAnnot(0, copied, 200f, 200f)
            assertTrue(pastedId != caretId)
            assertTrue(doc.annots(0).any { it.id == pastedId && it.type == Annot.CARET })

            // Add Link
            doc.addLinks(0, floatArrayOf(70f, 70f, 200f, 105f), "https://example.org")
            assertTrue(doc.links(0).any { it.uri == "https://example.org" })

            // Redaction with overlay text & repeat + Apply
            val redactId = doc.addRedaction(
                page = 0,
                rects = floatArrayOf(65f, 70f, 350f, 110f),
                fill = 0xFF000000.toInt(),
                text = "REDACTED",
                repeat = false,
            )
            assertTrue(doc.hasRedactions())
            assertEquals("REDACTED", doc.overlayText(0, redactId))
            assertFalse(doc.overlayRepeats(0, redactId))

            doc.setOverlayText(0, redactId, "TOP SECRET")
            doc.setOverlayRepeat(0, redactId, true)
            assertEquals("TOP SECRET", doc.overlayText(0, redactId))
            assertTrue(doc.overlayRepeats(0, redactId))

            val pagesRedacted = doc.applyRedactions()
            assertEquals(1, pagesRedacted)
            assertFalse(doc.hasRedactions())

            // Insert Blank Page
            val beforeCount = doc.pageCount
            doc.insertBlankPage(1, 595f, 842f)
            assertEquals(beforeCount + 1, doc.pageCount)
        }
    }

    @Test
    fun formFieldsPropsAndFdfXfdfRoundTrip() = withSandbox { root, platform ->
        val src = File(root, "forms.pdf").apply { writeBytes(textPdf(listOf("Application Form"))) }
        platform.documents.open(platform.documents.fetch(Place(src.absolutePath)), null, Document.Options()).use { doc ->
            assertFalse(doc.hasFormFields())
            val fieldId = doc.addField(0, FieldKind.Text, 72f, 150f, 280f, 178f)
            assertTrue(doc.hasFormFields())

            val initial = doc.fieldProps(0, fieldId)
            val updated = initial.copy(
                name = "applicant_name",
                tooltip = "Full legal name",
                required = true,
            )
            doc.setFieldProps(0, fieldId, updated)
            doc.fill(0, fieldId, "Ada Lovelace")
            val readBack = doc.fieldProps(0, fieldId)
            assertEquals("applicant_name", readBack.name)
            assertEquals("Full legal name", readBack.tooltip)
            assertTrue(readBack.required)
            assertEquals("Ada Lovelace", doc.annots(0).first { it.id == fieldId }.contents)

            // Export FDF and XFDF
            val fdf = doc.exportFormData(FormDataFormat.Fdf)
            val xfdf = doc.exportFormData(FormDataFormat.Xfdf)
            assertTrue(fdf.decodeToString().contains("%FDF"))
            assertTrue(xfdf.decodeToString().contains("Ada Lovelace"))

            // Clear field value and re-import XFDF
            doc.fill(0, fieldId, "Cleared")
            assertEquals("Cleared", doc.annots(0).first { it.id == fieldId }.contents)
            val imported = doc.importFormData(xfdf)
            assertTrue(imported >= 1)
            assertEquals("Ada Lovelace", doc.annots(0).first { it.id == fieldId }.contents)
        }
    }

    @Test
    fun fontsAttachmentsRegexSearchEditTextRenderAreaMetadataAndCapabilities() = withSandbox { root, platform ->
        assertTrue(platform.documents.appVersion.isNotBlank())

        val src = File(root, "inspect.pdf").apply {
            writeBytes(textPdf(listOf("Invoice 202699 Total 420")))
        }
        platform.documents.open(platform.documents.fetch(Place(src.absolutePath)), null, Document.Options()).use { doc ->
            // Diagnostics
            assertFalse(doc.needsRepair())
            assertTrue(doc.isUnrestricted())

            // Fonts
            val fonts = doc.fonts()
            assertTrue(fonts.any { it.name.contains("Helvetica", ignoreCase = true) }, "Expected Helvetica in $fonts")

            // Attachments: document-level + page-level add, list, read, remove
            val docPayload = "Document attachment bytes".encodeToByteArray()
            val pagePayload = "Page pin attachment bytes".encodeToByteArray()
            doc.addAttachment("notes.txt", docPayload)
            doc.addAttachmentIcon(0, 300f, 300f, "pin.txt", pagePayload)

            val listed = doc.attachments()
            val docAtt = assertNotNull(listed.firstOrNull { it.name == "notes.txt" && it.page == -1 })
            val pageAtt = assertNotNull(listed.firstOrNull { it.name == "pin.txt" && it.page == 0 })
            assertContentEquals(docPayload, doc.attachmentData(docAtt))
            assertContentEquals(pagePayload, doc.attachmentData(pageAtt))

            doc.removeAttachment(docAtt)
            doc.removeAttachment(pageAtt)
            assertTrue(doc.attachments().none { it.name == "notes.txt" || it.name == "pin.txt" })

            // Regex search: valid \d+ matches numbers; invalid "[" throws IllegalArgumentException
            val digitMatches = doc.search(0, "\\d+", SearchOptions(regex = true))
            assertEquals(2, digitMatches.size, "Expected 2 numeric matches (202699, 420)")
            assertFailsWith<IllegalArgumentException> {
                doc.search(0, "[", SearchOptions(regex = true))
            }

            // Edit Text: locate real text block via search rect and replace text
            val matchRect = digitMatches.first().rects
            val cx = (matchRect[0] + matchRect[2]) / 2f
            val cy = (matchRect[1] + matchRect[3]) / 2f
            val block = assertNotNull(doc.textBlockAt(0, cx, cy), "Expected text block at ($cx, $cy)")
            assertTrue(block.text.contains("Invoice"), "Unexpected text block: ${block.text}")
            doc.replaceText(
                page = 0,
                block = block,
                text = "Receipt 999999 Paid",
                font = TextFont.Sans,
                size = block.fontSize,
                color = 0xFF000000.toInt(),
            )
            assertTrue(doc.search(0, "Receipt", SearchOptions()).isNotEmpty())
            // Retyped in Times, dark red; then with nothing chosen it keeps both
            val red = 0xFF990000.toInt()
            val receipt = assertNotNull(doc.textBlockAt(0, cx, cy))
            doc.replaceText(0, receipt, "Receipt 999999 Paid", TextFont.Serif, null, red)
            val serif = assertNotNull(doc.textBlockAt(0, cx, cy))
            assertEquals(TextFont.Serif, serif.family)
            assertEquals(red, serif.color)
            doc.replaceText(0, serif, "Receipt 999999 Settled", null, null, null)
            val kept = assertNotNull(doc.textBlockAt(0, cx, cy))
            assertEquals("Receipt 999999 Settled", kept.text)
            assertEquals(TextFont.Serif, kept.family)
            assertEquals(red, kept.color)
            assertEquals(kept.text.length, kept.styles.sumOf { it.length })
            // "999999" bold and underlined, the rest kept
            doc.replaceText(0, kept, "Receipt 999999 Settled", null, null, null, listOf(StyleRun(8, 6, bold = true, underline = true)))
            val styled = assertNotNull(doc.textBlockAt(0, cx, cy))
            val number = assertNotNull(styled.styles.firstOrNull { it.start == 8 })
            assertEquals(true, number.bold)
            assertEquals(true, number.underline)
            assertEquals(false, styled.styles.first().bold)
            assertTrue(doc.fontFamilies().all { it.name.isNotBlank() && it.path.isNotBlank() })
            // The document's own fonts, by family, as the runs name them
            val documentFonts = doc.documentFamilies().flatMap { it.faces }
            assertTrue(documentFonts.isNotEmpty() && documentFonts.all { it.familyName.isNotBlank() })
            val ids = documentFonts.map { it.id }.toSet()
            assertTrue(styled.styles.all { it.documentFont in ids })
            // "Settled" in the family of the text's own first font, by id
            val first = assertNotNull(styled.styles.first().documentFont)
            doc.replaceText(0, styled, styled.text, null, null, null, listOf(StyleRun(15, 7, documentFont = first)))
            val again = assertNotNull(doc.textBlockAt(0, cx, cy))
            val settled = assertNotNull(again.styles.lastOrNull { it.start <= 15 })
            assertEquals(documentFonts.first { it.id == first }.familyName, doc.documentFamilies().single { family -> family.faces.any { it.id == settled.documentFont } }.name)
            // Retyped in Times, it embeds MuPDF's bare CFF program, which comes back rebuilt as
            // OpenType that Skia shows the text's letters in
            val programs = doc.documentFamilies().flatMap { it.faces }.filter { it.hasFile }.mapNotNull { doc.documentFontFile(it.id) }
            val rebuilt = assertNotNull(programs.firstOrNull { it.decodeToString(0, 4) == "OTTO" })
            val typeface = assertNotNull(FontMgr.default.makeFromData(Data.makeFromBytes(rebuilt)))
            assertTrue("Receipt".all { typeface.getUTF32Glyph(it.code) != 0.toShort() })

            // Render Area PNG
            val areaPng = doc.renderAreaPng(0, 50f, 50f, 250f, 150f, 1f)
            assertPngMagic(areaPng)

            // Metadata Date set + read + clear
            val epoch = 1700000000L // 2023-11-14T22:13:20Z
            doc.setMetadataDate("info:CreationDate", epoch)
            assertEquals(epoch, doc.metadataDate("info:CreationDate"))
            doc.setMetadataDate("info:CreationDate", null)
            assertNull(doc.metadataDate("info:CreationDate"))
        }
    }

    @Test
    fun openPasswordSupportsProtectedPdfMergeSplitAndCompare() = withSandbox { root, platform ->
        val plain = File(root, "plain.pdf").apply { writeBytes(textPdf(listOf("Secret Page 1", "Secret Page 2"))) }
        val other = File(root, "other.pdf").apply { writeBytes(textPdf(listOf("Public Page 1", "Public Page 2"))) }
        val password = "trapezist-secret-pw"

        val protectedFile = File(root, "protected.pdf")
        platform.documents.open(platform.documents.fetch(Place(plain.absolutePath)), null, Document.Options()).use { doc ->
            doc.rewrite(Rewrite(password = PasswordChange.Set, userPassword = password)).use { enc ->
                platform.documents.write(enc, Place(protectedFile.absolutePath))
            }
        }

        platform.documents.open(platform.documents.fetch(Place(protectedFile.absolutePath)), password, Document.Options()).use { doc ->
            val openPw = doc::class.java.methods
                .first { it.name.startsWith("getOpenPassword") && it.parameterCount == 0 }
                .invoke(doc) as String?
            assertEquals(password, openPw, "JniDocument must retain openPassword for downstream tools")

            // Merge protected doc + plain doc using doc's openPassword
            val otherCopy = platform.documents.fetch(Place(other.absolutePath))
            try {
                platform.documents.mergePdfs(listOf(doc.copy, otherCopy), listOf(openPw, null)).let { merged ->
                    platform.documents.open(merged, null, Document.Options()).use { out ->
                        assertEquals(4, out.pageCount)
                    }
                }

                // Split protected doc using doc's openPassword
                val splitOut = platform.documents.splitPdf(doc.copy, openPw, SplitMode.EachPage)
                assertEquals(2, splitOut.size)
                for ((_, part) in splitOut) {
                    platform.documents.open(part, null, Document.Options()).use { out ->
                        assertEquals(1, out.pageCount)
                    }
                }

                // Compare protected doc against plain doc using doc's openPassword
                platform.documents.compare(otherCopy, null, doc.copy, openPw, owned = emptyList()).use { diff ->
                    assertFalse(diff.result.summary.identical)
                    assertTrue(diff.result.summary.totalChanges > 0)
                }
            } finally {
                otherCopy.close()
            }
        }
    }

    @Test
    fun compareReportOnIdenticalPdfsThrowsIllegalArgumentException() = withSandbox { root, platform ->
        val pdf1 = File(root, "same1.pdf").apply { writeBytes(textPdf(listOf("Identical text content"))) }
        val pdf2 = File(root, "same2.pdf").apply { writeBytes(textPdf(listOf("Identical text content"))) }
        val c1 = platform.documents.fetch(Place(pdf1.absolutePath))
        val c2 = platform.documents.fetch(Place(pdf2.absolutePath))
        try {
            platform.documents.compare(c1, null, c2, null, owned = emptyList()).use { comparison ->
                assertTrue(comparison.result.summary.identical)
                assertFailsWith<IllegalArgumentException> { comparison.report() }
            }
        } finally {
            c1.close()
            c2.close()
        }
    }

    @Test
    fun signaturesListAndCheckOffTheDocumentThread() = withSandbox { root, platform ->
        val pdf = File(root, "unsigned.pdf").apply { writeBytes(textPdf(listOf("Not signed"))) }
        platform.documents.open(platform.documents.fetch(Place(pdf.absolutePath)), null, Document.Options()).use { doc ->
            assertEquals(emptyList(), doc.signatures())
            assertEquals(emptyList(), doc.checkedSignatures())
        }

        // A self-signed certificate from the JDK's keytool
        val p12 = File(root, "signer.p12")
        val keytool = File(System.getProperty("java.home"), "bin/keytool").path
        val made = ProcessBuilder(
            keytool, "-genkeypair", "-keystore", p12.path, "-storetype", "PKCS12", "-storepass", "secret",
            "-alias", "signer", "-dname", "CN=Test Signer", "-keyalg", "RSA", "-keysize", "2048", "-validity", "2",
        ).redirectErrorStream(true).start()
        assertEquals(0, made.waitFor(), made.inputStream.bufferedReader().readText())
        val unsigned = platform.documents.fetch(Place(pdf.absolutePath))
        val signed = platform.documents.signPdf(unsigned, null, p12.readBytes(), "secret", "Approval", "Here")
        unsigned.close()
        platform.documents.open(signed, null, Document.Options()).use { doc ->
            val listed = doc.signatures().single()
            assertEquals(SignatureInfo.UNCHECKED, listed.verdict)
            assertEquals("Test Signer", listed.signer)
            assertEquals("Approval", listed.reason)
            val checked = doc.checkedSignatures().single()
            assertEquals(SignatureInfo.SELF_SIGNED, checked.verdict)
            assertEquals(SignatureInfo.SEVERITY_WARNING, checked.severity)
            assertEquals(SignatureInfo.CHANGE_UNCHANGED, checked.changed)
            assertEquals("Test Signer", checked.issuer)
        }
    }

    private fun assertPngMagic(bytes: ByteArray) {
        assertTrue(bytes.size > 16, "PNG too small: ${bytes.size}")
        val expected = byteArrayOf(0x89.toByte(), 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
        assertContentEquals(expected, bytes.copyOfRange(0, 8), "Invalid PNG magic header")
    }

    private fun readZipEntries(zipBytes: ByteArray): List<Pair<String, ByteArray>> {
        val result = mutableListOf<Pair<String, ByteArray>>()
        ZipInputStream(ByteArrayInputStream(zipBytes)).use { zis ->
            while (true) {
                val entry = zis.nextEntry ?: break
                result += entry.name to zis.readBytes()
                zis.closeEntry()
            }
        }
        return result
    }

    /** Builds a valid multi-page PDF with real Helvetica text streams and a proper xref table */
    private fun textPdf(pages: List<String>, width: Int = 595, height: Int = 842): ByteArray {
        val sb = StringBuilder()
        sb.append("%PDF-1.4\n")
        val offsets = mutableListOf<Int>()
        fun addObj(body: String): Int {
            offsets += sb.length
            val id = offsets.size
            sb.append("$id 0 obj\n$body\nendobj\n")
            return id
        }

        // Reserve object numbers: 1=Catalog, 2=Pages, 3=Font, then 2 objs per page (Content + Page)
        val pageObjIds = pages.indices.map { 4 + it * 2 + 1 }
        addObj("<< /Type /Catalog /Pages 2 0 R >>")
        addObj("<< /Type /Pages /Kids [${pageObjIds.joinToString(" ") { "$it 0 R" }}] /Count ${pages.size} >>")
        addObj("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

        for (text in pages) {
            val escaped = text.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
            val stream = "BT /F1 18 Tf 72 ${height - 92} Td ($escaped) Tj ET\n"
            val contentId = addObj("<< /Length ${stream.length} >>\nstream\n${stream}endstream")
            addObj(
                "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 $width $height] " +
                    "/Resources << /Font << /F1 3 0 R >> >> /Contents $contentId 0 R >>",
            )
        }

        val xref = sb.length
        sb.append("xref\n0 ${offsets.size + 1}\n0000000000 65535 f \n")
        for (offset in offsets) sb.append("%010d 00000 n \n".format(offset))
        sb.append("trailer\n<< /Size ${offsets.size + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n")
        return sb.toString().toByteArray(Charsets.US_ASCII)
    }
}
