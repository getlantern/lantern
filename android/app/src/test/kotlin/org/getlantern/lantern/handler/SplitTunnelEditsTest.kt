package org.getlantern.lantern.handler

import java.io.IOException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test

class SplitTunnelEditsTest {
    private var changes = 0
    private val edits = SplitTunnelEdits { changes++ }

    @Test
    fun successfulEditSignalsOnceAndOrdinaryReadsStayQuiet() {
        assertEquals("before", edits.read { "before" })
        assertEquals("after", edits.write { "after" })
        assertEquals("after", edits.read { "after" })
        assertEquals(1, changes)
    }

    @Test
    fun staleReadCannotAcknowledgeANewerFailedSave() {
        // The read has its result, but another edit fails before the result reaches Kotlin.
        edits.read {
            runCatching { edits.write { throw IOException("save failed") } }
            "stale"
        }
        assertEquals(1, changes)

        // The same race can happen while recovering the previous failed save.
        edits.read {
            runCatching { edits.write { throw IOException("another save failed") } }
            "first edit"
        }
        assertEquals(2, changes)
        edits.read { "both edits" }
        assertEquals(3, changes)
    }

    @Test
    fun failedClearSignalsImmediatelyAndAgainWhenTheSaveRecovers() {
        val failure = IOException("could not save the cleared list")
        val clear = runCatching { edits.write { throw failure } }
        assertSame(failure, clear.exceptionOrNull())
        assertEquals(1, changes)

        val retry = runCatching { edits.read { throw failure } }
        assertSame(failure, retry.exceptionOrNull())
        assertEquals(1, changes)

        assertEquals("[]", edits.read { "[]" })
        assertEquals(2, changes)
        edits.read { "[]" }
        assertEquals(2, changes)
    }
}
