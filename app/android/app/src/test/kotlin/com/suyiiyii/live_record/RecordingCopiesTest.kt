package com.suyiiyii.live_record

import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException

class RecordingCopiesTest {
    @get:Rule val tmp = TemporaryFolder()
    private val ack = 1_700_000_000_000L
    private val day = 86_400_000L

    @Test fun migration() {
        assertEquals(3, RecordingCopies.initial(null, null))
        assertEquals(0, RecordingCopies.initial(null, false))
        assertEquals(-1, RecordingCopies.initial(null, true))
        assertEquals(30, RecordingCopies.initial(30, true))
    }

    @Test fun startBeforeSettingsAndAccountSwitch() {
        for (global in listOf(true, false)) {
            val old = RecordingCopies.migration(true, global, null, false)
            assertEquals(global, old)
            val fresh = RecordingCopies.migration(false, global, null, false)
            val beforeUpload = RecordingCopies.initial(null, fresh)
            assertEquals(3, beforeUpload)
            val afterUpload = RecordingCopies.migration(false, global, null, true)
            assertEquals(3, RecordingCopies.initial(beforeUpload, afterUpload))
            assertEquals(0, RecordingCopies.initial(null, RecordingCopies.migration(false, global, false, true)))
        }
    }

    @Test fun retryUsesCurrentPolicyAndPreservesAckTime() {
        val root = tmp.newFolder("recordings")
        val queue = tmp.newFolder("chunks")
        for ((n, days) in listOf(3, 30, -1, -2, 0).withIndex()) {
            val file = File(queue, "${1000+n}.ogg").apply { writeText("audio") }
            assertThrows(IOException::class.java) {
                RecordingCopies.acknowledged(file, root, -2, ack) { throw IOException("ENOSPC") }
            }
            val staged = File(RecordingCopies.pending(queue), file.name)
            assertThrows(IOException::class.java) {
                RecordingCopies.retry(staged, root, -2) { throw IOException("offline") }
            }
            assertEquals("audio", staged.readText())
            var exported = false
            RecordingCopies.retry(staged, root, days) { exported = true }
            assertFalse(staged.exists())
            assertEquals(days == -2, exported)
            val copy = root.walk().find { it.name == file.name }
            if (days == 0 || days == -2) assertNull(copy) else assertEquals(ack, copy!!.lastModified())
        }
    }

    @Test fun duplicateAfterCrashDoesNotBlockTheQueue() {
        val root = tmp.newFolder("recordings")
        val queue = tmp.newFolder("chunks")
        val file = File(queue, "1000.ogg")
        val rejected = File(queue, "rejected")
        for (value in listOf("before", "after")) {
            file.writeText(value)
            RecordingCopies.acknowledged(file, root, 3, ack) { fail() }
            file.writeText(value)
            assertThrows(IOException::class.java) {
                RecordingCopies.acknowledged(file, root, -2, ack) { throw IOException() }
            }
            assertFalse(file.exists())
            file.writeText(value)
            RecordingCopies.isolate(file, rejected)
            assertTrue(Uploader.queue(queue).isEmpty())
        }
        assertEquals("after", root.walk().single { it.isFile }.readText())
        for (dir in listOf(RecordingCopies.pending(queue), rejected)) {
            assertEquals(setOf("before", "after"), dir.listFiles()!!.map { it.readText() }.toSet())
        }
        RecordingCopies.pending(queue).listFiles()!!.forEach { RecordingCopies.retry(it, root, 30) { fail() } }
        assertEquals(2, root.walk().count { it.isFile })
    }

    @Test fun startsAtAckAndNeverVisitsQueue() {
        val root = tmp.newFolder("recordings")
        val queue = tmp.newFolder("chunks")
        val old = File(queue, "1000.ogg").apply { writeText("old"); setLastModified(1000) }
        val pending = File(queue, "2000.ogg").apply { writeText("waiting"); setLastModified(2000) }
        RecordingCopies.acknowledged(old, root, 3, ack) { fail() }
        val copy = root.walk().single { it.isFile }
        assertEquals(ack, copy.lastModified())
        RecordingCopies.sweep(root, ack + 3 * day - 1, 3, 0)
        RecordingCopies.sweep(root, ack + 4 * day, 30, 0)
        RecordingCopies.sweep(root, ack + 4 * day, -1, 0)
        RecordingCopies.sweep(root, ack + 4 * day, 3, ack + 2 * day)
        assertEquals("old", copy.readText())
        RecordingCopies.sweep(root, ack + 3 * day, 3, 0)
        assertFalse(copy.exists())
        assertEquals("waiting", pending.readText())
    }

    @Test fun externalSuccessHasOnlyOneCopy() {
        val root = tmp.newFolder("recordings")
        val file = tmp.newFile("1000.ogg").apply { writeText("audio") }
        val outside = tmp.newFolder("outside")
        RecordingCopies.acknowledged(file, root, -2, ack) { it.copyTo(File(outside, it.name)) }
        RecordingCopies.sweep(root, ack + 31 * day, 3, 0)
        assertFalse(file.exists())
        assertTrue(root.list()!!.isEmpty())
        assertEquals("audio", File(outside, file.name).readText())
    }

    @Test fun fullDiskKeepsQueueAndAllowsRetry() {
        val root = tmp.newFolder("recordings")
        val queue = tmp.newFolder("chunks")
        val prior = File(queue, "1000.ogg").apply { writeText("pending") }
        val part = File(queue, "2000.part").apply { writeText("new") }
        assertThrows(IOException::class.java) {
            Slicer.publishPiece(part) { _, _ -> throw IOException("ENOSPC") }
        }
        assertEquals(listOf(prior), Uploader.queue(queue))
        Slicer.publishPiece(part)
        val file = File(queue, "2000.ogg")
        val e = assertThrows(IOException::class.java) {
            RecordingCopies.acknowledged(file, root, -2, ack) { throw IOException("ENOSPC") }
        }
        assertEquals("ENOSPC", e.message)
        val saved = File(RecordingCopies.pending(queue), file.name)
        RecordingCopies.sweep(root, ack + 31 * day, 3, 0)
        assertEquals("new", saved.readText())
        assertEquals("pending", prior.readText())
        assertEquals(listOf(prior), Uploader.queue(queue))
    }

    @Test fun evenFallbackUnavailableLeavesSource() {
        val root = tmp.newFolder("recordings")
        val queue = tmp.newFolder("chunks")
        RecordingCopies.pending(queue).writeText("blocked")
        val file = File(queue, "1000.ogg").apply { writeText("audio") }
        assertThrows(SecurityException::class.java) {
            RecordingCopies.acknowledged(file, root, -2, ack) { throw SecurityException() }
        }
        assertEquals("audio", file.readText())
    }

    @Test fun onlyIdentifiedBootloaderRevisionsAreTrusted() {
        assertNull(Dfu.bootVersion("0.6.0"))
        assertEquals("0.6.0", Dfu.bootVersion("Bootloader: v0.6.0"))
        assertEquals("dfuUsbRequired", Dfu.bootRefusal("0.6.0", true))
        assertEquals("dfuBootUnknown", Dfu.bootRefusal(null, false))
        assertNull(Dfu.bootRefusal(null, true))
        assertNull(Dfu.bootRefusal("0.10.0", false))
    }
}
