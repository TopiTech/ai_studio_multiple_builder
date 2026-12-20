package com.topitech.ai_studio_multiple_builder

import android.net.Uri
import android.provider.DocumentsContract
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InterruptedIOException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    companion object {
        private const val SAF_EXPORT_CHANNEL =
            "com.topitech.ai_studio_multiple_builder/saf_export"
        private const val GENERATED_IMAGES_DIR = "generated_images"
        private const val MAX_FILE_NAME_LENGTH = 200
        private const val MAX_INLINE_WRITE_BYTES = 10 * 1024 * 1024
        private val INVALID_FILE_NAME_CHARS = setOf('/', '\\', ':', '*', '?', '"', '<', '>', '|')
        private val MIME_TYPE_REGEX =
            Regex("^[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]{0,63}/[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]{0,63}$")
    }

    private val ioExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private val deleteExecutor: ExecutorService = Executors.newSingleThreadExecutor()
    private val isEngineAttached = AtomicBoolean(false)
    private var safExportChannel: MethodChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        isEngineAttached.set(true)

        safExportChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SAF_EXPORT_CHANNEL,
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                if (call.method == "deleteDocument") {
                    val docUriRaw = call.argument<String>("documentUri")
                    val parsedDocUri = docUriRaw?.let { runCatching { Uri.parse(it) }.getOrNull() }
                    if (docUriRaw.isNullOrBlank() ||
                        parsedDocUri == null ||
                        parsedDocUri.scheme != "content" ||
                        !runCatching {
                            DocumentsContract.isDocumentUri(this, parsedDocUri)
                        }.getOrDefault(false)
                    ) {
                        result.error("INVALID_ARGS", "Invalid documentUri", null)
                        return@setMethodCallHandler
                    }
                    try {
                        deleteExecutor.execute {
                            if (!isEngineAttached.get() || isDestroyed) {
                                return@execute
                            }
                            val deleted = runCatching {
                                DocumentsContract.deleteDocument(contentResolver, parsedDocUri)
                            }.getOrDefault(false)
                            runOnUiThread {
                                if (isEngineAttached.get() && !isDestroyed) {
                                    result.success(deleted)
                                }
                            }
                        }
                    } catch (e: RejectedExecutionException) {
                        result.error(
                            "SAF_EXECUTOR_SHUTDOWN",
                            e.message ?: "Executor is shut down",
                            null,
                        )
                    }
                    return@setMethodCallHandler
                }

                val isStreamFromFile = call.method == "writeFileToTree"
                if (call.method != "writeDocumentToTree" && !isStreamFromFile) {
                    result.notImplemented()
                    return@setMethodCallHandler
                }

                val treeUriRaw = call.argument<String>("treeUri")
                val safeFileName = call.argument<String>("fileName")?.trim()
                val mimeType = call.argument<String>("mimeType")?.trim()
                val bytes = if (isStreamFromFile) null else call.argument<ByteArray>("bytes")
                val sourceFilePath = if (isStreamFromFile) {
                    call.argument<String>("sourceFilePath")?.trim()
                } else {
                    null
                }
                val parsedTreeUri = treeUriRaw?.let { runCatching { Uri.parse(it) }.getOrNull() }

                val invalidPayload = if (isStreamFromFile) {
                    sourceFilePath.isNullOrEmpty()
                } else {
                    bytes == null || bytes.isEmpty() || bytes.size > MAX_INLINE_WRITE_BYTES
                }
                if (treeUriRaw.isNullOrBlank() ||
                    parsedTreeUri == null ||
                    parsedTreeUri.scheme != "content" ||
                    !runCatching {
                        DocumentsContract.isTreeUri(parsedTreeUri)
                    }.getOrDefault(false) ||
                    safeFileName == null ||
                    !isValidFileName(safeFileName) ||
                    mimeType.isNullOrEmpty() ||
                    !MIME_TYPE_REGEX.matches(mimeType) ||
                    invalidPayload
                ) {
                    result.error(
                        "INVALID_ARGS",
                        "Invalid treeUri, fileName, mimeType, or payload",
                        null,
                    )
                    return@setMethodCallHandler
                }

                try {
                    ioExecutor.execute {
                        if (!isEngineAttached.get() || isDestroyed) {
                            return@execute
                        }
                        var createdUri: Uri? = null
                        try {
                            val sourceFile = if (isStreamFromFile) {
                                resolveAllowedSourceFile(sourceFilePath!!)
                            } else {
                                null
                            }
                            if (Thread.currentThread().isInterrupted ||
                                !isEngineAttached.get() ||
                                isDestroyed
                            ) {
                                throw InterruptedIOException("SAF export cancelled")
                            }
                            val treeDocId = DocumentsContract.getTreeDocumentId(parsedTreeUri)
                            val parentUri = DocumentsContract.buildDocumentUriUsingTree(
                                parsedTreeUri,
                                treeDocId,
                            )
                            val targetUri = DocumentsContract.createDocument(
                                contentResolver,
                                parentUri,
                                mimeType,
                                safeFileName,
                            ) ?: throw IOException("Failed to create SAF document: $safeFileName")
                            createdUri = targetUri

                            val outputStream = try {
                                contentResolver.openOutputStream(targetUri, "wt")
                            } catch (_: UnsupportedOperationException) {
                                contentResolver.openOutputStream(targetUri, "w")
                            } catch (_: IllegalArgumentException) {
                                contentResolver.openOutputStream(targetUri, "w")
                            } ?: throw IOException("Failed to open SAF output stream: $targetUri")

                            outputStream.use { output ->
                                if (sourceFile != null) {
                                    val buffer = ByteArray(64 * 1024)
                                    FileInputStream(sourceFile).use { input ->
                                        while (true) {
                                            if (Thread.currentThread().isInterrupted ||
                                                !isEngineAttached.get() ||
                                                isDestroyed
                                            ) {
                                                throw InterruptedIOException("SAF export cancelled")
                                            }
                                            val read = input.read(buffer)
                                            if (read < 0) break
                                            if (read > 0) {
                                                output.write(buffer, 0, read)
                                            }
                                        }
                                    }
                                } else {
                                    if (Thread.currentThread().isInterrupted ||
                                        !isEngineAttached.get() ||
                                        isDestroyed
                                    ) {
                                        throw InterruptedIOException("SAF export cancelled")
                                    }
                                    output.write(bytes!!)
                                }
                                output.flush()
                            }

                            runOnUiThread {
                                if (isEngineAttached.get() && !isDestroyed) {
                                    result.success(targetUri.toString())
                                }
                            }
                        } catch (e: Exception) {
                            createdUri?.let { orphanUri ->
                                val wasInterrupted = Thread.interrupted()
                                try {
                                    DocumentsContract.deleteDocument(contentResolver, orphanUri)
                                } catch (_: Exception) {
                                } finally {
                                    if (wasInterrupted) {
                                        Thread.currentThread().interrupt()
                                    }
                                }
                            }
                            runOnUiThread {
                                if (isEngineAttached.get() && !isDestroyed) {
                                    result.error(
                                        "SAF_EXPORT_FAILED",
                                        e.message ?: e.javaClass.simpleName,
                                        null,
                                    )
                                }
                            }
                        }
                    }
                } catch (e: RejectedExecutionException) {
                    result.error(
                        "SAF_EXECUTOR_SHUTDOWN",
                        e.message ?: "Executor is shut down",
                        null,
                    )
                }
            }
        }
    }

    private fun isValidFileName(fileName: String?): Boolean {
        if (fileName.isNullOrEmpty() || fileName.length > MAX_FILE_NAME_LENGTH) {
            return false
        }
        if (fileName == "." || fileName == ".." || fileName.endsWith('.')) {
            return false
        }
        return fileName.none { ch ->
            ch.code < 0x20 || ch.code == 0x7F || ch in INVALID_FILE_NAME_CHARS
        }
    }

    private fun isSymbolicLink(file: File): Boolean {
        return try {
            OsConstants.S_ISLNK(Os.lstat(file.path).st_mode)
        } catch (_: ErrnoException) {
            false
        }
    }

    private fun resolveAllowedSourceFile(sourceFilePath: String): File {
        val rawSource = File(sourceFilePath)
        if (!rawSource.isAbsolute) {
            throw SecurityException("Source file path must be absolute")
        }
        if (isSymbolicLink(rawSource)) {
            throw SecurityException("Source file must not be a symbolic link")
        }
        val allowedRoot = File(filesDir, GENERATED_IMAGES_DIR).canonicalFile
        val canonicalSource = rawSource.canonicalFile
        val allowedPrefix = allowedRoot.path + File.separator
        if (!canonicalSource.path.startsWith(allowedPrefix)) {
            throw SecurityException("Source file is outside allowed directory")
        }
        if (!canonicalSource.exists() || !canonicalSource.isFile || canonicalSource.length() <= 0L) {
            throw IOException("Source file is missing or empty: ${canonicalSource.name}")
        }
        return canonicalSource
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        isEngineAttached.set(false)
        safExportChannel?.setMethodCallHandler(null)
        safExportChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        isEngineAttached.set(false)
        ioExecutor.shutdownNow()
        deleteExecutor.shutdownNow()
        super.onDestroy()
    }
}
