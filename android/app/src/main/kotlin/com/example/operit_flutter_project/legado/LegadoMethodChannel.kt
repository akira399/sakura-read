package com.example.operit_flutter_project.legado

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * MethodChannel bridge exposing the native Kotlin Legado 3.0 engine to Dart.
 */
object LegadoMethodChannel {
    private const val CHANNEL = "sakuraread/legado_engine"
    private val executor = Executors.newCachedThreadPool()
    private val mainHandler = Handler(Looper.getMainLooper())

    fun register(context: Context, messenger: BinaryMessenger) {
        LegadoRuntimeStore.init(context)
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            executor.execute {
                try {
                    val value: Any? = when (call.method) {
                        "ping" -> "ok"
                        "search" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val key = call.argument<String>("key") ?: ""
                            val page = call.argument<Int>("page") ?: 1
                            LegadoWebBook.search(sourceJson, key, page)
                        }
                        "evalExploreUrl" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            LegadoWebBook.evalExploreUrl(sourceJson)
                        }
                        "explore" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val exploreUrl = call.argument<String>("exploreUrl") ?: ""
                            val page = call.argument<Int>("page") ?: 1
                            LegadoWebBook.explore(sourceJson, exploreUrl, page)
                        }
                        "getBookInfo" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val bookUrl = call.argument<String>("bookUrl") ?: ""
                            LegadoWebBook.getBookInfo(sourceJson, bookUrl)
                        }
                        "getContent" -> {
                            val sourceJson = call.argument<String>("sourceJson") ?: "{}"
                            val chapterUrl = call.argument<String>("chapterUrl") ?: ""
                            val nextChapterUrl = call.argument<String>("nextChapterUrl") ?: ""
                            LegadoWebBook.getContent(sourceJson, chapterUrl, nextChapterUrl)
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
                } catch (e: Exception) {
                    mainHandler.post {
                        result.error("legado_engine_error", e.message ?: e.toString(), null)
                    }
                }
            }
        }
    }
}
