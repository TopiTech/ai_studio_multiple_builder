package com.topitech.ai_studio_multiple_builder

import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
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
                if (call.method != "writeDocumentToTree") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }

                val treeUriRaw = call.argument<String>("treeUri")
                val safeFileName = call.argument<String>("fileName")?.trim()
                val mimeType = call.argument<String>("mimeType")?.trim()?.ifEmpty { null }
                    ?: "application/octet-stream"
                val bytes = call.argument<ByteArray>("bytes")

                if (treeUriRaw.isNullOrBlank() ||
                    safeFileName.isNullOrEmpty() ||
                    safeFileName == "." ||
                    safeFileName == ".." ||
                    safeFileName.contains('/') ||
                    safeFileName.contains('\\') ||
                    safeFileName.any { it.code < 0x20 || it.code == 0x7F } ||
                    bytes == null
                ) {
                    result.error("INVALID_ARGS", "Invalid treeUri, fileName, or bytes", null)
                    return@setMethodCallHandler
                }

                try {
                    ioExecutor.execute {
                        var createdUri: Uri? = null
                        try {
                            val treeUri = Uri.parse(treeUriRaw)
                            val treeDocId = DocumentsContract.getTreeDocumentId(treeUri)
                            val parentUri = DocumentsContract.buildDocumentUriUsingTree(
                                treeUri,
                                treeDocId,
                            )
                            val targetUri = DocumentsContract.createDocument(
                                contentResolver,
                                parentUri,
                                mimeType,
                                safeFileName,
                            ) ?: throw IOException("Failed to create SAF document: $safeFileName")
                            createdUri = targetUri

                            contentResolver.openOutputStream(targetUri, "w")?.use { output ->
                                output.write(bytes)
                                output.flush()
                            } ?: throw IOException("Failed to open SAF output stream: $targetUri")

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
