package com.example.operit_flutter_project

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.util.UUID
import java.util.concurrent.Executors

/**
 * Native Android PDF rendering engine backed by [android.graphics.pdf.PdfRenderer].
 *
 * Streams pages directly through [ParcelFileDescriptor] without reading entire
 * multi-hundred-MB PDF files into Dart heap memory, and serializes all renderer
 * calls on a single background thread as required by [PdfRenderer].
 */
object PdfEngineChannel {
    private const val CHANNEL = "sakuraread/pdf_engine"
    private const val MAX_OPEN_DOCS = 2

    private val executor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val openDocs = LinkedHashMap<String, OpenDoc>(4, 0.75f, true)

    private data class OpenDoc(
        val path: String,
        val pfd: ParcelFileDescriptor,
        val renderer: PdfRenderer,
    ) {
        fun closeQuietly() {
            try {
                renderer.close()
            } catch (_: Exception) {
            }
            try {
                pfd.close()
            } catch (_: Exception) {
            }
        }
    }

    fun register(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "inspect" -> {
                    val path = call.argument<String>("path") ?: ""
                    val coverOutPath = call.argument<String>("coverOutPath")
                    executor.execute {
                        try {
                            val info = inspectPdf(path, coverOutPath)
                            mainHandler.post { result.success(info) }
                        } catch (e: Exception) {
                            mainHandler.post {
                                result.error("pdf_inspect_error", e.message ?: e.toString(), null)
                            }
                        }
                    }
                }

                "openDocument" -> {
                    val path = call.argument<String>("path") ?: ""
                    executor.execute {
                        try {
                            val res = openPdf(path)
                            mainHandler.post { result.success(res) }
                        } catch (e: Exception) {
                            mainHandler.post {
                                result.error("pdf_open_error", e.message ?: e.toString(), null)
                            }
                        }
                    }
                }

                "renderPage" -> {
                    val docId = call.argument<String>("docId") ?: ""
                    val pageIndex = call.argument<Int>("pageIndex") ?: 0
                    val targetWidth = call.argument<Int>("targetWidth") ?: 1080
                    val quality = call.argument<Int>("quality") ?: 86
                    executor.execute {
                        try {
                            val res = renderPageInternal(docId, pageIndex, targetWidth, quality)
                            mainHandler.post { result.success(res) }
                        } catch (e: Exception) {
                            mainHandler.post {
                                result.error("pdf_render_error", e.message ?: e.toString(), null)
                            }
                        }
                    }
                }

                "closeDocument" -> {
                    val docId = call.argument<String>("docId") ?: ""
                    executor.execute {
                        synchronized(openDocs) {
                            openDocs.remove(docId)?.closeQuietly()
                        }
                        mainHandler.post { result.success(true) }
                    }
                }

                else -> result.notImplemented()
            }
        }
    }

    private fun openRaw(path: String): OpenDoc {
        val file = File(path)
        if (!file.exists() || !file.isFile) {
            throw IllegalArgumentException("PDF 文件不存在：$path")
        }
        val pfd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
        return try {
            val renderer = PdfRenderer(pfd)
            OpenDoc(path = path, pfd = pfd, renderer = renderer)
        } catch (e: Exception) {
            try {
                pfd.close()
            } catch (_: Exception) {
            }
            throw e
        }
    }

    private fun inspectPdf(path: String, coverOutPath: String?): Map<String, Any> {
        val doc = openRaw(path)
        var coverSaved = false
        try {
            val pageCount = doc.renderer.pageCount
            if (pageCount > 0 && !coverOutPath.isNullOrBlank()) {
                try {
                    val rendered = renderBitmap(doc.renderer, 0, targetWidth = 540)
                    val outFile = File(coverOutPath)
                    outFile.parentFile?.mkdirs()
                    FileOutputStream(outFile).use { fos ->
                        rendered.bitmap.compress(Bitmap.CompressFormat.JPEG, 88, fos)
                    }
                    rendered.bitmap.recycle()
                    coverSaved = outFile.exists() && outFile.length() > 0
                } catch (_: Exception) {
                    coverSaved = false
                }
            }
            return mapOf(
                "pageCount" to pageCount,
                "coverSaved" to coverSaved,
            )
        } finally {
            doc.closeQuietly()
        }
    }

    private fun openPdf(path: String): Map<String, Any> {
        val doc = openRaw(path)
        val docId = UUID.randomUUID().toString()
        synchronized(openDocs) {
            while (openDocs.size >= MAX_OPEN_DOCS) {
                val eldestKey = openDocs.keys.firstOrNull() ?: break
                openDocs.remove(eldestKey)?.closeQuietly()
            }
            openDocs[docId] = doc
        }
        return mapOf(
            "docId" to docId,
            "pageCount" to doc.renderer.pageCount,
        )
    }

    private data class RenderedBitmap(
        val bitmap: Bitmap,
        val width: Int,
        val height: Int,
        val pageWidthPt: Int,
        val pageHeightPt: Int,
    )

    private fun renderBitmap(
        renderer: PdfRenderer,
        pageIndex: Int,
        targetWidth: Int,
    ): RenderedBitmap {
        if (pageIndex < 0 || pageIndex >= renderer.pageCount) {
            throw IndexOutOfBoundsException("页码超出范围：$pageIndex / ${renderer.pageCount}")
        }
        val safeWidth = targetWidth.coerceIn(160, 2200)
        val page = renderer.openPage(pageIndex)
        return try {
            val pw = page.width.coerceAtLeast(1)
            val ph = page.height.coerceAtLeast(1)
            val scale = safeWidth.toFloat() / pw.toFloat()
            val bmpW = safeWidth
            val bmpH = (ph.toFloat() * scale).toInt().coerceIn(1, 3600)
            val bitmap = Bitmap.createBitmap(bmpW, bmpH, Bitmap.Config.ARGB_8888)
            val canvas = Canvas(bitmap)
            canvas.drawColor(Color.WHITE)
            page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
            RenderedBitmap(
                bitmap = bitmap,
                width = bmpW,
                height = bmpH,
                pageWidthPt = pw,
                pageHeightPt = ph,
            )
        } finally {
            page.close()
        }
    }

    private fun renderPageInternal(
        docId: String,
        pageIndex: Int,
        targetWidth: Int,
        quality: Int,
    ): Map<String, Any> {
        val doc = synchronized(openDocs) { openDocs[docId] }
            ?: throw IllegalStateException("PDF 文档句柄已关闭")
        val rendered = renderBitmap(doc.renderer, pageIndex, targetWidth)
        try {
            val out = ByteArrayOutputStream(64 * 1024)
            rendered.bitmap.compress(Bitmap.CompressFormat.JPEG, quality.coerceIn(60, 95), out)
            return mapOf(
                "bytes" to out.toByteArray(),
                "width" to rendered.width,
                "height" to rendered.height,
                "pageWidthPt" to rendered.pageWidthPt,
                "pageHeightPt" to rendered.pageHeightPt,
            )
        } finally {
            rendered.bitmap.recycle()
        }
    }
}
