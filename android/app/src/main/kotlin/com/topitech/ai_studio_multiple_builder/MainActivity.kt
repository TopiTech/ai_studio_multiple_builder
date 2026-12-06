package com.topitech.ai_studio_multiple_builder

import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val SAF_EXPORT_CHANNEL =
            "com.topitech.ai_studio_multiple_builder/saf_export"
    }

    private val ioExecutor: ExecutorService = Executors.newSingleThreadExecutor()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            SAF_EXPORT_CHANNEL,
        ).setMethodCallHandler { call, result ->
            if (call.method != "writeDocumentToTree") {
                result.notImplemented()
                return@setMethodCallHandler
            }

            val treeUriRaw = call.argument<String>("treeUri")
            val fileName = call.argument<String>("fileName")
            val mimeType = call.argument<String>("mimeType") ?: "application/octet-stream"
            val bytes = call.argument<ByteArray>("bytes")

            if (treeUriRaw.isNullOrBlank() || fileName.isNullOrBlank() || bytes == null) {
                result.error("INVALID_ARGS", "Missing treeUri, fileName, or bytes", null)
                return@setMethodCallHandler
            }

            ioExecutor.execute {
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
                        fileName,
                    ) ?: throw IOException("Failed to create SAF document: $fileName")

                    contentResolver.openOutputStream(targetUri, "w")?.use { output ->
                        output.write(bytes)
                        output.flush()
                    } ?: throw IOException("Failed to open SAF output stream: $targetUri")

                    runOnUiThread { result.success(targetUri.toString()) }
                } catch (e: Exception) {
                    runOnUiThread {
                        result.error(
                            "SAF_EXPORT_FAILED",
                            e.message ?: e.javaClass.simpleName,
                            null,
                        )
                    }
                }
            }
        }
    }

    override fun onDestroy() {
        ioExecutor.shutdownNow()
        super.onDestroy()
    }
}
