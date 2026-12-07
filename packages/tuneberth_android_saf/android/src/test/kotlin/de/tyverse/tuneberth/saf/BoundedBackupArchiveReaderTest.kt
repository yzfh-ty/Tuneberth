package de.tyverse.tuneberth.saf

import java.io.ByteArrayInputStream
import java.io.IOException
import java.io.InputStream
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Test

class BoundedBackupArchiveReaderTest {
    @Test fun exactLimitAndEmptyInputReturnExactBytes() {
        val bytes = byteArrayOf(0, -1, 2, 3)
        assertArrayEquals(bytes, BoundedBackupArchiveReader.read(ByteArrayInputStream(bytes), 4))
        assertArrayEquals(byteArrayOf(), BoundedBackupArchiveReader.read(ByteArrayInputStream(byteArrayOf()), 4))
    }

    @Test fun infiniteProviderReadsOnlyFirstExcessByte() {
        var readBytes = 0
        val source = object : InputStream() {
            override fun read(): Int { readBytes++; return 1 }
            override fun read(target: ByteArray, offset: Int, length: Int): Int {
                repeat(length) { target[offset + it] = 1 }
                readBytes += length
                return length
            }
        }
        assertThrows(BackupArchiveTooLargeException::class.java) {
            BoundedBackupArchiveReader.read(source, 4)
        }
        assertEquals(5, readBytes)
    }

    @Test fun largeStreamUsesBoundedBlocksRatherThanWholeProviderAllocation() {
        var largestRead = 0
        var total = 0
        val source = object : InputStream() {
            override fun read(): Int = throw AssertionError("Unexpected scalar read")
            override fun read(target: ByteArray, offset: Int, length: Int): Int {
                largestRead = maxOf(largestRead, length)
                total += length
                return length
            }
        }
        assertThrows(BackupArchiveTooLargeException::class.java) {
            BoundedBackupArchiveReader.read(source, 100_000)
        }
        assertEquals(65_536, largestRead)
        assertEquals(100_001, total)
    }

    @Test fun zeroLengthReadMakesScalarProgress() {
        var value = 0
        val source = object : InputStream() {
            override fun read(target: ByteArray, offset: Int, length: Int): Int = 0
            override fun read(): Int = if (value < 4) value++ else -1
        }
        assertArrayEquals(byteArrayOf(0, 1, 2, 3), BoundedBackupArchiveReader.read(source, 4))
    }

    @Test fun zeroLengthReadCannotBypassLimit() {
        var readBytes = 0
        val source = object : InputStream() {
            override fun read(target: ByteArray, offset: Int, length: Int): Int = 0
            override fun read(): Int { readBytes++; return 1 }
        }
        assertThrows(BackupArchiveTooLargeException::class.java) {
            BoundedBackupArchiveReader.read(source, 4)
        }
        assertEquals(5, readBytes)
    }

    @Test fun cancellationIsCheckedBeforeAndAfterBlockingRead() {
        var cancelled = false
        var reads = 0
        val source = object : InputStream() {
            override fun read(): Int = throw AssertionError("Unexpected scalar read")
            override fun read(target: ByteArray, offset: Int, length: Int): Int {
                reads++
                cancelled = true
                return 1
            }
        }
        assertThrows(IOException::class.java) {
            BoundedBackupArchiveReader.read(source, 4) {
                if (cancelled) throw IOException("Cancelled")
            }
        }
        assertEquals(1, reads)
        assertThrows(IOException::class.java) {
            BoundedBackupArchiveReader.read(source, 4) { throw IOException("Already cancelled") }
        }
        assertEquals(1, reads)
    }

    @Test fun closeRemainsWithTheDescriptorOwnerOnSuccessAndFailure() {
        var closed = false
        val source = object : ByteArrayInputStream(byteArrayOf(1, 2)) {
            override fun close() { closed = true; super.close() }
        }
        BoundedBackupArchiveReader.read(source, 2)
        assertFalse(closed)
        source.reset()
        assertThrows(BackupArchiveTooLargeException::class.java) {
            BoundedBackupArchiveReader.read(source, 1)
        }
        assertFalse(closed)
    }

    @Test fun invalidLimitsFailBeforeAnyRead() {
        for (limit in listOf(0, -1, BoundedBackupArchiveReader.MAX_ARCHIVE_BYTES + 1)) {
            assertThrows(IllegalArgumentException::class.java) {
                BoundedBackupArchiveReader.read(object : InputStream() {
                    override fun read(): Int = throw AssertionError("Unexpected read")
                }, limit)
            }
        }
    }
}
