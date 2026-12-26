package com.example.operit_flutter_project.legado

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Base64
import android.widget.Toast
import cn.hutool.crypto.Mode
import cn.hutool.crypto.Padding
import cn.hutool.crypto.digest.DigestUtil
import cn.hutool.crypto.symmetric.AES
import cn.hutool.crypto.symmetric.DES
import cn.hutool.crypto.symmetric.SymmetricCrypto
import org.json.JSONArray
import org.json.JSONObject
import org.mozilla.javascript.Context as RhinoContext
import org.mozilla.javascript.ImporterTopLevel
import org.mozilla.javascript.ScriptableObject
import org.mozilla.javascript.Undefined
import java.net.URLDecoder
import java.net.URLEncoder
import java.nio.charset.Charset
import java.security.MessageDigest
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Shared persistent storage for Legado source variables, login headers/info, and disk/memory cache.
 */
object LegadoRuntimeStore {
    private var appContext: Context? = null
    private val memoryCache = ConcurrentHashMap<String, Any?>()
    private val diskCache = ConcurrentHashMap<String, Pair<String, Long>>()
    private const val TOAST_COOLDOWN_MS = 30_000L
    private val toastsSuppressed = AtomicBoolean(false)
    private val recentToasts = ConcurrentHashMap<String, Long>()
    private var activeToast: Toast? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    fun setToastsSuppressed(suppressed: Boolean) {
        toastsSuppressed.set(suppressed)
        if (suppressed) {
            mainHandler.post {
                try {
                    activeToast?.cancel()
                } catch (_: Exception) {
                }
                activeToast = null
            }
        }
    }

    fun showScriptToast(rawMsg: String, longDuration: Boolean = false) {
        val text = rawMsg.trim()
        if (text.isEmpty() || toastsSuppressed.get()) return
        val now = SystemClock.elapsedRealtime()
        val prev = recentToasts[text]
        if (prev != null && now - prev < TOAST_COOLDOWN_MS) return
        recentToasts[text] = now
        if (recentToasts.size > 64) {
            recentToasts.entries.removeIf { now - it.value >= TOAST_COOLDOWN_MS }
        }
        val ctx = contextOrNull() ?: return
        mainHandler.post {
            if (toastsSuppressed.get()) return@post
            try {
                activeToast?.cancel()
                val duration = if (longDuration) Toast.LENGTH_LONG else Toast.LENGTH_SHORT
                val toast = Toast.makeText(ctx, text, duration)
                activeToast = toast
                toast.show()
            } catch (_: Exception) {
            }
        }
    }

    fun init(context: Context) {
        appContext = context.applicationContext
        LegadoHttpClient.init(context)
    }

    fun contextOrNull(): Context? = appContext

    private fun prefs(name: String) = appContext?.getSharedPreferences(name, Context.MODE_PRIVATE)

    fun getSourceVariable(sourceKey: String): String =
        prefs("legado_source_vars")?.getString(sourceKey, "") ?: ""

    fun setSourceVariable(sourceKey: String, value: String) {
        prefs("legado_source_vars")?.edit()?.putString(sourceKey, value)?.apply()
    }

    fun getLoginHeader(sourceKey: String): String =
        prefs("legado_login_headers")?.getString(sourceKey, "") ?: ""

    fun putLoginHeader(sourceKey: String, header: String) {
        prefs("legado_login_headers")?.edit()?.putString(sourceKey, header)?.apply()
    }

    fun removeLoginHeader(sourceKey: String) {
        prefs("legado_login_headers")?.edit()?.remove(sourceKey)?.apply()
    }

    fun getLoginInfo(sourceKey: String): String =
        prefs("legado_login_info")?.getString(sourceKey, "") ?: ""

    fun putLoginInfo(sourceKey: String, info: String) {
        prefs("legado_login_info")?.edit()?.putString(sourceKey, info)?.apply()
    }

    fun putCache(key: String, value: String, saveTimeSec: Int = 0) {
        val deadline = if (saveTimeSec > 0) System.currentTimeMillis() + saveTimeSec * 1000L else 0L
        diskCache[key] = value to deadline
        prefs("legado_cache")?.edit()?.putString(key, value)?.putLong("${key}__dl", deadline)?.apply()
    }

    fun getCache(key: String): String? {
        val mem = diskCache[key]
        if (mem != null) {
            if (mem.second == 0L || mem.second > System.currentTimeMillis()) return mem.first
            diskCache.remove(key)
        }
        val p = prefs("legado_cache") ?: return null
        val dl = p.getLong("${key}__dl", 0L)
        if (dl > 0 && dl <= System.currentTimeMillis()) {
            p.edit().remove(key).remove("${key}__dl").apply()
            return null
        }
        return p.getString(key, null)
    }

    fun deleteCache(key: String) {
        diskCache.remove(key)
        prefs("legado_cache")?.edit()?.remove(key)?.remove("${key}__dl")?.apply()
    }

    fun putMemory(key: String, value: Any?) {
        memoryCache[key] = value
    }

    fun getFromMemory(key: String): Any? = memoryCache[key]

    fun deleteMemory(key: String) {
        memoryCache.remove(key)
    }

    fun getBookVariable(bookKey: String, key: String = ""): String {
        if (bookKey.isBlank()) return ""
        val storeKey = if (key.isBlank()) bookKey else "$bookKey::$key"
        return prefs("legado_book_vars")?.getString(storeKey, "") ?: ""
    }

    fun putBookVariable(bookKey: String, key: String, value: String) {
        if (bookKey.isBlank()) return
        val storeKey = if (key.isBlank()) bookKey else "$bookKey::$key"
        prefs("legado_book_vars")?.edit()?.putString(storeKey, value)?.apply()
    }

    fun getOrCreateDeviceId(): String {
        val p = prefs("legado_device") ?: return "0000000000000000"
        val existing = p.getString("android_id", null)
        if (!existing.isNullOrBlank()) return existing
        val generated = java.util.UUID.randomUUID().toString().replace("-", "").take(16)
        p.edit().putString("android_id", generated).apply()
        return generated
    }

    fun getJsLibCache(url: String): String? = getCache("jslib::$url")

    fun putJsLibCache(url: String, code: String) = putCache("jslib::$url", code, 7 * 86400)
}

/**
 * Authentic Mozilla Rhino ES6 JavaScript runtime with full JavaImporter / Packages interop
 * matching Legado 3.0 JsExtensions (`java.*`, `source.*`, `cookie.*`, `cache.*`, `console.*`).
 */
class LegadoRhinoRuntime(
    private val sourceJson: JSONObject,
    val logs: MutableList<String> = mutableListOf()
) {
    private val sourceKey: String = sourceJson.optString("bookSourceUrl", sourceJson.optString("sourceUrl", ""))
    private val sourceTag: String = sourceJson.optString("bookSourceName", sourceJson.optString("sourceName", ""))
    private val tempVars = linkedMapOf<String, String>()
    private var activeContent: Any? = null
    private var activeBaseUrl: String = sourceKey

    fun eval(
        script: String,
        result: Any? = null,
        baseUrl: String = sourceKey,
        src: String? = null,
        key: String = "",
        page: Int = 1,
        book: Map<String, Any?>? = null,
        chapter: Map<String, Any?>? = null,
        title: String? = null
    ): Any? {
        if (script.isBlank()) return result
        activeBaseUrl = baseUrl.ifBlank { sourceKey }
        if (src != null) activeContent = src else if (result != null) activeContent = result

        val cx = RhinoContext.enter()
        return try {
            cx.optimizationLevel = -1
            cx.languageVersion = RhinoContext.VERSION_ES6
            val scope = ImporterTopLevel(cx)

            val javaObj = JavaHostObject(this, sourceJson)
            val sourceObj = SourceHostObject(sourceJson, sourceKey, sourceTag)
            val cookieObj = CookieHostObject(sourceKey)
            val cacheObj = CacheHostObject()
            val consoleObj = ConsoleHostObject(logs)

            ScriptableObject.putProperty(scope, "java", RhinoContext.javaToJS(javaObj, scope))
            ScriptableObject.putProperty(scope, "source", RhinoContext.javaToJS(sourceObj, scope))
            ScriptableObject.putProperty(scope, "cookie", RhinoContext.javaToJS(cookieObj, scope))
            ScriptableObject.putProperty(scope, "cache", RhinoContext.javaToJS(cacheObj, scope))
            ScriptableObject.putProperty(scope, "console", RhinoContext.javaToJS(consoleObj, scope))
            ScriptableObject.putProperty(scope, "result", RhinoContext.javaToJS(result, scope))
            ScriptableObject.putProperty(scope, "baseUrl", RhinoContext.javaToJS(activeBaseUrl, scope))
            ScriptableObject.putProperty(scope, "src", RhinoContext.javaToJS(src ?: result?.toString() ?: "", scope))
            ScriptableObject.putProperty(scope, "key", RhinoContext.javaToJS(key, scope))
            ScriptableObject.putProperty(scope, "page", RhinoContext.javaToJS(page, scope))
            if (title != null) {
                ScriptableObject.putProperty(scope, "title", RhinoContext.javaToJS(title, scope))
            }
            if (book != null) {
                ScriptableObject.putProperty(scope, "book", RhinoContext.javaToJS(BookHostObject(sourceKey, book), scope))
            }
            if (chapter != null) {
                ScriptableObject.putProperty(scope, "chapter", RhinoContext.javaToJS(ChapterHostObject(chapter), scope))
            }

            // Preload source.jsLib (supports inline JS, direct URL, or JSON map {name: url})
            val jsLib = sourceJson.optString("jsLib", "").trim()
            if (jsLib.isNotEmpty()) {
                preloadJsLib(cx, scope, jsLib)
            }

            val rawOut = cx.evaluateString(scope, script, sourceTag.ifBlank { "rule.js" }, 1, null)
            unwrapJs(rawOut)
        } catch (t: Throwable) {
            logs.add("JS error: ${t.message ?: t.javaClass.simpleName}")
            null
        } finally {
            try {
                RhinoContext.exit()
            } catch (_: Throwable) {
            }
        }
    }

    private fun preloadJsLib(cx: RhinoContext, scope: ImporterTopLevel, jsLib: String) {
        fun evalCode(name: String, code: String) {
            if (code.isBlank()) return
            try {
                cx.evaluateString(scope, code, name, 1, null)
            } catch (t: Throwable) {
                logs.add("jsLib($name) warn: ${t.message ?: t.javaClass.simpleName}")
            }
        }
        fun fetchCached(url: String): String {
            val cached = LegadoRuntimeStore.getJsLibCache(url)
            if (!cached.isNullOrBlank()) return cached
            return try {
                val resp = LegadoHttpClient.execute(ParsedUrlRequest(url = url))
                if (resp.statusCode in 200..299 && resp.body.isNotBlank()) {
                    LegadoRuntimeStore.putJsLibCache(url, resp.body)
                    resp.body
                } else {
                    ""
                }
            } catch (t: Throwable) {
                logs.add("jsLib fetch($url) warn: ${t.message ?: t.javaClass.simpleName}")
                ""
            }
        }
        if (jsLib.startsWith("{")) {
            try {
                val obj = JSONObject(jsLib)
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val name = keys.next()
                    val v = obj.optString(name, "").trim()
                    if (v.startsWith("http://", true) || v.startsWith("https://", true)) {
                        evalCode(name, fetchCached(v))
                    } else if (v.isNotEmpty()) {
                        evalCode(name, v)
                    }
                }
            } catch (t: Throwable) {
                logs.add("jsLib json warn: ${t.message ?: t.javaClass.simpleName}")
            }
            return
        }
        if (jsLib.startsWith("http://", true) || jsLib.startsWith("https://", true)) {
            evalCode("jsLib", fetchCached(jsLib))
            return
        }
        evalCode("jsLib", jsLib)
    }

    private fun unwrapJs(v: Any?): Any? {
        if (v == null || v is Undefined) return null
        if (v is org.mozilla.javascript.Wrapper) return v.unwrap()
        if (v is org.mozilla.javascript.NativeArray) {
            return (0 until v.size).map { unwrapJs(v[it]) }
        }
        return v
    }

    internal fun putVar(k: String, v: String) {
        tempVars[k] = v
    }

    internal fun getVar(k: String): String = tempVars[k] ?: ""

    internal fun getActiveContent(): Any? = activeContent

    internal fun setActiveContent(c: Any?, base: String? = null) {
        activeContent = c
        if (!base.isNullOrBlank()) activeBaseUrl = base
    }

    internal fun getActiveBaseUrl(): String = activeBaseUrl

    // =========================================================================
    // Host Objects exposed to Rhino scripts
    // =========================================================================

    @Suppress("unused")
    class JavaHostObject(
        private val runtime: LegadoRhinoRuntime,
        private val sourceJson: JSONObject
    ) {
        fun log(vararg args: Any?) {
            runtime.logs.add(args.joinToString(" ") { it?.toString() ?: "null" })
        }

        fun toast(msg: Any?) {
            val text = msg?.toString() ?: return
            runtime.logs.add("[toast] $text")
            LegadoRuntimeStore.showScriptToast(text, longDuration = false)
        }

        fun longToast(msg: Any?) {
            val text = msg?.toString() ?: return
            runtime.logs.add("[toast] $text")
            LegadoRuntimeStore.showScriptToast(text, longDuration = true)
        }

        fun getWebViewUA(): String = LegadoHttpClient.DEFAULT_UA

        fun put(key: String, value: Any?): String {
            val s = value?.toString() ?: ""
            runtime.putVar(key, s)
            return s
        }

        fun get(key: String): String {
            if (key.startsWith("http://", true) || key.startsWith("https://", true)) {
                return ajax(key)
            }
            return runtime.getVar(key)
        }

        fun ajax(urlStr: String): String {
            return try {
                val req = LegadoAnalyzeUrl.buildRequest(urlStr, runtime.getActiveBaseUrl(), sourceJson, runtime)
                LegadoHttpClient.execute(
                    req,
                    sourceKey = sourceJson.optString("bookSourceUrl", ""),
                    concurrentRate = sourceJson.optString("concurrentRate", "")
                ).body
            } catch (e: Exception) {
                runtime.logs.add("ajax error ($urlStr): ${e.message}")
                ""
            }
        }

        fun ajaxAll(urlList: List<String>): List<JsHttpResponse> {
            return urlList.map { u ->
                try {
                    val req = LegadoAnalyzeUrl.buildRequest(u, runtime.getActiveBaseUrl(), sourceJson, runtime)
                    JsHttpResponse(LegadoHttpClient.execute(req))
                } catch (_: Exception) {
                    JsHttpResponse(LegadoHttpResponse(u, "", 500, emptyMap()))
                }
            }
        }

        fun get(urlStr: String, headers: Any?): JsHttpResponse {
            return try {
                val req = ParsedUrlRequest(
                    url = LegadoAnalyzeUrl.resolveUrl(urlStr, runtime.getActiveBaseUrl()),
                    method = "GET",
                    headers = toStringMap(headers)
                )
                JsHttpResponse(LegadoHttpClient.execute(req))
            } catch (e: Exception) {
                runtime.logs.add("get error: ${e.message}")
                JsHttpResponse(LegadoHttpResponse(urlStr, "", 500, emptyMap()))
            }
        }

        fun post(urlStr: String, body: Any?): JsHttpResponse = post(urlStr, body, null)

        fun post(urlStr: String, body: Any?, headers: Any?): JsHttpResponse {
            return try {
                val req = ParsedUrlRequest(
                    url = LegadoAnalyzeUrl.resolveUrl(urlStr, runtime.getActiveBaseUrl()),
                    method = "POST",
                    body = body?.toString() ?: "",
                    headers = toStringMap(headers)
                )
                JsHttpResponse(LegadoHttpClient.execute(req))
            } catch (e: Exception) {
                runtime.logs.add("post error: ${e.message}")
                JsHttpResponse(LegadoHttpResponse(urlStr, "", 500, emptyMap()))
            }
        }

        fun connect(urlStr: String): JsHttpResponse = connect(urlStr, null)

        fun connect(urlStr: String, header: Any?): JsHttpResponse {
            return try {
                val req = LegadoAnalyzeUrl.buildRequest(urlStr, runtime.getActiveBaseUrl(), sourceJson, runtime)
                val mergedHeaders = LinkedHashMap(req.headers)
                mergedHeaders.putAll(toStringMap(header))
                JsHttpResponse(LegadoHttpClient.execute(req.copy(headers = mergedHeaders)))
            } catch (e: Exception) {
                runtime.logs.add("connect error ($urlStr): ${e.message}")
                JsHttpResponse(LegadoHttpResponse(urlStr, "", 500, emptyMap()))
            }
        }

        fun head(urlStr: String, headers: Any? = null): Int {
            return try {
                val req = ParsedUrlRequest(
                    url = LegadoAnalyzeUrl.resolveUrl(urlStr, runtime.getActiveBaseUrl()),
                    method = "HEAD",
                    headers = toStringMap(headers)
                )
                LegadoHttpClient.execute(req).statusCode
            } catch (_: Exception) {
                0
            }
        }

        fun startBrowser(url: String, title: String = ""): String {
            runtime.logs.add("[browser] $title $url".trim())
            return ""
        }

        fun startBrowserAwait(url: String, title: String = ""): JsHttpResponse {
            runtime.logs.add("[browserAwait] $title $url".trim())
            val resolved = LegadoAnalyzeUrl.resolveUrl(url, runtime.getActiveBaseUrl())
            return try {
                JsHttpResponse(LegadoHttpClient.executeWebView(ParsedUrlRequest(url = resolved, useWebView = true)))
            } catch (e: Exception) {
                JsHttpResponse(LegadoHttpResponse(resolved, "", 500, emptyMap()))
            }
        }

        private fun toStringMap(raw: Any?): LinkedHashMap<String, String> {
            val out = linkedMapOf<String, String>()
            if (raw == null) return out
            when (raw) {
                is Map<*, *> -> {
                    for ((k, v) in raw) {
                        if (k != null && v != null) out[k.toString()] = v.toString()
                    }
                }
                is String -> {
                    val t = raw.trim()
                    if (t.startsWith("{")) {
                        try {
                            val obj = JSONObject(t)
                            val keys = obj.keys()
                            while (keys.hasNext()) {
                                val k = keys.next()
                                out[k] = obj.optString(k, "")
                            }
                        } catch (_: Exception) {
                        }
                    }
                }
            }
            return out
        }

        fun webView(html: String?, url: String?, js: String?): String {
            if (url.isNullOrBlank()) return html ?: ""
            val req = ParsedUrlRequest(
                url = LegadoAnalyzeUrl.resolveUrl(url, runtime.getActiveBaseUrl()),
                useWebView = true,
                webJs = js
            )
            return LegadoHttpClient.executeWebView(req).body
        }

        fun webViewGetSource(html: String?, url: String?, js: String?, sourceRegex: String?): String {
            return webView(html, url, js)
        }

        fun setContent(content: Any?, baseUrl: String? = null) {
            runtime.setActiveContent(content, baseUrl)
        }

        fun getString(rule: String, isUrl: Boolean = false): String {
            val v = LegadoWebBook.evalRuleString(runtime.getActiveContent(), rule, runtime.getActiveBaseUrl(), runtime)
            return if (isUrl) LegadoAnalyzeUrl.resolveUrl(v, runtime.getActiveBaseUrl()) else v
        }

        fun getStringList(rule: String, isUrl: Boolean = false): List<String> {
            val list = LegadoWebBook.evalRuleStringList(runtime.getActiveContent(), rule, runtime.getActiveBaseUrl(), runtime)
            return if (isUrl) list.map { LegadoAnalyzeUrl.resolveUrl(it, runtime.getActiveBaseUrl()) } else list
        }

        fun getElements(rule: String): Any {
            return LegadoParsers.parseElements(runtime.getActiveContent(), rule, runtime.getActiveBaseUrl())
        }

        fun getElement(rule: String): Any? {
            return LegadoParsers.parseElements(runtime.getActiveContent(), rule, runtime.getActiveBaseUrl()).firstOrNull()
        }

        // --- Crypto / Encoding ---

        fun base64Encode(str: String): String =
            Base64.encodeToString(str.toByteArray(Charsets.UTF_8), Base64.NO_WRAP)

        fun base64Encode(str: String, flags: Int): String =
            Base64.encodeToString(str.toByteArray(Charsets.UTF_8), flags)

        fun base64Encode(bytes: ByteArray): String =
            Base64.encodeToString(bytes, Base64.NO_WRAP)

        fun base64Decode(str: String): String = try {
            String(Base64.decode(str.trim(), Base64.DEFAULT), Charsets.UTF_8)
        } catch (_: Exception) {
            ""
        }

        fun base64Decode(str: String, flagsOrCharset: Any?): String = try {
            when (flagsOrCharset) {
                is Number -> String(Base64.decode(str.trim(), flagsOrCharset.toInt()), Charsets.UTF_8)
                is String -> String(Base64.decode(str.trim(), Base64.DEFAULT), Charset.forName(flagsOrCharset))
                else -> base64Decode(str)
            }
        } catch (_: Exception) {
            ""
        }

        fun base64DecodeToByteArray(str: String): ByteArray = try {
            Base64.decode(str.trim(), Base64.DEFAULT)
        } catch (_: Exception) {
            ByteArray(0)
        }

        fun md5Encode(str: String): String =
            DigestUtil.md5Hex(str)

        fun md5Encode16(str: String): String =
            DigestUtil.md5Hex16(str)

        fun hexDecodeToString(hex: String): String = try {
            val clean = hex.trim().replace(" ", "")
            val out = ByteArray(clean.length / 2)
            for (i in out.indices) {
                out[i] = clean.substring(i * 2, i * 2 + 2).toInt(16).toByte()
            }
            String(out, Charsets.UTF_8)
        } catch (_: Exception) {
            ""
        }

        fun hexEncodeToString(str: String): String =
            str.toByteArray(Charsets.UTF_8).joinToString("") { "%02x".format(it) }

        fun hexEncodeToString(bytes: ByteArray): String =
            bytes.joinToString("") { "%02x".format(it) }

        fun strToBytes(str: String, charset: String = "UTF-8"): ByteArray = try {
            str.toByteArray(Charset.forName(charset))
        } catch (_: Exception) {
            str.toByteArray(Charsets.UTF_8)
        }

        fun bytesToStr(bytes: ByteArray, charset: String = "UTF-8"): String = try {
            String(bytes, Charset.forName(charset))
        } catch (_: Exception) {
            String(bytes, Charsets.UTF_8)
        }

        fun utf8ToGbkBytes(str: String): ByteArray = strToBytes(str, "GBK")

        fun createSymmetricCrypto(transformation: String, key: Any?, iv: Any? = null): SymmetricCrypto {
            val parts = transformation.split('/')
            val algo = parts.getOrNull(0)?.uppercase() ?: "AES"
            val mode = try {
                Mode.valueOf(parts.getOrNull(1)?.uppercase() ?: "ECB")
            } catch (_: Exception) {
                Mode.ECB
            }
            val padding = try {
                when (parts.getOrNull(2)?.lowercase()) {
                    "nopadding" -> Padding.NoPadding
                    "zeropadding" -> Padding.ZeroPadding
                    else -> Padding.PKCS5Padding
                }
            } catch (_: Exception) {
                Padding.PKCS5Padding
            }
            val keyBytes = toBytes(key)
            val ivBytes = if (iv != null) toBytes(iv) else null
            return when (algo) {
                "DES" -> if (ivBytes != null) DES(mode, padding, keyBytes, ivBytes) else DES(mode, padding, keyBytes)
                "AES" -> if (ivBytes != null) AES(mode, padding, keyBytes, ivBytes) else AES(mode, padding, keyBytes)
                else -> SymmetricCrypto(transformation, keyBytes)
            }
        }

        fun digestHex(str: String, algorithm: String): String = try {
            val md = MessageDigest.getInstance(algorithm)
            md.digest(str.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
        } catch (_: Exception) {
            ""
        }

        fun digestBase64Str(str: String, algorithm: String): String = try {
            val md = MessageDigest.getInstance(algorithm)
            Base64.encodeToString(md.digest(str.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)
        } catch (_: Exception) {
            ""
        }

        fun sha1(str: String): String = digestHex(str, "SHA-1")

        fun sha256(str: String): String = digestHex(str, "SHA-256")

        fun HMacHex(data: String, algorithm: String, key: String): String = hmacHex(data, algorithm, key)

        fun hmacHex(data: String, algorithm: String, key: String): String = try {
            val algo = normalizeHmacAlgo(algorithm)
            val mac = Mac.getInstance(algo)
            mac.init(SecretKeySpec(key.toByteArray(Charsets.UTF_8), algo))
            mac.doFinal(data.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
        } catch (_: Exception) {
            ""
        }

        fun HMacBase64(data: String, algorithm: String, key: String): String = hmacBase64(data, algorithm, key)

        fun hmacBase64(data: String, algorithm: String, key: String): String = try {
            val algo = normalizeHmacAlgo(algorithm)
            val mac = Mac.getInstance(algo)
            mac.init(SecretKeySpec(key.toByteArray(Charsets.UTF_8), algo))
            Base64.encodeToString(mac.doFinal(data.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)
        } catch (_: Exception) {
            ""
        }

        private fun normalizeHmacAlgo(raw: String): String = when (raw.lowercase().replace("-", "").replace("_", "")) {
            "hmacmd5", "md5" -> "HmacMD5"
            "hmacsha1", "sha1" -> "HmacSHA1"
            "hmacsha256", "sha256" -> "HmacSHA256"
            "hmacsha384", "sha384" -> "HmacSHA384"
            "hmacsha512", "sha512" -> "HmacSHA512"
            else -> raw
        }

        fun aesDecodeToString(data: Any?, key: Any?, transformation: String = "AES/ECB/PKCS5Padding", iv: Any? = null): String = try {
            createSymmetricCrypto(transformation, key, iv).decryptStr(toBytes(data))
        } catch (_: Exception) {
            ""
        }

        fun aesBase64DecodeToString(str: String, key: Any?, transformation: String = "AES/ECB/PKCS5Padding", iv: Any? = null): String = try {
            val cipherBytes = Base64.decode(str.trim(), Base64.DEFAULT)
            createSymmetricCrypto(transformation, key, iv).decryptStr(cipherBytes)
        } catch (_: Exception) {
            ""
        }

        fun aesDecodeArgsBase64Str(str: String, key: Any?, transformation: String = "AES/ECB/PKCS5Padding", iv: Any? = null): String =
            aesBase64DecodeToString(str, key, transformation, iv)

        fun aesBase64DecodeToByteArray(str: String, key: Any?, transformation: String = "AES/ECB/PKCS5Padding", iv: Any? = null): ByteArray = try {
            val cipherBytes = Base64.decode(str.trim(), Base64.DEFAULT)
            createSymmetricCrypto(transformation, key, iv).decrypt(cipherBytes)
        } catch (_: Exception) {
            ByteArray(0)
        }

        fun aesEncodeToBase64String(data: Any?, key: Any?, transformation: String = "AES/ECB/PKCS5Padding", iv: Any? = null): String = try {
            val enc = createSymmetricCrypto(transformation, key, iv).encrypt(toBytes(data))
            Base64.encodeToString(enc, Base64.NO_WRAP)
        } catch (_: Exception) {
            ""
        }

        fun aesEncodeToString(data: Any?, key: Any?, transformation: String = "AES/ECB/PKCS5Padding", iv: Any? = null): String =
            aesEncodeToBase64String(data, key, transformation, iv)

        private fun toBytes(v: Any?): ByteArray = when (v) {
            is ByteArray -> v
            is String -> v.toByteArray(Charsets.UTF_8)
            else -> v?.toString()?.toByteArray(Charsets.UTF_8) ?: ByteArray(0)
        }

        // --- Text / Date / URL helpers ---

        fun encodeURI(str: String, enc: String = "UTF-8"): String = try {
            URLEncoder.encode(str, enc)
        } catch (_: Exception) {
            str
        }

        fun decodeURI(str: String, enc: String = "UTF-8"): String = try {
            URLDecoder.decode(str, enc)
        } catch (_: Exception) {
            str
        }

        fun timeFormat(timeMs: Any?): String {
            val ms = when (timeMs) {
                is Number -> timeMs.toLong()
                is String -> timeMs.toLongOrNull() ?: System.currentTimeMillis()
                else -> System.currentTimeMillis()
            }
            return SimpleDateFormat("yyyy/MM/dd HH:mm", Locale.getDefault()).format(Date(ms))
        }

        fun timeFormatUTC(timeMs: Any?, format: String = "yyyy-MM-dd'T'HH:mm:ss'Z'"): String {
            val ms = when (timeMs) {
                is Number -> timeMs.toLong()
                is String -> timeMs.toLongOrNull() ?: System.currentTimeMillis()
                else -> System.currentTimeMillis()
            }
            return SimpleDateFormat(format, Locale.US).apply {
                timeZone = TimeZone.getTimeZone("UTC")
            }.format(Date(ms))
        }

        fun htmlFormat(str: String): String {
            return str
                .replace(Regex("""<br\s*/?>""", RegexOption.IGNORE_CASE), "\n")
                .replace(Regex("""</p>""", RegexOption.IGNORE_CASE), "\n")
                .replace(Regex("""<[^>]+>"""), "")
                .replace("&nbsp;", " ")
                .replace("&lt;", "<")
                .replace("&gt;", ">")
                .replace("&amp;", "&")
                .replace("&quot;", "\"")
                .trim()
        }

        fun t2s(text: String): String = LegadoChineseConvert.t2s(text)
        fun s2t(text: String): String = LegadoChineseConvert.s2t(text)

        fun toNumChapter(s: String?): String? = LegadoChineseConvert.toNumChapter(s)

        fun splitNotBlank(str: String, vararg regex: String): Array<String> {
            var list = listOf(str)
            for (r in regex) {
                val pat = try {
                    Regex(r)
                } catch (_: Exception) {
                    continue
                }
                list = list.flatMap { it.split(pat) }
            }
            return list.map { it.trim() }.filter { it.isNotEmpty() }.toTypedArray()
        }

        fun androidId(): String = LegadoRuntimeStore.getOrCreateDeviceId()

        fun deviceID(): String = androidId()

        fun randomUUID(): String = java.util.UUID.randomUUID().toString()
    }

    @Suppress("unused")
    class JsHttpResponse(private val resp: LegadoHttpResponse) {
        fun body(): String = resp.body
        fun url(): String = resp.url
        fun code(): Int = resp.statusCode
        fun headers(): Map<String, String> = resp.headers
        fun header(name: String): String {
            resp.headers[name]?.let { return it }
            return resp.headers.entries.firstOrNull { it.key.equals(name, ignoreCase = true) }?.value ?: ""
        }
        fun cookies(): Map<String, String> {
            val out = linkedMapOf<String, String>()
            for ((k, v) in resp.headers) {
                if (k.equals("Set-Cookie", ignoreCase = true)) {
                    val first = v.substringBefore(';').trim()
                    val eq = first.indexOf('=')
                    if (eq > 0) out[first.substring(0, eq).trim()] = first.substring(eq + 1).trim()
                }
            }
            return out
        }
        override fun toString(): String = resp.body
    }

    @Suppress("unused")
    class BookHostObject(private val sourceKey: String, data: Map<String, Any?>) {
        private val extra = LinkedHashMap<String, Any?>(data)
        var name: String = data["name"]?.toString() ?: ""
        var author: String = data["author"]?.toString() ?: ""
        var bookUrl: String = data["bookUrl"]?.toString() ?: ""
        var tocUrl: String = data["tocUrl"]?.toString() ?: ""
        var origin: String = data["origin"]?.toString() ?: sourceKey
        var originName: String = data["originName"]?.toString() ?: ""
        var coverUrl: String = data["coverUrl"]?.toString() ?: ""
        var intro: String = data["intro"]?.toString() ?: ""
        var kind: String = data["kind"]?.toString() ?: ""
        var wordCount: String = data["wordCount"]?.toString() ?: ""
        var latestChapterTitle: String = data["latestChapterTitle"]?.toString() ?: data["lastChapter"]?.toString() ?: ""
        var durChapterTitle: String = data["durChapterTitle"]?.toString() ?: ""
        var durChapterIndex: Int = (data["durChapterIndex"] as? Number)?.toInt() ?: 0
        var type: Int = (data["type"] as? Number)?.toInt() ?: 0
        var variable: String = data["variable"]?.toString() ?: ""

        private val varKey: String get() = bookUrl.ifBlank { "${origin}::${name}" }

        fun getVariable(key: String = ""): String = LegadoRuntimeStore.getBookVariable(varKey, key)

        fun putVariable(key: String, value: Any?) {
            val s = value?.toString() ?: ""
            LegadoRuntimeStore.putBookVariable(varKey, key, s)
            extra[key] = s
        }

        fun getCustomVariable(): String = getVariable("")

        fun putCustomVariable(v: String?) = putVariable("", v ?: "")

        fun get(key: String): Any? = extra[key]
    }

    @Suppress("unused")
    class ChapterHostObject(data: Map<String, Any?>) {
        private val extra = LinkedHashMap<String, Any?>(data)
        var title: String = data["title"]?.toString() ?: ""
        var url: String = data["url"]?.toString() ?: data["href"]?.toString() ?: ""
        var bookUrl: String = data["bookUrl"]?.toString() ?: ""
        var index: Int = (data["index"] as? Number)?.toInt() ?: 0
        var isVolume: Boolean = data["isVolume"] as? Boolean ?: false
        var isVip: Boolean = data["isVip"] as? Boolean ?: false
        var isPay: Boolean = data["isPay"] as? Boolean ?: false
        var variable: String = data["variable"]?.toString() ?: ""

        fun getVariable(key: String = ""): String = extra["var::$key"]?.toString() ?: ""

        fun putVariable(key: String, value: Any?) {
            extra["var::$key"] = value?.toString() ?: ""
        }
    }

    @Suppress("unused")
    class SourceHostObject(
        private val sourceJson: JSONObject,
        private val sourceKey: String,
        private val sourceTag: String
    ) {
        val bookSourceUrl: String = sourceKey
        @JvmField
        val key: String = sourceKey
        val bookSourceName: String = sourceTag
        val bookSourceGroup: String = sourceJson.optString("bookSourceGroup", "")
        val bookSourceComment: String = sourceJson.optString("bookSourceComment", "")
        val bookSourceType: Int = sourceJson.optInt("bookSourceType", 0)
        val loginUrl: String = sourceJson.optString("loginUrl", "")
        val loginUi: String = sourceJson.optString("loginUi", "")
        val header: String = sourceJson.optString("header", "")
        val searchUrl: String = sourceJson.optString("searchUrl", "")
        val exploreUrl: String = sourceJson.optString("exploreUrl", "")

        fun getKey(): String = sourceKey
        fun getTag(): String = sourceTag
        fun getHeaderMap(): Map<String, String> = jsonToMap(header)
        fun getVariable(): String = LegadoRuntimeStore.getSourceVariable(sourceKey)
        fun setVariable(v: String?) {
            LegadoRuntimeStore.setSourceVariable(sourceKey, v ?: "")
        }

        fun getLoginHeader(): String = LegadoRuntimeStore.getLoginHeader(sourceKey)
        fun getLoginHeaderMap(): Map<String, String> = jsonToMap(getLoginHeader())
        fun putLoginHeader(header: String) = LegadoRuntimeStore.putLoginHeader(sourceKey, header)
        fun removeLoginHeader() = LegadoRuntimeStore.removeLoginHeader(sourceKey)

        fun getLoginInfo(): String = LegadoRuntimeStore.getLoginInfo(sourceKey)
        fun getLoginInfoMap(): Map<String, String> = jsonToMap(getLoginInfo())
        fun putLoginInfo(info: String) = LegadoRuntimeStore.putLoginInfo(sourceKey, info)

        private fun jsonToMap(raw: String): Map<String, String> {
            if (raw.isBlank()) return emptyMap()
            return try {
                val obj = JSONObject(raw)
                val out = linkedMapOf<String, String>()
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    out[k] = obj.optString(k, "")
                }
                out
            } catch (_: Exception) {
                emptyMap()
            }
        }
    }

    @Suppress("unused")
    class CookieHostObject(private val sourceKey: String) {
        fun getCookie(url: String): String = LegadoHttpClient.getCookie(url)
        fun setCookie(url: String, cookie: String) = LegadoHttpClient.setCookie(url, cookie)
        fun replaceCookie(url: String, cookie: String) = LegadoHttpClient.replaceCookie(url, cookie)
        fun removeCookie(url: String) = LegadoHttpClient.removeCookie(url)
        fun getKey(url: String, key: String): String {
            val raw = LegadoHttpClient.getCookie(url)
            for (part in raw.split(';')) {
                val eq = part.indexOf('=')
                if (eq > 0 && part.substring(0, eq).trim() == key) {
                    return part.substring(eq + 1).trim()
                }
            }
            return ""
        }
    }

    @Suppress("unused")
    class CacheHostObject {
        fun put(key: String, value: Any?, saveTime: Int = 0) {
            LegadoRuntimeStore.putCache(key, value?.toString() ?: "", saveTime)
        }

        fun get(key: String): String? = LegadoRuntimeStore.getCache(key)
        fun delete(key: String) = LegadoRuntimeStore.deleteCache(key)
        fun putMemory(key: String, value: Any?) = LegadoRuntimeStore.putMemory(key, value)
        fun getFromMemory(key: String): Any? = LegadoRuntimeStore.getFromMemory(key)
        fun deleteMemory(key: String) = LegadoRuntimeStore.deleteMemory(key)
    }

    @Suppress("unused")
    class ConsoleHostObject(private val logs: MutableList<String>) {
        fun log(vararg args: Any?) = logs.add(args.joinToString(" ") { it?.toString() ?: "null" })
        fun warn(vararg args: Any?) = logs.add("[WARN] " + args.joinToString(" ") { it?.toString() ?: "null" })
        fun error(vararg args: Any?) = logs.add("[ERR] " + args.joinToString(" ") { it?.toString() ?: "null" })
    }
}
