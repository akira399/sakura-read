package com.example.operit_flutter_project.legado

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadFactory
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * MethodChannel bridge exposing the native Kotlin Legado 3.0 engine to Dart.
 */
object LegadoMethodChannel {
    private const val CHANNEL = "sakuraread/legado_engine"
    private val threadCounter = AtomicInteger(1)

    // Allow up to 128 concurrent I/O-bound workers for book-source search while
    // reclaiming idle core threads after 30s so memory stays low at rest.
    // Note: Java ThreadPoolExecutor only scales past corePoolSize once the queue
    // fills, so we set corePoolSize == maximumPoolSize with allowCoreThreadTimeOut(true).
    private val executor = ThreadPoolExecutor(
        128,
        128,
        30L,
        TimeUnit.SECONDS,
        LinkedBlockingQueue(2048),
        ThreadFactory { runnable ->
            Thread(runnable, "legado-worker-${threadCounter.getAndIncrement()}").apply {
                isDaemon = true
            }
        }
    ).apply {
        allowCoreThreadTimeOut(true)
    }
    private val mainHandler = Handler(Looper.getMainLooper())

    fun register(context: Context, messenger: BinaryMessenger) {
        LegadoRuntimeStore.init(context)
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            if (call.method == "cancelGroup") {
                val group = call.argument<String>("cancelGroup") ?: ""
                if (group.isNotEmpty()) {
                    LegadoHttpClient.cancelGroup(group)
                }
                result.success(true)
                return@setMethodCallHandler
            }
            try {
                executor.execute {
                    try {
                        val value: Any? = when (call.method) {
                        "ping" -> "ok"
                        "search" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val key = call.argument<String>("key") ?: ""
                            val page = call.argument<Int>("page") ?: 1
                            val timeoutMs = call.argument<Int>("timeoutMs") ?: 12000
                            val cancelGroup = call.argument<String>("cancelGroup") ?: ""
                            LegadoWebBook.search(
                                sourceJson,
                                key,
                                page,
                                timeoutMs = timeoutMs,
                                cancelGroup = cancelGroup
                            )
                        }
                        "evalExploreUrl" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            LegadoWebBook.evalExploreUrl(sourceJson)
                        }
                        "explore" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val exploreUrl = call.argument<String>("exploreUrl") ?: ""
                            val page = call.argument<Int>("page") ?: 1
                            val timeoutMs = call.argument<Int>("timeoutMs") ?: 12000
                            val cancelGroup = call.argument<String>("cancelGroup") ?: ""
                            LegadoWebBook.explore(
                                sourceJson,
                                exploreUrl,
                                page,
                                timeoutMs = timeoutMs,
                                cancelGroup = cancelGroup
                            )
                        }
                        "getBookInfo" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val bookUrl = call.argument<String>("bookUrl") ?: ""
                            val bookJson = call.argument<String>("bookJson")
                            val timeoutMs = call.argument<Int>("timeoutMs") ?: 20000
                            val maxTocPages = call.argument<Int>("maxTocPages") ?: 30
                            val cancelGroup = call.argument<String>("cancelGroup") ?: ""
                            LegadoWebBook.getBookInfo(
                                sourceJson,
                                bookUrl,
                                bookJson,
                                timeoutMs = timeoutMs,
                                maxTocPages = maxTocPages,
                                cancelGroup = cancelGroup
                            )
                        }
                        "getContent" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val chapterUrl = call.argument<String>("chapterUrl") ?: ""
                            val nextChapterUrl = call.argument<String>("nextChapterUrl") ?: ""
                            val bookJson = call.argument<String>("bookJson")
                            val chapterJson = call.argument<String>("chapterJson")
                            LegadoWebBook.getContent(sourceJson, chapterUrl, nextChapterUrl, bookJson, chapterJson)
                        }
                        "getAudioTrack" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val chapterUrl = call.argument<String>("chapterUrl") ?: ""
                            val bookJson = call.argument<String>("bookJson")
                            val chapterJson = call.argument<String>("chapterJson")
                            LegadoWebBook.getContent(sourceJson, chapterUrl, "", bookJson, chapterJson)
                        }
                        "fetchImageBytes" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val imageUrl = call.argument<String>("imageUrl") ?: ""
                            val refererUrl = call.argument<String>("refererUrl") ?: ""
                            if (imageUrl.isNotBlank()) {
                                LegadoWebBook.fetchImageBytes(sourceJson, imageUrl, refererUrl)
                            } else {
                                ByteArray(0)
                            }
                        }
                        "setCookie" -> {
                            val url = call.argument<String>("url") ?: ""
                            val cookie = call.argument<String>("cookie") ?: ""
                            if (url.isNotEmpty()) LegadoHttpClient.setCookie(url, cookie)
                            true
                        }
                        "getCookie" -> {
                            val url = call.argument<String>("url") ?: ""
                            if (url.isNotEmpty()) LegadoHttpClient.pullWebViewCookie(url) else ""
                        }
                        "removeCookie" -> {
                            val url = call.argument<String>("url") ?: ""
                            if (url.isNotEmpty()) LegadoHttpClient.removeCookie(url)
                            true
                        }
                        "runLoginAction" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val actionJs = call.argument<String>("actionJs") ?: ""
                            val loginInfoJson = call.argument<String>("loginInfoJson")
                            LegadoWebBook.runLoginAction(sourceJson, actionJs, loginInfoJson)
                        }
                        "getReview" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val reviewUrl = call.argument<String>("reviewUrl") ?: ""
                            LegadoWebBook.getReview(sourceJson, reviewUrl)
                        }
                        "evalDictRule" -> {
                            val ruleJson = call.argument<String>("ruleJson") ?: "{}"
                            val word = call.argument<String>("word") ?: ""
                            LegadoWebBook.evalDictRule(ruleJson, word)
                        }
                        "fetchRssArticles" -> {
                            val rssSourceJson = call.argument<String>("rssSourceJson") ?: "{}"
                            val sortUrl = call.argument<String>("sortUrl") ?: ""
                            val page = call.argument<Int>("page") ?: 1
                            LegadoWebBook.fetchRssArticles(rssSourceJson, sortUrl, page)
                        }
                        "fetchRssContent" -> {
                            val rssSourceJson = call.argument<String>("rssSourceJson") ?: "{}"
                            val articleUrl = call.argument<String>("articleUrl") ?: ""
                            LegadoWebBook.fetchRssContent(rssSourceJson, articleUrl)
                        }
                        "debugSource" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val key = call.argument<String>("key") ?: "斗破苍穹"
                            LegadoWebBook.debugSource(sourceJson, key)
                        }
                        "setToastsSuppressed" -> {
                            val suppressed = call.argument<Boolean>("suppressed") ?: false
                            LegadoRuntimeStore.setToastsSuppressed(suppressed)
                            true
                        }
                        else -> {
                            mainHandler.post { result.notImplemented() }
                            return@execute
                        }
                    }
                        mainHandler.post { result.success(value) }
                    } catch (t: Throwable) {
                        mainHandler.post {
                            result.error("legado_engine_error", t.message ?: t.toString(), null)
                        }
                    }
                }
            } catch (_: RejectedExecutionException) {
                mainHandler.post {
                    result.error("legado_busy", "书源引擎任务队列已满，请稍后再试", null)
                }
            }
        }
    }
}
