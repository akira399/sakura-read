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
            val sourceObj = SourceHostObject(sourceKey, sourceTag)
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
                ScriptableObject.putProperty(scope, "book", RhinoContext.javaToJS(HashMap(book), scope))
            }
            if (chapter != null) {
                ScriptableObject.putProperty(scope, "chapter", RhinoContext.javaToJS(HashMap(chapter), scope))
            }

            // Preload source.jsLib when present
            val jsLib = sourceJson.optString("jsLib", "")
            if (jsLib.isNotBlank() && !jsLib.trimStart().startsWith("{")) {
                try {
                    cx.evaluateString(scope, jsLib, "jsLib", 1, null)
                } catch (e: Exception) {
                    logs.add("jsLib warn: ${e.message}")
                }
            }

            val rawOut = cx.evaluateString(scope, script, sourceTag.ifBlank { "rule.js" }, 1, null)
            unwrapJs(rawOut)
        } catch (e: Exception) {
            logs.add("JS error: ${e.message}")
            null
        } finally {
            RhinoContext.exit()
        }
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
                LegadoHttpClient.execute(req).body
            } catch (e: Exception) {
                runtime.logs.add("ajax error ($urlStr): ${e.message}")
                ""
            }
        }

        fun ajaxAll(urlList: List<String>): List<LegadoHttpResponse> {
            return urlList.map { u ->
                try {
                    val req = LegadoAnalyzeUrl.buildRequest(u, runtime.getActiveBaseUrl(), sourceJson, runtime)
                    LegadoHttpClient.execute(req)
                } catch (e: Exception) {
                    LegadoHttpResponse(u, "", 500, emptyMap())
                }
            }
        }

        fun get(urlStr: String, headers: Map<String, String>): String {
            return try {
                val req = ParsedUrlRequest(
                    url = LegadoAnalyzeUrl.resolveUrl(urlStr, runtime.getActiveBaseUrl()),
                    method = "GET",
                    headers = LinkedHashMap(headers)
                )
                LegadoHttpClient.execute(req).body
            } catch (e: Exception) {
                runtime.logs.add("get error: ${e.message}")
                ""
            }
        }

        fun post(urlStr: String, body: String, headers: Map<String, String>): String {
            return try {
                val req = ParsedUrlRequest(
                    url = LegadoAnalyzeUrl.resolveUrl(urlStr, runtime.getActiveBaseUrl()),
                    method = "POST",
                    body = body,
                    headers = LinkedHashMap(headers)
                )
                LegadoHttpClient.execute(req).body
            } catch (e: Exception) {
                runtime.logs.add("post error: ${e.message}")
                ""
            }
        }

        fun connect(urlStr: String): String = ajax(urlStr)

        fun head(urlStr: String, headers: Map<String, String> = emptyMap()): Int {
            return try {
                val req = ParsedUrlRequest(
                    url = LegadoAnalyzeUrl.resolveUrl(urlStr, runtime.getActiveBaseUrl()),
                    method = "HEAD",
                    headers = LinkedHashMap(headers)
                )
                LegadoHttpClient.execute(req).statusCode
            } catch (_: Exception) {
                0
            }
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

        // --- Crypto / Encoding ---

        fun base64Encode(str: String): String =
            Base64.encodeToString(str.toByteArray(Charsets.UTF_8), Base64.NO_WRAP)

        fun base64Encode(bytes: ByteArray): String =
            Base64.encodeToString(bytes, Base64.NO_WRAP)

        fun base64Decode(str: String): String = try {
            String(Base64.decode(str.trim(), Base64.DEFAULT), Charsets.UTF_8)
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

        fun timeFormat(timeMs: Long): String {
            return SimpleDateFormat("yyyy/MM/dd HH:mm", Locale.getDefault()).format(Date(timeMs))
        }

        fun timeFormatUTC(timeMs: Long, format: String = "yyyy-MM-dd'T'HH:mm:ss'Z'"): String {
            return SimpleDateFormat(format, Locale.US).apply {
                timeZone = TimeZone.getTimeZone("UTC")
            }.format(Date(timeMs))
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

        fun t2s(text: String): String = text
        fun s2t(text: String): String = text

        fun randomUUID(): String = java.util.UUID.randomUUID().toString()
    }

    @Suppress("unused")
    class SourceHostObject(private val sourceKey: String, private val sourceTag: String) {
        fun getKey(): String = sourceKey
        fun getTag(): String = sourceTag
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
