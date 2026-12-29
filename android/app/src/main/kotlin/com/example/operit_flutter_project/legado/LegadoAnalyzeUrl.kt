package com.example.operit_flutter_project.legado

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import com.google.gson.JsonArray
import com.google.gson.JsonElement
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.google.gson.JsonPrimitive
import com.google.gson.stream.JsonReader
import okhttp3.Call
import okhttp3.ConnectionPool
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.Dispatcher
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.ResponseBody
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.StringReader
import java.net.URI
import java.net.URLEncoder
import java.nio.charset.Charset
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import javax.net.ssl.SSLContext
import javax.net.ssl.TrustManager
import javax.net.ssl.X509TrustManager

data class LegadoHttpResponse(
    val url: String,
    val body: String,
    val statusCode: Int,
    val headers: Map<String, String>
)

data class ParsedUrlRequest(
    val url: String,
    val method: String = "GET",
    val body: String? = null,
    val headers: MutableMap<String, String> = linkedMapOf(),
    val charset: String? = null,
    val useWebView: Boolean = false,
    val webJs: String? = null,
    val sourceRegex: String? = null,
    val retry: Int = 0,
    val type: String? = null
)

/**
 * Persistent Cookie store + OkHttp3 client + headless WebView fetcher matching Legado 3.0.
 */
object LegadoHttpClient {
    const val DEFAULT_UA =
        "Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36"

    private const val MAX_RESPONSE_BYTES = 4 * 1024 * 1024
    private val webViewSemaphore = Semaphore(1)

    private fun readBodyBounded(
        body: ResponseBody?,
        maxBytes: Int = MAX_RESPONSE_BYTES
    ): ByteArray {
        if (body == null) return ByteArray(0)
        return body.byteStream().use { input ->
            val out = ByteArrayOutputStream()
            val buf = ByteArray(8192)
            var total = 0
            while (total < maxBytes) {
                val read = input.read(buf, 0, minOf(buf.size, maxBytes - total))
                if (read <= 0) break
                out.write(buf, 0, read)
                total += read
            }
            out.toByteArray()
        }
    }

    private val cookieCache = ConcurrentHashMap<String, String>()
    private val lastRequestAt = ConcurrentHashMap<String, Long>()
    private val activeGroupCalls = ConcurrentHashMap<String, MutableSet<Call>>()
    private val cancelledGroups = ConcurrentHashMap.newKeySet<String>()
    private var appContext: Context? = null

    fun cancelGroup(group: String) {
        if (group.isEmpty()) return
        cancelledGroups.add(group)
        val calls = activeGroupCalls.remove(group)
        if (calls != null) {
            synchronized(calls) {
                for (call in calls) {
                    try {
                        call.cancel()
                    } catch (_: Throwable) {
                    }
                }
                calls.clear()
            }
        }
        // Keep cancelledGroups bounded so old group IDs don't accumulate forever.
        if (cancelledGroups.size > 256) {
            cancelledGroups.clear()
            cancelledGroups.add(group)
        }
    }

    fun isGroupCancelled(group: String): Boolean =
        group.isNotEmpty() && cancelledGroups.contains(group)

    fun init(context: Context) {
        appContext = context.applicationContext
        val prefs = context.getSharedPreferences("legado_cookies", Context.MODE_PRIVATE)
        for ((k, v) in prefs.all) {
            if (v is String) cookieCache[k] = v
        }
    }

    fun getCookie(url: String): String {
        val host = hostOf(url)
        if (host.isEmpty()) return ""
        return cookieCache[host] ?: ""
    }

    fun setCookie(url: String, cookie: String) {
        val host = hostOf(url)
        if (host.isEmpty()) return
        cookieCache[host] = cookie
        appContext?.getSharedPreferences("legado_cookies", Context.MODE_PRIVATE)
            ?.edit()?.putString(host, cookie)?.apply()
        try {
            val cm = CookieManager.getInstance()
            for (part in cookie.split(';')) {
                val p = part.trim()
                if (p.contains('=')) {
                    cm.setCookie(url, p)
                }
            }
            cm.flush()
        } catch (_: Throwable) {
        }
    }

    /**
     * Pull cookies (including HttpOnly) from Android WebView CookieManager into
     * the native OkHttp cookie cache and return the merged cookie header.
     */
    fun pullWebViewCookie(url: String): String {
        try {
            val wvCookie = CookieManager.getInstance().getCookie(url)?.trim() ?: ""
            if (wvCookie.isNotEmpty()) {
                replaceCookie(url, wvCookie)
            }
        } catch (_: Throwable) {
        }
        return getCookie(url)
    }

    fun replaceCookie(url: String, cookie: String) {
        val existing = parseCookieMap(getCookie(url))
        val incoming = parseCookieMap(cookie)
        existing.putAll(incoming)
        val merged = existing.entries.joinToString("; ") { "${it.key}=${it.value}" }
        setCookie(url, merged)
    }

    fun removeCookie(url: String) {
        val host = hostOf(url)
        if (host.isEmpty()) return
        cookieCache.remove(host)
        appContext?.getSharedPreferences("legado_cookies", Context.MODE_PRIVATE)
            ?.edit()?.remove(host)?.apply()
        try {
            val cm = CookieManager.getInstance()
            val raw = cm.getCookie(url) ?: ""
            for (part in raw.split(';')) {
                val eq = part.indexOf('=')
                if (eq > 0) {
                    val name = part.substring(0, eq).trim()
                    if (name.isNotEmpty()) {
                        cm.setCookie(url, "$name=; Max-Age=0; path=/")
                    }
                }
            }
            cm.flush()
        } catch (_: Throwable) {
        }
    }

    private fun throttleIfNeeded(sourceKey: String, concurrentRate: String?) {
        val spec = concurrentRate?.trim() ?: return
        if (spec.isEmpty() || sourceKey.isEmpty()) return
        val intervalMs: Long = try {
            if (spec.contains('/')) {
                val parts = spec.split('/')
                val n = parts[0].trim().toLong().coerceAtLeast(1L)
                val m = parts[1].trim().toLong().coerceAtLeast(1L)
                if (m >= 100L) m / n else (m * 1000L) / n
            } else {
                spec.toLong().coerceAtLeast(0L)
            }
        } catch (_: Exception) {
            return
        }
        if (intervalMs <= 0L) return
        val waitMs = synchronized(lastRequestAt) {
            val now = System.currentTimeMillis()
            val prev = lastRequestAt[sourceKey] ?: 0L
            val delta = intervalMs - (now - prev)
            if (delta > 0L) {
                val capped = delta.coerceAtMost(5000L)
                lastRequestAt[sourceKey] = now + capped
                capped
            } else {
                lastRequestAt[sourceKey] = now
                0L
            }
        }
        if (waitMs > 0L) {
            try {
                Thread.sleep(waitMs)
            } catch (_: InterruptedException) {
            }
        }
    }

    private fun parseCookieMap(raw: String): LinkedHashMap<String, String> {
        val map = linkedMapOf<String, String>()
        for (part in raw.split(';')) {
            val eq = part.indexOf('=')
            if (eq > 0) {
                val k = part.substring(0, eq).trim()
                val v = part.substring(eq + 1).trim()
                if (k.isNotEmpty()) map[k] = v
            }
        }
        return map
    }

    private fun hostOf(url: String): String {
        return try {
            URI(url).host?.lowercase() ?: url.lowercase()
        } catch (_: Exception) {
            url.lowercase()
        }
    }

    private val cookieJar = object : CookieJar {
        override fun saveFromResponse(url: HttpUrl, cookies: List<Cookie>) {
            if (cookies.isEmpty()) return
            val existing = parseCookieMap(cookieCache[url.host.lowercase()] ?: "")
            for (c in cookies) {
                existing[c.name] = c.value
            }
            val merged = existing.entries.joinToString("; ") { "${it.key}=${it.value}" }
            setCookie(url.toString(), merged)
        }

        override fun loadForRequest(url: HttpUrl): List<Cookie> {
            val raw = cookieCache[url.host.lowercase()] ?: return emptyList()
            val out = mutableListOf<Cookie>()
            for ((k, v) in parseCookieMap(raw)) {
                try {
                    out.add(
                        Cookie.Builder()
                            .name(k)
                            .value(v)
                            .domain(url.host)
                            .path("/")
                            .build()
                    )
                } catch (_: Exception) {
                }
            }
            return out
        }
    }

    val client: OkHttpClient by lazy {
        val trustAll = arrayOf<TrustManager>(object : X509TrustManager {
            override fun checkClientTrusted(chain: Array<out X509Certificate>?, authType: String?) {}
            override fun checkServerTrusted(chain: Array<out X509Certificate>?, authType: String?) {}
            override fun getAcceptedIssuers(): Array<X509Certificate> = arrayOf()
        })
        val ssl = SSLContext.getInstance("TLS").apply {
            init(null, trustAll, SecureRandom())
        }
        val dispatcher = Dispatcher().apply {
            maxRequests = 256
            maxRequestsPerHost = 16
        }
        OkHttpClient.Builder()
            .dispatcher(dispatcher)
            .connectionPool(ConnectionPool(64, 3, TimeUnit.MINUTES))
            .cookieJar(cookieJar)
            .connectTimeout(10, TimeUnit.SECONDS)
            .readTimeout(15, TimeUnit.SECONDS)
            .writeTimeout(15, TimeUnit.SECONDS)
            .callTimeout(25, TimeUnit.SECONDS)
            .followRedirects(true)
            .followSslRedirects(true)
            .sslSocketFactory(ssl.socketFactory, trustAll[0] as X509TrustManager)
            .hostnameVerifier { _, _ -> true }
            .build()
    }

    fun execute(
        req: ParsedUrlRequest,
        sourceKey: String = "",
        concurrentRate: String? = null,
        timeoutMs: Int = 0,
        cancelGroup: String = ""
    ): LegadoHttpResponse {
        if (isGroupCancelled(cancelGroup)) {
            throw java.io.IOException("Cancelled")
        }
        if (req.useWebView && appContext != null) {
            return executeWebView(req)
        }
        if (sourceKey.isNotEmpty() && !concurrentRate.isNullOrBlank()) {
            throttleIfNeeded(sourceKey, concurrentRate)
        }
        val effectiveClient = if (timeoutMs > 0) {
            val totalMs = timeoutMs.toLong().coerceIn(2000L, 60000L)
            val connectMs = minOf(totalMs, 8000L)
            client.newBuilder()
                .connectTimeout(connectMs, TimeUnit.MILLISECONDS)
                .readTimeout(totalMs, TimeUnit.MILLISECONDS)
                .writeTimeout(minOf(totalMs, 10000L), TimeUnit.MILLISECONDS)
                .callTimeout(totalMs, TimeUnit.MILLISECONDS)
                .build()
        } else {
            client
        }
        var lastError: Exception? = null
        val maxAttempts = (req.retry.coerceIn(0, 3)) + 1
        for (attempt in 1..maxAttempts) {
            if (isGroupCancelled(cancelGroup)) {
                throw java.io.IOException("Cancelled")
            }
            var trackedCall: Call? = null
            try {
                val builder = Request.Builder().url(req.url)
                if (req.headers.keys.none { it.equals("User-Agent", ignoreCase = true) }) {
                    builder.header("User-Agent", DEFAULT_UA)
                }
                for ((k, v) in req.headers) {
                    if (k.isNotBlank()) builder.header(k, v)
                }
                val method = req.method.uppercase()
                if (method == "POST" || method == "PUT" || method == "PATCH") {
                    val bodyStr = req.body ?: ""
                    val ct = req.headers.entries
                        .firstOrNull { it.key.equals("Content-Type", ignoreCase = true) }
                        ?.value
                        ?: if (bodyStr.trimStart().startsWith("{") || bodyStr.trimStart().startsWith("[")) {
                            "application/json; charset=UTF-8"
                        } else {
                            "application/x-www-form-urlencoded; charset=${req.charset ?: "UTF-8"}"
                        }
                    builder.method(method, bodyStr.toRequestBody(ct.toMediaTypeOrNull()))
                } else if (method == "HEAD") {
                    builder.head()
                } else {
                    builder.get()
                }

                val call = effectiveClient.newCall(builder.build())
                trackedCall = call
                if (cancelGroup.isNotEmpty()) {
                    val set = activeGroupCalls.computeIfAbsent(cancelGroup) {
                        java.util.Collections.synchronizedSet(mutableSetOf())
                    }
                    set.add(call)
                    if (isGroupCancelled(cancelGroup)) {
                        call.cancel()
                        throw java.io.IOException("Cancelled")
                    }
                }
                call.execute().use { resp ->
                    val bytes = readBodyBounded(resp.body)
                    val contentType = resp.header("Content-Type") ?: ""
                    val text = decodeBytesSmart(bytes, req.charset, contentType)
                    val headerMap = linkedMapOf<String, String>()
                    for (name in resp.headers.names()) {
                        headerMap[name] = resp.header(name) ?: ""
                    }
                    return LegadoHttpResponse(
                        url = resp.request.url.toString(),
                        body = text,
                        statusCode = resp.code,
                        headers = headerMap
                    )
                }
            } catch (e: Exception) {
                lastError = e
                if (isGroupCancelled(cancelGroup) || attempt >= maxAttempts) break
                try {
                    Thread.sleep(300L * attempt)
                } catch (_: InterruptedException) {
                    break
                }
            } finally {
                if (cancelGroup.isNotEmpty() && trackedCall != null) {
                    activeGroupCalls[cancelGroup]?.remove(trackedCall)
                }
            }
        }
        throw lastError ?: RuntimeException("HTTP request failed: ${req.url}")
    }

    /**
     * Fetch raw binary bytes (used for manga/comic pages with full source headers,
     * cookies, trust-all SSL, and per-image options JSON).
     */
    fun executeBytes(
        req: ParsedUrlRequest,
        maxBytes: Int = 15 * 1024 * 1024
    ): ByteArray {
        val builder = Request.Builder().url(req.url)
        if (req.headers.keys.none { it.equals("User-Agent", ignoreCase = true) }) {
            builder.header("User-Agent", DEFAULT_UA)
        }
        for ((k, v) in req.headers) {
            if (k.isNotBlank()) builder.header(k, v)
        }
        builder.get()
        return client.newCall(builder.build()).execute().use { resp ->
            if (!resp.isSuccessful) return@use ByteArray(0)
            readBodyBounded(resp.body, maxBytes)
        }
    }

    fun executeWebView(req: ParsedUrlRequest): LegadoHttpResponse {
        val ctx = appContext ?: throw IllegalStateException("Android Context not initialized")
        if (!webViewSemaphore.tryAcquire(12, TimeUnit.SECONDS)) {
            return LegadoHttpResponse(
                url = req.url,
                body = "",
                statusCode = 503,
                headers = emptyMap()
            )
        }
        val latch = CountDownLatch(1)
        var resultHtml = ""
        var finalUrl = req.url
        val handler = Handler(Looper.getMainLooper())
        var webView: WebView? = null

        try {
            handler.post {
                try {
                    val wv = WebView(ctx)
                    webView = wv
                    wv.settings.apply {
                        javaScriptEnabled = true
                        domStorageEnabled = true
                        loadsImagesAutomatically = false
                        blockNetworkImage = true
                        mixedContentMode = WebSettings.MIXED_CONTENT_ALWAYS_ALLOW
                        req.headers.entries
                            .firstOrNull { it.key.equals("User-Agent", ignoreCase = true) }
                            ?.value?.let { userAgentString = it }
                    }
                    val cookie = getCookie(req.url)
                    if (cookie.isNotEmpty()) {
                        CookieManager.getInstance().setCookie(req.url, cookie)
                    }
                    val sniffRegex = req.sourceRegex?.takeIf { it.isNotBlank() }?.let { pat ->
                        try {
                            Regex(pat)
                        } catch (_: Exception) {
                            null
                        }
                    }
                    wv.webViewClient = object : WebViewClient() {
                        @Volatile
                        private var finished = false

                        override fun shouldInterceptRequest(
                            view: WebView,
                            request: WebResourceRequest
                        ): WebResourceResponse? {
                            if (!finished && sniffRegex != null) {
                                val u = request.url?.toString() ?: ""
                                if (u.isNotEmpty() && sniffRegex.containsMatchIn(u)) {
                                    finished = true
                                    finalUrl = u
                                    resultHtml = u
                                    latch.countDown()
                                }
                            }
                            return super.shouldInterceptRequest(view, request)
                        }

                        override fun onPageFinished(view: WebView, url: String) {
                            if (finished) return
                            finalUrl = url
                            val js = if (!req.webJs.isNullOrBlank()) {
                                req.webJs
                            } else {
                                "document.documentElement.outerHTML"
                            }
                            view.postDelayed({
                                if (finished) return@postDelayed
                                finished = true
                                try {
                                    view.evaluateJavascript(js) { value ->
                                        try {
                                            resultHtml = decodeJsString(value)
                                            CookieManager.getInstance().getCookie(url)?.let { c ->
                                                if (c.isNotBlank()) setCookie(url, c)
                                            }
                                        } catch (_: Throwable) {
                                        } finally {
                                            latch.countDown()
                                        }
                                    }
                                } catch (_: Throwable) {
                                    latch.countDown()
                                }
                            }, 450L)
                        }
                    }
                    if (req.headers.isNotEmpty()) {
                        wv.loadUrl(req.url, req.headers)
                    } else {
                        wv.loadUrl(req.url)
                    }
                } catch (_: Throwable) {
                    latch.countDown()
                }
            }

            latch.await(22, TimeUnit.SECONDS)
        } finally {
            handler.post {
                try {
                    webView?.stopLoading()
                    webView?.destroy()
                } catch (_: Throwable) {
                }
            }
            webViewSemaphore.release()
        }
        return LegadoHttpResponse(
            url = finalUrl,
            body = resultHtml,
            statusCode = 200,
            headers = emptyMap()
        )
    }

    private fun decodeJsString(raw: String?): String {
        if (raw == null || raw == "null") return ""
        return try {
            val arr = org.json.JSONArray("[$raw]")
            arr.getString(0)
        } catch (_: Exception) {
            raw
        }
    }

    fun decodeBytesSmart(bytes: ByteArray, explicitCharset: String?, contentType: String): String {
        if (bytes.isEmpty()) return ""
        if (!explicitCharset.isNullOrBlank()) {
            val cs = resolveCharset(explicitCharset)
            if (cs != null) return String(bytes, cs)
        }
        // Check Content-Type header charset
        val headerMatch = Regex("""charset=([\w\-]+)""", RegexOption.IGNORE_CASE).find(contentType)
        if (headerMatch != null) {
            val cs = resolveCharset(headerMatch.groupValues[1])
            if (cs != null) return String(bytes, cs)
        }
        // Sniff HTML meta charset from first 2048 bytes
        val headAscii = String(bytes, 0, bytes.size.coerceAtMost(2048), Charsets.ISO_8859_1)
        val metaMatch = Regex("""<meta[^>]+charset=["']?([\w\-]+)""", RegexOption.IGNORE_CASE).find(headAscii)
        if (metaMatch != null) {
            val cs = resolveCharset(metaMatch.groupValues[1])
            if (cs != null) return String(bytes, cs)
        }
        // Fallback: try strict UTF-8, otherwise GB18030
        return try {
            val decoder = Charsets.UTF_8.newDecoder()
                .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
                .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
            decoder.decode(java.nio.ByteBuffer.wrap(bytes)).toString()
        } catch (_: Exception) {
            val gb = resolveCharset("GB18030") ?: Charsets.UTF_8
            String(bytes, gb)
        }
    }

    private fun resolveCharset(name: String): Charset? {
        val clean = name.trim().lowercase()
        val mapped = when (clean) {
            "gb2312", "gbk" -> "GB18030"
            "utf8" -> "UTF-8"
            else -> name.trim()
        }
        return try {
            Charset.forName(mapped)
        } catch (_: Exception) {
            null
        }
    }
}

/**
 * Legado 3.0 URL template analyzer: handles `@js:`, `<js>...</js>`, `{{key}}`, `{{page}}`,
 * inline `{{JS}}`, `,{...}` request options JSON, and relative URL resolution.
 */
object LegadoAnalyzeUrl {
    fun buildRequest(
        rawUrlTemplate: String,
        baseUrl: String,
        sourceJson: JSONObject,
        runtime: LegadoRhinoRuntime,
        key: String = "",
        page: Int = 1,
        book: Map<String, Any?>? = null,
        chapter: Map<String, Any?>? = null
    ): ParsedUrlRequest {
        var current = rawUrlTemplate.trim()
        // Evaluate leading/trailing @js: or <js>...</js>
        if (current.contains("@js:", ignoreCase = true) || current.contains("<js>", ignoreCase = true)) {
            val segments = LegadoRuleAnalyzer.splitJsSegments(current)
            var value: Any? = ""
            for (seg in segments) {
                value = if (seg.isJs) {
                    runtime.eval(
                        script = seg.content,
                        result = value,
                        baseUrl = baseUrl,
                        src = value?.toString() ?: "",
                        key = key,
                        page = page,
                        book = book,
                        chapter = chapter
                    )
                } else {
                    LegadoRuleAnalyzer.replaceInlineTemplates(seg.content) { expr ->
                        evalTemplateExpr(expr, runtime, baseUrl, key, page, book, chapter)
                    }
                }
            }
            current = value?.toString()?.trim() ?: ""
        }

        // Split trailing `,{...}` options JSON (strict JSONObject with Gson lenient fallback)
        var urlPart = current
        var optionsObj: JSONObject? = null
        val optIdx = findOptionsComma(current)
        if (optIdx >= 0) {
            val optText = current.substring(optIdx + 1).trim()
            val parsed = parseLenientJsonObject(optText)
            if (parsed != null) {
                optionsObj = parsed
                urlPart = current.substring(0, optIdx).trim()
            }
        }

        val charset = optionsObj?.optString("charset", "")?.takeIf { it.isNotBlank() }

        // Render inline templates inside URL
        urlPart = LegadoRuleAnalyzer.replaceInlineTemplates(urlPart) { expr ->
            evalTemplateExpr(expr, runtime, baseUrl, key, page, book, chapter, urlEncode = true, charset = charset)
        }

        // Render inline templates inside options body/headers
        val method = optionsObj?.optString("method", "GET")?.uppercase()?.ifBlank { "GET" } ?: "GET"
        var body: String? = null
        if (optionsObj != null && optionsObj.has("body")) {
            val rawBody = optionsObj.opt("body")?.toString() ?: ""
            body = LegadoRuleAnalyzer.replaceInlineTemplates(rawBody) { expr ->
                evalTemplateExpr(expr, runtime, baseUrl, key, page, book, chapter, urlEncode = method == "POST" && !rawBody.trimStart().startsWith("{"), charset = charset)
            }
        }

        val headers = linkedMapOf<String, String>()
        // Source-level headers
        parseHeaders(sourceJson.optString("header", ""), runtime, baseUrl, headers)
        // Request-level headers override source-level (object or JSON string)
        val rawReqHeaders = optionsObj?.opt("headers")
        val reqHeaderObj: JSONObject? = when (rawReqHeaders) {
            is JSONObject -> rawReqHeaders
            is String -> parseLenientJsonObject(rawReqHeaders)
            else -> null
        }
        reqHeaderObj?.let { hObj ->
            val keys = hObj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                val rawV = hObj.optString(k, "")
                headers[k] = LegadoRuleAnalyzer.replaceInlineTemplates(rawV) { expr ->
                    evalTemplateExpr(expr, runtime, baseUrl, key, page, book, chapter)
                }
            }
        }

        val resolved = resolveUrl(urlPart, baseUrl.ifBlank { sourceJson.optString("bookSourceUrl", "") })
        val useWebView = optionsObj?.optBoolean("webView", false) ?: false
        val webJs = optionsObj?.optString("webJs", "")?.takeIf { it.isNotBlank() }
        val sourceRegex = optionsObj?.optString("sourceRegex", "")?.takeIf { it.isNotBlank() }
        val retry = optionsObj?.optInt("retry", 0) ?: 0
        val type = optionsObj?.optString("type", "")?.takeIf { it.isNotBlank() }

        return ParsedUrlRequest(
            url = resolved,
            method = method,
            body = body,
            headers = headers,
            charset = charset,
            useWebView = useWebView,
            webJs = webJs,
            sourceRegex = sourceRegex,
            retry = retry,
            type = type
        )
    }

    private fun evalTemplateExpr(
        expr: String,
        runtime: LegadoRhinoRuntime,
        baseUrl: String,
        key: String,
        page: Int,
        book: Map<String, Any?>?,
        chapter: Map<String, Any?>?,
        urlEncode: Boolean = false,
        charset: String? = null
    ): String {
        val raw = when (expr) {
            "key", "searchKey", "keyword" -> key
            "page" -> page.toString()
            else -> runtime.eval(
                script = expr,
                result = "",
                baseUrl = baseUrl,
                src = "",
                key = key,
                page = page,
                book = book,
                chapter = chapter
            )?.toString() ?: ""
        }
        return if (urlEncode && (expr == "key" || expr == "searchKey" || expr == "keyword")) {
            val enc = if (!charset.isNullOrBlank()) charset else "UTF-8"
            try {
                URLEncoder.encode(raw, enc)
            } catch (_: Exception) {
                URLEncoder.encode(raw, "UTF-8")
            }
        } else {
            raw
        }
    }

    private fun parseLenientJsonObject(raw: String): JSONObject? {
        val text = raw.trim()
        if (!text.startsWith("{")) return null
        return try {
            JSONObject(text)
        } catch (_: Exception) {
            try {
                val reader = JsonReader(StringReader(text)).apply { isLenient = true }
                val el = JsonParser.parseReader(reader)
                if (el.isJsonObject) gsonToJsonObject(el.asJsonObject) else null
            } catch (_: Throwable) {
                null
            }
        }
    }

    private fun gsonToJsonObject(obj: JsonObject): JSONObject {
        val out = JSONObject()
        for ((k, v) in obj.entrySet()) {
            out.put(k, gsonToOrgValue(v))
        }
        return out
    }

    private fun gsonToOrgValue(el: JsonElement): Any {
        return when {
            el.isJsonNull -> JSONObject.NULL
            el.isJsonObject -> gsonToJsonObject(el.asJsonObject)
            el.isJsonArray -> {
                val arr = JSONArray()
                for (item in el.asJsonArray) arr.put(gsonToOrgValue(item))
                arr
            }
            el.isJsonPrimitive -> {
                val p: JsonPrimitive = el.asJsonPrimitive
                when {
                    p.isBoolean -> p.asBoolean
                    p.isNumber -> p.asNumber
                    else -> p.asString
                }
            }
            else -> el.toString()
        }
    }

    private fun parseHeaders(raw: String, runtime: LegadoRhinoRuntime, baseUrl: String, out: MutableMap<String, String>) {
        var text = raw.trim()
        if (text.isEmpty()) return
        if (text.startsWith("@js:", ignoreCase = true) || text.startsWith("<js>", ignoreCase = true)) {
            val segments = LegadoRuleAnalyzer.splitJsSegments(text)
            var v: Any? = ""
            for (seg in segments) {
                if (seg.isJs) v = runtime.eval(seg.content, v, baseUrl)
            }
            text = v?.toString()?.trim() ?: return
        }
        if (text.startsWith("{")) {
            try {
                val obj = JSONObject(text)
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    out[k] = obj.optString(k, "")
                }
            } catch (_: Exception) {
            }
        }
    }

    private fun findOptionsComma(s: String): Int {
        // Walk backwards looking for `,{...}` balanced JSON suffix
        val trimmed = s.trimEnd()
        if (!trimmed.endsWith("}")) return -1
        var depth = 0
        var inSingle = false
        var inDouble = false
        var escaped = false
        for (i in trimmed.length - 1 downTo 0) {
            val c = trimmed[i]
            if (escaped) {
                escaped = false
                continue
            }
            if (i > 0 && trimmed[i - 1] == '\\') {
                escaped = true
                continue
            }
            if (!inDouble && c == '\'') inSingle = !inSingle
            else if (!inSingle && c == '"') inDouble = !inDouble
            else if (!inSingle && !inDouble) {
                if (c == '}') depth++
                else if (c == '{') {
                    depth--
                    if (depth == 0) {
                        var j = i - 1
                        while (j >= 0 && trimmed[j].isWhitespace()) j--
                        if (j >= 0 && trimmed[j] == ',') return j
                        return -1
                    }
                }
            }
        }
        return -1
    }

    fun resolveUrl(raw: String, base: String): String {
        val url = raw.trim()
        if (url.isEmpty()) return ""
        val optIdx = findOptionsComma(url)
        val urlPart = if (optIdx >= 0) url.substring(0, optIdx).trim() else url
        val optSuffix = if (optIdx >= 0) url.substring(optIdx) else ""
        if (urlPart.isEmpty()) return url
        val resolved = when {
            urlPart.startsWith("http://", true) ||
                urlPart.startsWith("https://", true) ||
                urlPart.startsWith("data:", true) -> urlPart
            urlPart.startsWith("//") -> {
                val scheme = if (base.startsWith("http://", true)) "http:" else "https:"
                "$scheme$urlPart"
            }
            else -> try {
                val baseClean = findOptionsComma(base).let { if (it >= 0) base.substring(0, it).trim() else base }
                URI(baseClean).resolve(urlPart).toString()
            } catch (_: Exception) {
                urlPart
            }
        }
        return "$resolved$optSuffix"
    }
}
