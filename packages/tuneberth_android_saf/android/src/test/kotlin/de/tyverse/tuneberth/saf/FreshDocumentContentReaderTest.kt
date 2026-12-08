package de.tyverse.tuneberth.saf

import java.io.ByteArrayInputStream
import java.io.Closeable
import java.io.IOException
import java.io.InputStream
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class FreshDocumentContentReaderTest {
    private fun digest(bytes: ByteArray): String = MessageDigest.getInstance("SHA-1")
        .digest(bytes).joinToString("") { "%02x".format(it.toInt() and 0xff) }

    @Test fun exactFreshContentRequiresPositiveSizeAndCompleteEof() {
        val bytes = byteArrayOf(1, 2, 3, 4)
        val result = FreshDocumentContentReader.read(ByteArrayInputStream(bytes), digest(bytes).uppercase(), 4) { }
        assertEquals(digest(bytes), result.sha1)
        assertEquals(4L, result.byteSize)
        for (size in listOf(0L, -1L, FreshDocumentContentReader.MAX_EXACT_BYTES + 1)) {
            val failure = assertThrows(FreshDocumentContentReader.Failure::class.java) {
                FreshDocumentContentReader.read(ByteArrayInputStream(bytes), digest(bytes), size) { }
            }
            assertEquals("INVALID_TARGET", failure.code)
        }
        for (actual in listOf(byteArrayOf(), byteArrayOf(1, 2, 3), byteArrayOf(1, 2, 3, 4, 5), byteArrayOf(4, 3, 2, 1))) {
            val failure = assertThrows(FreshDocumentContentReader.Failure::class.java) {
                FreshDocumentContentReader.read(ByteArrayInputStream(actual), digest(bytes), 4) { }
            }
            assertEquals("CONTENT_MISMATCH", failure.code)
        }
    }

    @Test fun infiniteProviderConsumesOnlyExpectedAudioBytesPlusOne() {
        var consumed = 0L
        val source = object : InputStream() {
            override fun read(): Int { consumed++; return 1 }
            override fun read(target: ByteArray, offset: Int, length: Int): Int {
                target.fill(1, offset, offset + length)
                consumed += length
                return length
            }
        }
        assertThrows(FreshDocumentContentReader.Failure::class.java) {
            FreshDocumentContentReader.read(source, "0".repeat(40), 100_000) { }
        }
        assertEquals(100_001L, consumed)
    }

    @Test fun audioLargerThanArchiveCeilingStreamsWithoutWholeFileAllocation() {
        val size = 65L * 1024 * 1024 + 17
        val expected = MessageDigest.getInstance("SHA-1")
        val zeros = ByteArray(64 * 1024)
        var hashing = size
        while (hashing > 0) {
            val count = minOf(hashing, zeros.size.toLong()).toInt()
            expected.update(zeros, 0, count)
            hashing -= count
        }
        val expectedSha1 = expected.digest().joinToString("") { "%02x".format(it.toInt() and 0xff) }
        var remaining = size
        var largestRead = 0
        val source = object : InputStream() {
            override fun read(): Int = throw AssertionError("Unexpected scalar read")
            override fun read(target: ByteArray, offset: Int, length: Int): Int {
                largestRead = maxOf(largestRead, length)
                if (remaining == 0L) return -1
                val count = minOf(remaining, length.toLong()).toInt()
                target.fill(0, offset, offset + count)
                remaining -= count
                return count
            }
        }
        assertEquals(size, FreshDocumentContentReader.read(source, expectedSha1, size) { }.byteSize)
        assertEquals(65_536, largestRead)
    }

    @Test fun zeroProgressProviderCannotSpinOrBypassSentinelBudget() {
        var reads = 0
        val source = object : InputStream() {
            override fun read(target: ByteArray, offset: Int, length: Int): Int = 0
            override fun read(): Int { reads++; return 1 }
        }
        assertThrows(FreshDocumentContentReader.Failure::class.java) {
            FreshDocumentContentReader.read(source, "0".repeat(40), 4) { }
        }
        assertEquals(5, reads)
    }

    @Test fun cancellationClosesTheActualBlockedStreamAndLateResources() {
        // Finite waits guard this controlled test fake only. Production does
        // not turn a permanently blocked provider into a successful close.
        val scope = VerificationResourceScope()
        val entered = CountDownLatch(1)
        val closed = CountDownLatch(1)
        val failure = AtomicReference<Throwable?>()
        val stream = scope.attach(object : InputStream() {
            override fun read(): Int {
                entered.countDown()
                if (!closed.await(2, TimeUnit.SECONDS)) throw IOException("Timed out")
                throw IOException("Closed")
            }
            override fun close() { closed.countDown() }
        })
        val worker = Thread {
            try { FreshDocumentContentReader.read(stream, "0".repeat(40), 4, scope::check) }
            catch (error: Throwable) { failure.set(error) }
            finally { stream.close(); scope.detach(stream) }
        }
        worker.start()
        try {
            assertTrue(entered.await(2, TimeUnit.SECONDS))
            scope.cancel()
            worker.join(2_000)
            assertFalse(worker.isAlive)
            assertEquals(0L, closed.count)
            assertTrue(failure.get() is IOException)
            var lateClosed = false
            assertThrows(FreshDocumentContentReader.Failure::class.java) {
                scope.attach(Closeable { lateClosed = true })
            }
            assertTrue(lateClosed)
        } finally { scope.cancel(); worker.join(2_000) }
    }

    @Test fun cancellationChecksSurroundEveryProviderReadIncludingEof() {
        var cancelled = false
        var reads = 0
        val source = object : InputStream() {
            override fun read(): Int {
                reads++
                cancelled = true
                return -1
            }
        }
        val failure = assertThrows(FreshDocumentContentReader.Failure::class.java) {
            FreshDocumentContentReader.read(source, "0".repeat(40), 4) {
                if (cancelled) throw FreshDocumentContentReader.Failure("VERIFY_CANCELLED")
            }
        }
        assertEquals("VERIFY_CANCELLED", failure.code)
        assertEquals(1, reads)
    }

    @Test fun failedResourceCloseRemainsOwnedForExactCancellationRetry() {
        val scope = VerificationResourceScope()
        var attempts = 0
        scope.attach(Closeable {
            attempts++
            if (attempts == 1) throw IOException("First close was not confirmed")
        })
        val failure = assertThrows(FreshDocumentContentReader.Failure::class.java) { scope.cancel() }
        assertEquals("VERIFY_CLOSE_FAILED", failure.code)
        assertTrue(scope.hasOpenResources)
        scope.cancel()
        assertEquals(2, attempts)
        assertFalse(scope.hasOpenResources)

        // A provider may finish opening a resource after cancellation. A
        // throwing late close must remain owned rather than disappear.
        var lateAttempts = 0
        val lateFailure = assertThrows(FreshDocumentContentReader.Failure::class.java) {
            scope.attach(Closeable {
                lateAttempts++
                if (lateAttempts == 1) throw IOException("Late close failed")
            })
        }
        assertEquals("VERIFY_CLOSE_FAILED", lateFailure.code)
        assertTrue(scope.hasOpenResources)
        scope.cancel()
        assertEquals(2, lateAttempts)
        assertFalse(scope.hasOpenResources)
    }

    @Test fun completionRequiresReaderAndBothCancellationLanesAndAllowsFailedCloseRetry() {
        for (readerFirst in listOf(false, true)) {
            val gate = VerificationCompletionGate()
            assertTrue(gate.requestCancellation(2))
            assertFalse(gate.requestCancellation(2))
            if (readerFirst) gate.readerFinished()
            assertFalse(gate.ready)
            gate.cancellationFinished()
            assertFalse(gate.ready)
            gate.cancellationFinished()
            assertFalse(gate.cancellationPending)
            if (!readerFirst) {
                assertFalse(gate.ready)
                gate.readerFinished()
            }
            assertTrue(gate.ready)
            assertTrue(gate.requestCancellation(2))
            assertFalse(gate.ready)
            gate.cancellationFinished()
            gate.cancellationFinished()
            assertTrue(gate.ready)
        }
    }

    @Test fun ancestryUsesExactProviderChildrenInsteadOfDocumentIdPrefixes() {
        val graph = mapOf(
            "root" to listOf(VerifiedDocumentAncestry.Child("opaque-directory", true)),
            "opaque-directory" to listOf(VerifiedDocumentAncestry.Child("opaque-audio-id", false)),
        )
        assertTrue(VerifiedDocumentAncestry.proves("root", "opaque-audio-id", 20, 10, { }) { graph[it].orEmpty() })
        assertFalse(VerifiedDocumentAncestry.proves("root", "root/not-actually-a-child", 20, 10, { }) { graph[it].orEmpty() })
    }

    @Test fun ancestryHasNodeDepthCycleAndCancellationBounds() {
        val child = VerifiedDocumentAncestry.Child("cycle", true)
        var queries = 0
        assertFalse(VerifiedDocumentAncestry.proves("root", "missing", 20, 10, { }) {
            queries++
            listOf(child)
        })
        assertEquals(2, queries)
        for (limits in listOf(1 to 10, 20 to 1)) {
            val failure = assertThrows(FreshDocumentContentReader.Failure::class.java) {
                VerifiedDocumentAncestry.proves("root", "missing", limits.first, limits.second, { }) {
                    listOf(VerifiedDocumentAncestry.Child("$it-next", true))
                }
            }
            assertEquals("ANCESTRY_UNPROVEN", failure.code)
        }
        assertThrows(IOException::class.java) {
            VerifiedDocumentAncestry.proves("root", "target", 20, 10, { throw IOException("Cancelled") }) {
                throw AssertionError("Cancelled ancestry must not query")
            }
        }
    }
}
