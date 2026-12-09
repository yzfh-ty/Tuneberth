package de.tyverse.tuneberth.saf

import android.content.Context
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.os.CancellationSignal
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import java.io.InputStream
import java.io.OutputStream
import java.io.Closeable

/** Every returned identity comes from ContentResolver, not URI text prefixes. */
internal class AndroidSafMediaStoreProvider(private val context: Context) : SafMediaStoreProvider {
    private val resolver get() = context.contentResolver
    private val projection = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
        Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE, Document.COLUMN_FLAGS)

    private fun <T> cancellable(scope: SafStorageResourceScope, action: (CancellationSignal) -> T): T {
        val signal = CancellationSignal()
        scope.registerCancellation(Closeable { signal.cancel() })
        scope.check()
        return action(signal)
    }

    private fun uri(value: String): Uri = Uri.parse(value).also {
        if (value.length > 16384 || value.contains('\u0000') || it.scheme != "content" ||
            it.authority.isNullOrBlank() || it.userInfo != null || it.query != null || it.fragment != null) {
            throw SafStorageFailure("INVALID_ARGUMENT")
        }
    }

    override fun key(uri: String): SafDocumentKey {
        val value = this.uri(uri)
        val id = try { DocumentsContract.getDocumentId(value) }
        catch (_: Exception) { value.toString() }
        return SafDocumentKey(value.authority!!, id)
    }

    override fun grant(treeUri: String): SafStoreGrant {
        val value = uri(treeUri)
        if (!DocumentsContract.isTreeUri(value)) throw SafStorageFailure("INVALID_STORE")
        val permission = resolver.persistedUriPermissions.firstOrNull { it.uri == value }
            ?: return SafStoreGrant(0, false, false)
        return SafStoreGrant(permission.persistedTime, permission.isReadPermission, permission.isWritePermission)
    }

    override fun treeRoot(treeUri: String, scope: SafStorageResourceScope): SafStoreDocument {
        val tree = uri(treeUri)
        return document(DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree)).toString(), scope)
    }

    override fun document(uri: String, scope: SafStorageResourceScope): SafStoreDocument {
        val value = this.uri(uri)
        scope.check()
        val owned = cancellable(scope) { signal ->
            scope.attach(resolver.query(value, projection, null, null, null, signal)
                ?: throw SafStorageFailure("SOURCE_UNAVAILABLE"))
        }
        val cursor = owned
        try {
            scope.check()
            if (!cursor.moveToFirst()) throw SafStorageFailure("DOCUMENT_MISSING")
            if (cursor.count != 1) throw SafStorageFailure("STORE_CONTENT_INVALID")
            return row(value, cursor)
        } finally { scope.close(owned) }
    }

    private fun row(value: Uri, cursor: android.database.Cursor): SafStoreDocument {
        fun text(column: String): String {
            val index = cursor.getColumnIndex(column)
            return if (index >= 0 && !cursor.isNull(index)) cursor.getString(index) else ""
        }
        val id = text(Document.COLUMN_DOCUMENT_ID)
        val name = text(Document.COLUMN_DISPLAY_NAME)
        if (id.isEmpty() || id.length > 8192 || name.length > 8192) throw SafStorageFailure("STORE_CONTENT_INVALID")
        val sizeIndex = cursor.getColumnIndex(Document.COLUMN_SIZE)
        val size = if (sizeIndex >= 0 && !cursor.isNull(sizeIndex)) cursor.getLong(sizeIndex) else -1
        return SafStoreDocument(value.toString(), id, name,
            text(Document.COLUMN_MIME_TYPE) == Document.MIME_TYPE_DIR, size)
    }

    override fun children(parentUri: String, scope: SafStorageResourceScope): List<SafStoreDocument> {
        val parent = uri(parentUri)
        val query = DocumentsContract.buildChildDocumentsUriUsingTree(parent, DocumentsContract.getDocumentId(parent))
        scope.check()
        val owned = cancellable(scope) { signal ->
            scope.attach(resolver.query(query, projection, null, null, null, signal)
                ?: throw SafStorageFailure("SOURCE_UNAVAILABLE"))
        }
        val cursor = owned
        try {
            val result = mutableListOf<SafStoreDocument>()
            while (cursor.moveToNext()) {
                scope.check()
                if (result.size >= SafMediaStoreCore.MAX_CHILDREN) throw SafStorageFailure("STORE_CONTENT_INVALID")
                val index = cursor.getColumnIndex(Document.COLUMN_DOCUMENT_ID)
                if (index < 0 || cursor.isNull(index)) throw SafStorageFailure("STORE_CONTENT_INVALID")
                val child = DocumentsContract.buildDocumentUriUsingTree(parent, cursor.getString(index))
                result.add(row(child, cursor))
            }
            scope.check()
            return result
        } finally { scope.close(owned) }
    }

    override fun create(parentUri: String, mimeType: String, name: String, scope: SafStorageResourceScope): SafStoreDocument {
        scope.check()
        val created = DocumentsContract.createDocument(resolver, uri(parentUri), mimeType, name)
            ?: throw SafStorageFailure("CREATE_FAILED")
        scope.check()
        return document(created.toString(), scope)
    }

    override fun read(uri: String, scope: SafStorageResourceScope): InputStream {
        scope.check()
        return cancellable(scope) { signal ->
            val descriptor = resolver.openFileDescriptor(this.uri(uri), "r", signal)
                ?: throw SafStorageFailure("SOURCE_UNAVAILABLE")
            scope.attach(ParcelFileDescriptor.AutoCloseInputStream(descriptor))
        }
    }

    override fun write(uri: String, scope: SafStorageResourceScope): OutputStream {
        scope.check()
        return cancellable(scope) { signal ->
            val descriptor = resolver.openFileDescriptor(this.uri(uri), "rwt", signal)
                ?: throw SafStorageFailure("SOURCE_UNAVAILABLE")
            scope.attach(ParcelFileDescriptor.AutoCloseOutputStream(descriptor))
        }
    }

    override fun delete(uri: String, scope: SafStorageResourceScope): Boolean {
        scope.check()
        val deleted = DocumentsContract.deleteDocument(resolver, this.uri(uri))
        scope.check()
        return deleted
    }
}
