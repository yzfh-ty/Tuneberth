package de.tyverse.tuneberth.saf

import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream

/** Read at most limit + 1 bytes even when a provider reports a false length. */
internal object BoundedBackupArchiveReader {
    const val MAX_ARCHIVE_BYTES = 64 * 1024 * 1024

    fun read(source: InputStream, limit: Int, check: () -> Unit = {}): ByteArray {
        require(limit in 1..MAX_ARCHIVE_BYTES)
        val output = ByteArrayOutputStream(minOf(64 * 1024, limit))
        val block = ByteArray(minOf(64 * 1024, limit + 1))
        while (true) {
            check()
            val remaining = limit - output.size()
            val read = source.read(block, 0, minOf(block.size, remaining + 1))
            check()
            if (read < 0) break
            if (read == 0) {
                // Some provider streams return zero without EOF. A scalar
                // read still makes progress without spinning or raising the cap.
                val value = source.read()
                check()
                if (value < 0) break
                if (remaining == 0) throw BackupArchiveTooLargeException()
                output.write(value)
            } else {
                if (read > remaining) throw BackupArchiveTooLargeException()
                output.write(block, 0, read)
            }
        }
        check()
        return output.toByteArray()
    }
}

internal class BackupArchiveTooLargeException : IOException("Backup archive exceeds the size limit")
