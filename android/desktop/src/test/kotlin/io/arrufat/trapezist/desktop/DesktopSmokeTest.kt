package io.arrufat.trapezist.desktop

import io.arrufat.trapezist.DesktopPlatform
import io.arrufat.trapezist.Place
import io.arrufat.trapezist.core.Document
import java.io.File
import java.nio.file.Files
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertTrue
import kotlinx.coroutines.runBlocking

class DesktopSmokeTest {
    @Test
    fun opensRendersAndSavesPdfOverJni() = runBlocking {
        val root = Files.createTempDirectory("tpz-desktop-test").toFile()
        try {
            val pdf = File(root, "sample.pdf").apply { writeBytes(minimalPdf()) }
            val platform = DesktopPlatform(
                dataDir = File(root, "data"),
                configDir = File(root, "config"),
                cacheDir = File(root, "cache"),
                onNotify = {},
            )
            val place = Place(pdf.absolutePath)
            assertTrue(platform.documents.canWrite(place))

            val copy = platform.documents.fetch(place)
            platform.documents.open(copy, password = null, options = Document.Options(maxStore = platform.documents.maxStore)).use { doc ->
                assertEquals(1, doc.pageCount)
                assertTrue(doc.isPdf)

                doc.renderer("test").use { renderer ->
                    val page = renderer.render(0, scale = 1f, dark = false)
                    assertEquals(200, page.width)
                    assertEquals(100, page.height)

                    val thumb = renderer.thumbnail(0, width = 100, height = 100, dark = false)
                    assertTrue(thumb.width > 0 && thumb.height > 0)

                    platform.saveCover(place, thumb)
                    assertTrue(platform.hasCover(place))
                    val loadedCover = platform.cover(place)
                    assertEquals(thumb.width, loadedCover?.width)
                }

                doc.addNote(0, 20f, 20f, 0xFFFFFF00.toInt(), "Hello desktop")
                doc.saveToCopy()
                platform.documents.write(doc.copy, place)
            }

            // Reopen the written file and confirm the note persisted
            val copy2 = platform.documents.fetch(place)
            platform.documents.open(copy2, password = null, options = Document.Options()).use { doc ->
                val annots = doc.annots(0)
                assertEquals(1, annots.size)
                assertEquals("Hello desktop", annots.single().contents)
            }
        } finally {
            root.deleteRecursively()
        }
    }

    /** A minimal valid 1-page 200x100 PDF with a proper xref table */
    private fun minimalPdf(): ByteArray {
        val sb = StringBuilder()
        sb.append("%PDF-1.4\n")
        val offsets = mutableListOf<Int>()
        fun obj(body: String) {
            offsets += sb.length
            sb.append("${offsets.size} 0 obj\n$body\nendobj\n")
        }
        obj("<< /Type /Catalog /Pages 2 0 R >>")
        obj("<< /Type /Pages /Kids [3 0 R] /Count 1 >>")
        obj("<< /Type /Page /Parent 2 0 R /MediaBox [0 0 200 100] >>")
        val xref = sb.length
        sb.append("xref\n0 ${offsets.size + 1}\n0000000000 65535 f \n")
        for (offset in offsets) sb.append("%010d 00000 n \n".format(offset))
        sb.append("trailer\n<< /Size ${offsets.size + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n")
        return sb.toString().toByteArray(Charsets.US_ASCII)
    }
}
