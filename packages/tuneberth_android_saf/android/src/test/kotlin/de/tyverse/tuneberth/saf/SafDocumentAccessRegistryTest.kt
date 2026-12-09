package de.tyverse.tuneberth.saf

import org.junit.Assert.*
import org.junit.Test
import java.io.Closeable
import java.io.IOException
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

class SafDocumentAccessRegistryTest {
    private val key = SafDocumentKey("provider", "actual-document-id")

    @Test fun exclusiveWaiterBlocksNewPlaybackAndWaitsForExistingReader() {
        val registry = SafDocumentAccessRegistry()
        val reader = registry.acquireRead(key)
        val acquired = CountDownLatch(1)
        val release = CountDownLatch(1)
        val failure = AtomicReference<Throwable>()
        val worker = Thread {
            try { registry.acquireExclusive(key) {}.use { acquired.countDown(); release.await(2, TimeUnit.SECONDS) } }
            catch (error: Throwable) { failure.set(error) }
        }
        worker.start()
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(2)
        var barrier = false
        while (System.nanoTime() < deadline) {
            try { registry.acquireRead(key).close() } catch (_: SafDocumentAccessRegistry.Busy) { barrier = true; break }
            Thread.yield()
        }
        assertTrue(barrier)
        assertEquals(1L, acquired.count)
        reader.close()
        assertTrue(acquired.await(2, TimeUnit.SECONDS))
        try { registry.acquireRead(key); fail("Exclusive permit must block readers") } catch (_: SafDocumentAccessRegistry.Busy) { }
        release.countDown()
        worker.join(2000)
        assertNull(failure.get())
        registry.acquireRead(key).close()
    }

    @Test fun cancellationKeepsPermitUntilWorkerActuallyFinishes() {
        val registry = SafDocumentAccessRegistry()
        val scope = SafStorageResourceScope()
        scope.hold(registry.acquireRead(key))
        val resource = scope.attach(Closeable {})
        scope.cancel()
        assertEquals(1, registry.readerCount(key))
        scope.close(resource)
        scope.closeRemaining()
        assertEquals(0, registry.readerCount(key))
    }

    @Test fun failedProviderCloseRetainsPermitUntilSuccessfulRetry() {
        val registry = SafDocumentAccessRegistry()
        val scope = SafStorageResourceScope()
        scope.hold(registry.acquireExclusive(key, scope::check))
        var failClose = true
        var closes = 0
        scope.attach(Closeable { closes++; if (failClose) throw IOException("still open") })
        try { scope.closeRemaining(); fail("Close failure must remain owned") } catch (error: SafStorageFailure) { assertEquals("STORE_CLOSE_FAILED", error.code) }
        assertTrue(scope.hasOpenResources)
        try { registry.acquireRead(key); fail("Failed-close exclusive permit was released") } catch (_: SafDocumentAccessRegistry.Busy) { }
        try { scope.cancel(); fail("Retry still fails") } catch (_: SafStorageFailure) { }
        failClose = false
        scope.cancel()
        assertFalse(scope.hasOpenResources)
        registry.acquireRead(key).close()
        assertEquals(3, closes)
    }

    @Test fun lateOpenAfterCancellationClosesBeforeReportingCancellation() {
        val scope = SafStorageResourceScope()
        scope.cancel()
        var closed = false
        try { scope.attach(Closeable { closed = true }); fail("Late attach must cancel") }
        catch (error: SafStorageFailure) { assertEquals("STORE_CANCELLED", error.code) }
        assertTrue(closed)
        scope.closeRemaining()
        assertFalse(scope.hasOpenResources)
    }

    @Test fun borrowedPlaybackLeaseRetainsReaderWhenDescriptorCloseFails() {
        val registry = SafDocumentAccessRegistry()
        var failClose = true
        val lease = SafPlaybackLease(Closeable { if (failClose) throw IOException("provider") }, registry.acquireRead(key))
        try { lease.close(); fail("Failed playback close") } catch (_: IOException) { }
        assertEquals(1, registry.readerCount(key))
        failClose = false
        lease.close()
        lease.close()
        assertEquals(0, registry.readerCount(key))
    }

    @Test fun cancellationRetryDoesNotReplyToOriginalFlutterResultTwice() {
        val scope = SafStorageResourceScope()
        val replies = SafStorageReplyGate()
        var failClose = true
        var originalReplies = 0
        var successfulCancellationAcks = 0
        var failedCancellationAcks = 0
        scope.attach(Closeable { if (failClose) throw IOException("still open") })
        try { scope.closeRemaining() } catch (_: SafStorageFailure) { }
        fun finish() {
            replies.replyOnce { originalReplies++ }
            if (scope.hasOpenResources) failedCancellationAcks++ else successfulCancellationAcks++
        }
        finish()
        try { scope.cancel() } catch (_: SafStorageFailure) { }
        finish()
        failClose = false
        scope.cancel()
        finish()
        assertEquals(1, originalReplies)
        assertEquals(2, failedCancellationAcks)
        assertEquals(1, successfulCancellationAcks)
    }

    @Test fun providerSignalCanUnblockDescriptorCloseOnIndependentCancellationLane() {
        val scope = SafStorageResourceScope()
        val closeStarted = CountDownLatch(1)
        val signalSent = CountDownLatch(1)
        scope.registerCancellation(Closeable { signalSent.countDown() })
        scope.attach(Closeable {
            closeStarted.countDown()
            assertTrue(signalSent.await(2, TimeUnit.SECONDS))
        })
        val failure = AtomicReference<Throwable>()
        val closing = Thread { try { scope.cancel() } catch (error: Throwable) { failure.set(error) } }
        closing.start()
        assertTrue(closeStarted.await(2, TimeUnit.SECONDS))
        scope.cancelSignals()
        closing.join(2000)
        assertFalse(closing.isAlive)
        assertNull(failure.get())
        scope.closeRemaining()
        assertFalse(scope.hasOpenResources)
    }
}
