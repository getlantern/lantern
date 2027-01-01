package org.getlantern.lantern.updater

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Test

class SideloadDownloadResumeTest {
    @Test
    fun partialFileIsNamedAfterTheChecksum() {
        val checksum = "AB".repeat(32)
        assertEquals(
            "Lantern-${"ab".repeat(32)}.apk.part",
            SideloadDownloadResume.partialName(checksum),
        )
    }

    @Test
    fun checksumThatIsNotSha256HasNoPartialFile() {
        assertNull(SideloadDownloadResume.partialName(""))
        assertNull(SideloadDownloadResume.partialName("../../etc/passwd"))
        assertNull(SideloadDownloadResume.partialName("ab".repeat(31)))
    }

    @Test
    fun freshDownloadKeepsNothing() {
        assertEquals(0, SideloadDownloadResume.keptBytes(200, null, 0))
    }

    @Test
    fun partialContentContinuesTheFile() {
        assertEquals(500, SideloadDownloadResume.keptBytes(206, "bytes 500-999/1000", 500))
    }

    @Test
    fun fullResponseStartsOver() {
        assertEquals(0, SideloadDownloadResume.keptBytes(200, null, 500))
    }

    @Test
    fun rangeFromAnotherOffsetIsRejected() {
        assertThrows(ResumeRejected::class.java) {
            SideloadDownloadResume.keptBytes(206, "bytes 0-999/1000", 500)
        }
        assertThrows(ResumeRejected::class.java) {
            SideloadDownloadResume.keptBytes(206, null, 500)
        }
    }

    @Test
    fun unsatisfiableRangeIsRejected() {
        assertThrows(ResumeRejected::class.java) {
            SideloadDownloadResume.keptBytes(416, "bytes */400", 500)
        }
    }
}
