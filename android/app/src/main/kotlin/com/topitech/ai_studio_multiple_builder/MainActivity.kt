package com.topitech.ai_studio_multiple_builder

import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    companion object {
        private const val SAF_EXPORT_CHANNEL =
            "com.topitech.ai_studio_multiple_builder/saf_export"
    }

    private val ioExecutor: ExecutorService = Executors.newSingleThreadExecutor()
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
                        parsedDocUri.scheme != "content"
                    ) {
                        result.error("INVALID_ARGS", "Invalid documentUri", null)
                        return@setMethodCallHandler
                    }
                    try {
                        ioExecutor.execute {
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
                val mimeType = call.argument<String>("mimeType")?.trim()?.ifEmpty { null }
                    ?: "application/octet-stream"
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
                    bytes == null || bytes.isEmpty()
                }
                if (treeUriRaw.isNullOrBlank() ||
                    parsedTreeUri == null ||
                    parsedTreeUri.scheme != "content" ||
                    safeFileName.isNullOrEmpty() ||
                    safeFileName == "." ||
                    safeFileName == ".." ||
                    safeFileName.contains('/') ||
                    safeFileName.contains('\\') ||
                    safeFileName.any { it.code < 0x20 || it.code == 0x7F } ||
                    invalidPayload
                ) {
                    result.error("INVALID_ARGS", "Invalid treeUri, fileName, or payload", null)
                    return@setMethodCallHandler
                }

                try {
                    ioExecutor.execute {
                        var createdUri: Uri? = null
                        try {
                            val sourceFile = if (isStreamFromFile) {
                                File(sourceFilePath!!).also { f ->
                                    if (!f.exists() || !f.isFile || f.length() <= 0L) {
                                        throw IOException("Source file is missing or empty: ${f.name}")
                                    }
                                }
                            } else {
                                null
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
                                    FileInputStream(sourceFile).use { input ->
                                        input.copyTo(output, bufferSize = 64 * 1024)
                                    }
                                } else {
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
                                try {
                                    DocumentsContract.deleteDocument(contentResolver, orphanUri)
                                } catch (_: Exception) {}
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

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        isEngineAttached.set(false)
        safExportChannel?.setMethodCallHandler(null)
        safExportChannel = null
        super.cleanUpFlutterEngine(flutterEngine)
    }

    override fun onDestroy() {
        isEngineAttached.set(false)
        ioExecutor.shutdownNow()
        super.onDestroy()
    }
}
