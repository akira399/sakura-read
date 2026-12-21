package com.example.operit_flutter_project.legado

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import okhttp3.Cookie
import okhttp3.CookieJar
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import java.net.URI
import java.net.URLEncoder
import java.nio.charset.Charset
import java.security.SecureRandom
import java.security.cert.X509Certificate
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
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

    private val cookieCache = ConcurrentHashMap<String, String>()
    private var appContext: Context? = null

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
        OkHttpClient.Builder()
            .cookieJar(cookieJar)
            .connectTimeout(15, TimeUnit.SECONDS)
            .readTimeout(25, TimeUnit.SECONDS)
            .writeTimeout(20, TimeUnit.SECONDS)
            .followRedirects(true)
            .followSslRedirects(true)
            .sslSocketFactory(ssl.socketFactory, trustAll[0] as X509TrustManager)
            .hostnameVerifier { _, _ -> true }
            .build()
    }

    fun execute(req: ParsedUrlRequest): LegadoHttpResponse {
        if (req.useWebView && appContext != null) {
            return executeWebView(req)
        }
        var lastError: Exception? = null
        val maxAttempts = (req.retry.coerceIn(0, 3)) + 1
        for (attempt in 1..maxAttempts) {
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

                client.newCall(builder.build()).execute().use { resp ->
                    val bytes = resp.body?.bytes() ?: ByteArray(0)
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
                if (attempt >= maxAttempts) break
                try {
                    Thread.sleep(300L * attempt)
                } catch (_: InterruptedException) {
                    break
                }
            }
        }
        throw lastError ?: RuntimeException("HTTP request failed: ${req.url}")
    }

    fun executeWebView(req: ParsedUrlRequest): LegadoHttpResponse {
        val ctx = appContext ?: throw IllegalStateException("Android Context not initialized")
        val latch = CountDownLatch(1)
        var resultHtml = ""
        var finalUrl = req.url
        val handler = Handler(Looper.getMainLooper())
        var webView: WebView? = null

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
                wv.webViewClient = object : WebViewClient() {
                    private var finished = false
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
                            view.evaluateJavascript(js) { value ->
                                resultHtml = decodeJsString(value)
                                CookieManager.getInstance().getCookie(url)?.let { c ->
                                    if (c.isNotBlank()) setCookie(url, c)
                                }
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
            } catch (_: Exception) {
                latch.countDown()
            }
        }

        latch.await(22, TimeUnit.SECONDS)
        handler.post {
            try {
                webView?.stopLoading()
                webView?.destroy()
            } catch (_: Exception) {
            }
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

        // Split trailing `,{...}` options JSON
        var urlPart = current
        var optionsObj: JSONObject? = null
        val optIdx = findOptionsComma(current)
        if (optIdx >= 0) {
            val optText = current.substring(optIdx + 1).trim()
            try {
                optionsObj = JSONObject(optText)
                urlPart = current.substring(0, optIdx).trim()
            } catch (_: Exception) {
                // Keep URL untouched if trailing text isn't JSON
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
        // Request-level headers override source-level
        optionsObj?.optJSONObject("headers")?.let { hObj ->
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
        if (url.startsWith("http://", true) || url.startsWith("https://", true) || url.startsWith("data:", true)) {
            return url
        }
        if (url.startsWith("//")) {
            val scheme = if (base.startsWith("http://", true)) "http:" else "https:"
            return "$scheme$url"
        }
        return try {
            URI(base).resolve(url).toString()
        } catch (_: Exception) {
            url
        }
    }
}
