package com.example.operit_flutter_project.legado

import com.google.gson.Gson
import com.google.gson.JsonParser
import com.google.gson.stream.JsonReader
import org.json.JSONArray
import org.json.JSONObject
import org.jsoup.Jsoup
import org.jsoup.nodes.Element
import java.io.StringReader
import java.util.ArrayDeque

/**
 * Full native Legado 3.0 WebBook pipeline: search, exploreUrl, explore, bookInfo,
 * chapterList (with preUpdateJs, `-` reverse, multi-page nextTocUrl), content
 * (with nextContentUrl, replaceRegex), chapter reviews, dict rules, and RSS feeds.
 */
object LegadoWebBook {

    // =========================================================================
    // Generic Rule Evaluation (handles @js:, <js>, ||, &&, %%, ##, @put/@get)
    // =========================================================================

    fun evalRuleString(
        content: Any?,
        rawRule: String?,
        baseUrl: String,
        runtime: LegadoRhinoRuntime,
        key: String = "",
        page: Int = 1,
        book: Map<String, Any?>? = null,
        chapter: Map<String, Any?>? = null
    ): String {
        val rule = rawRule?.trim() ?: return ""
        if (rule.isEmpty()) return ""
        val putInfo = LegadoRuleAnalyzer.extractPuts(rule)
        for ((k, v) in putInfo.puts) {
            runtime.putVar(k, evalRuleString(content, v, baseUrl, runtime, key, page, book, chapter))
        }
        val cleaned = putInfo.cleanedRule
        if (cleaned.isEmpty()) return ""

        val segments = LegadoRuleAnalyzer.splitJsSegments(cleaned)
        var value: Any? = content
        for (seg in segments) {
            value = if (seg.isJs) {
                runtime.eval(
                    script = seg.content,
                    result = value,
                    baseUrl = baseUrl,
                    src = content?.toString() ?: "",
                    key = key,
                    page = page,
                    book = book,
                    chapter = chapter
                )
            } else {
                evalPlainString(value, seg.content, baseUrl, runtime, key, page, book, chapter)
            }
        }
        return value?.toString()?.trim() ?: ""
    }

    fun evalRuleStringList(
        content: Any?,
        rawRule: String?,
        baseUrl: String,
        runtime: LegadoRhinoRuntime,
        key: String = "",
        page: Int = 1,
        book: Map<String, Any?>? = null,
        chapter: Map<String, Any?>? = null
    ): List<String> {
        val rule = rawRule?.trim() ?: return emptyList()
        if (rule.isEmpty()) return emptyList()

        val segments = LegadoRuleAnalyzer.splitJsSegments(rule)
        var value: Any? = content
        for (seg in segments) {
            value = if (seg.isJs) {
                runtime.eval(
                    script = seg.content,
                    result = value,
                    baseUrl = baseUrl,
                    src = content?.toString() ?: "",
                    key = key,
                    page = page,
                    book = book,
                    chapter = chapter
                )
            } else {
                evalPlainList(value, seg.content, baseUrl, runtime, key, page, book, chapter)
            }
        }
        return when (value) {
            is List<*> -> value.mapNotNull { it?.toString()?.trim() }.filter { it.isNotEmpty() }
            is String -> if (value.isBlank()) emptyList() else value.lines().map { it.trim() }.filter { it.isNotEmpty() }
            null -> emptyList()
            else -> listOf(value.toString().trim()).filter { it.isNotEmpty() }
        }
    }

    fun evalRuleElements(
        content: Any?,
        rawRule: String?,
        baseUrl: String,
        runtime: LegadoRhinoRuntime
    ): List<Any?> {
        val rule = rawRule?.trim() ?: return emptyList()
        if (rule.isEmpty()) return emptyList()
        val segments = LegadoRuleAnalyzer.splitJsSegments(rule)
        var value: Any? = content
        for (seg in segments) {
            value = if (seg.isJs) {
                runtime.eval(seg.content, result = value, baseUrl = baseUrl, src = content?.toString() ?: "")
            } else {
                val r = seg.content.trim()
                when {
                    r.startsWith("@json:", true) || r.startsWith("$.") || r.startsWith("$[") ||
                        (value is String && LegadoParsers.isJsonText(value)) ->
                        LegadoParsers.getJsonList(value, r)
                    r.startsWith("@xpath:", true) || r.startsWith("//") ->
                        LegadoParsers.getXPathNodes(value, r)
                    r.startsWith(":") ->
                        LegadoParsers.getRegexMatches(value, r)
                    else ->
                        LegadoParsers.parseElements(value, r, baseUrl)
                }
            }
        }
        return when (value) {
            is List<*> -> value
            is Iterable<*> -> value.toList()
            null -> emptyList()
            else -> listOf(value)
        }
    }

    private fun evalPlainString(
        content: Any?,
        rule: String,
        baseUrl: String,
        runtime: LegadoRhinoRuntime,
        key: String,
        page: Int,
        book: Map<String, Any?>?,
        chapter: Map<String, Any?>?
    ): String {
        val orParts = LegadoRuleAnalyzer.splitTopLevel(rule, "||")
        for (alt in orParts) {
            val trimmed = alt.trim()
            if (trimmed.isEmpty()) continue
            val andParts = LegadoRuleAnalyzer.splitTopLevel(trimmed, "&&")
            val pieces = mutableListOf<String>()
            for (part in andParts) {
                val res = evalAtomicList(content, part.trim(), baseUrl, runtime, key, page, book, chapter)
                if (res.isNotEmpty()) pieces.add(res.joinToString("\n"))
            }
            if (pieces.isNotEmpty()) return pieces.joinToString("\n")
        }
        return ""
    }

    private fun evalPlainList(
        content: Any?,
        rule: String,
        baseUrl: String,
        runtime: LegadoRhinoRuntime,
        key: String,
        page: Int,
        book: Map<String, Any?>?,
        chapter: Map<String, Any?>?
    ): List<String> {
        val orParts = LegadoRuleAnalyzer.splitTopLevel(rule, "||")
        for (alt in orParts) {
            val trimmed = alt.trim()
            if (trimmed.isEmpty()) continue
            val interParts = LegadoRuleAnalyzer.splitTopLevel(trimmed, "%%")
            if (interParts.size > 1) {
                val lists = interParts.map { evalAtomicList(content, it.trim(), baseUrl, runtime, key, page, book, chapter) }
                val maxLen = lists.maxOfOrNull { it.size } ?: 0
                val out = mutableListOf<String>()
                for (i in 0 until maxLen) {
                    for (l in lists) {
                        if (i < l.size) out.add(l[i])
                    }
                }
                if (out.isNotEmpty()) return out
                continue
            }
            val andParts = LegadoRuleAnalyzer.splitTopLevel(trimmed, "&&")
            val out = mutableListOf<String>()
            for (p in andParts) {
                out.addAll(evalAtomicList(content, p.trim(), baseUrl, runtime, key, page, book, chapter))
            }
            if (out.isNotEmpty()) return out
        }
        return emptyList()
    }

    private fun evalAtomicList(
        content: Any?,
        rawRule: String,
        baseUrl: String,
        runtime: LegadoRhinoRuntime,
        key: String,
        page: Int,
        book: Map<String, Any?>?,
        chapter: Map<String, Any?>?
    ): List<String> {
        if (rawRule.isEmpty()) return emptyList()
        // Handle @get:{key}
        var rule = rawRule.replace(Regex("""@get:\{([^}]+)\}""", RegexOption.IGNORE_CASE)) { m ->
            runtime.getVar(m.groupValues[1].trim())
        }
        val chain = LegadoRuleAnalyzer.splitRegexChain(rule)
        var base = chain.baseRule.trim()

        // Inline `{{...}}` inside base rule
        if (base.contains("{{")) {
            base = LegadoRuleAnalyzer.replaceInlineTemplates(base) { expr ->
                when (expr) {
                    "key", "searchKey", "keyword" -> key
                    "page" -> page.toString()
                    else -> {
                        val jsOut = runtime.eval(expr, result = content, baseUrl = baseUrl, key = key, page = page, book = book, chapter = chapter)
                        jsOut?.toString()
                            ?: evalPlainString(content, expr, baseUrl, runtime, key, page, book, chapter)
                    }
                }
            }
        }

        val rawList: List<String> = when {
            base.isEmpty() -> emptyList()
            base.startsWith("@json:", true) || base.startsWith("$.") || base.startsWith("$[") ->
                LegadoParsers.getJsonStrings(normalizeJsonContent(content), base)
            base.startsWith("@xpath:", true) || base.startsWith("//") ->
                LegadoParsers.getXPathStrings(content, base)
            base.startsWith(":") || base.startsWith("@regex:", true) ->
                LegadoParsers.getRegexStrings(content, base)
            content is Map<*, *> -> {
                val v = content[base]
                if (v != null) listOf(v.toString()) else emptyList()
            }
            content is JSONObject -> {
                val v = content.opt(base)
                if (v != null && v != JSONObject.NULL) listOf(v.toString()) else emptyList()
            }
            content is String && LegadoParsers.isJsonText(content) && !base.startsWith("@css:", true) -> {
                val fromJson = LegadoParsers.getJsonStrings(content, if (base.startsWith("$")) base else "$.$base")
                if (fromJson.isNotEmpty()) fromJson else LegadoParsers.getJsoupStrings(content, base, baseUrl)
            }
            else -> LegadoParsers.getJsoupStrings(content, base, baseUrl)
        }

        if (chain.regex == null) return rawList
        return rawList.map { item ->
            LegadoParsers.applyRegexReplace(item, chain.regex, chain.replacement, chain.replaceFirst).trim()
        }.filter { it.isNotEmpty() }
    }

    private fun normalizeJsonContent(content: Any?): Any? {
        return when (content) {
            is Map<*, *> -> JSONObject(content).toString()
            is List<*> -> JSONArray(content).toString()
            else -> content
        }
    }

    private val gson = Gson()

    private fun execHttp(
        source: JSONObject,
        req: ParsedUrlRequest,
        timeoutMs: Int = 0,
        cancelGroup: String = ""
    ): LegadoHttpResponse = LegadoHttpClient.execute(
        req,
        sourceKey = source.optString("bookSourceUrl", ""),
        concurrentRate = source.optString("concurrentRate", ""),
        timeoutMs = timeoutMs,
        cancelGroup = cancelGroup
    )

    private fun applyLoginCheckJs(
        source: JSONObject,
        runtime: LegadoRhinoRuntime,
        resp: LegadoHttpResponse
    ): String {
        val checkJs = source.optString("loginCheckJs", "").trim()
        if (checkJs.isEmpty()) return resp.body
        return try {
            val out = runtime.eval(
                script = checkJs,
                result = resp.body,
                baseUrl = resp.url,
                src = resp.body
            )
            if (out is String && out.isNotEmpty()) out else resp.body
        } catch (_: Throwable) {
            resp.body
        }
    }

    /**
     * Evaluate a rule while preserving JSON/Map/List objects (used for `ruleBookInfo.init`).
     */
    private fun evalRuleRaw(
        content: Any?,
        rawRule: String?,
        baseUrl: String,
        runtime: LegadoRhinoRuntime,
        book: Map<String, Any?>? = null
    ): Any? {
        val rule = rawRule?.trim() ?: return content
        if (rule.isEmpty()) return content
        val segments = LegadoRuleAnalyzer.splitJsSegments(rule)
        var value: Any? = content
        for (seg in segments) {
            value = if (seg.isJs) {
                runtime.eval(
                    script = seg.content,
                    result = value,
                    baseUrl = baseUrl,
                    src = content?.toString() ?: "",
                    book = book
                )
            } else {
                val r = seg.content.trim()
                when {
                    r.startsWith("@json:", true) || r.startsWith("$.") || r.startsWith("$[") -> {
                        val list = LegadoParsers.getJsonList(normalizeJsonContent(value), r)
                        when {
                            list.size == 1 -> list.first()
                            list.isNotEmpty() -> JSONArray(list.map { toJsonFriendly(it) }).toString()
                            else -> ""
                        }
                    }
                    else -> evalPlainString(value, r, baseUrl, runtime, "", 1, book, null)
                }
            }
        }
        return when (value) {
            is JSONObject, is JSONArray, is String -> value
            is Map<*, *>, is List<*> -> gson.toJson(value)
            null -> ""
            else -> value.toString()
        }
    }

    private fun toJsonFriendly(v: Any?): Any? = when (v) {
        is Map<*, *> -> JSONObject(v)
        is List<*> -> JSONArray(v)
        else -> v
    }

    // =========================================================================
    // Public WebBook API
    // =========================================================================

    fun search(
        sourceJsonStr: String,
        key: String,
        page: Int = 1,
        timeoutMs: Int = 12000,
        cancelGroup: String = ""
    ): String {
        if (LegadoHttpClient.isGroupCancelled(cancelGroup)) {
            return JSONObject().put("books", JSONArray()).put("logs", JSONArray()).toString()
        }
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val searchUrl = source.optString("searchUrl", "")
        if (searchUrl.isBlank()) {
            return JSONObject().put("books", JSONArray()).put("logs", JSONArray(runtime.logs)).toString()
        }
        val req = LegadoAnalyzeUrl.buildRequest(
            rawUrlTemplate = searchUrl,
            baseUrl = source.optString("bookSourceUrl", ""),
            sourceJson = source,
            runtime = runtime,
            key = key,
            page = page
        )
        val resp = execHttp(source, req, timeoutMs = timeoutMs, cancelGroup = cancelGroup)
        val body = applyLoginCheckJs(source, runtime, resp)
        val rule = source.optJSONObject("ruleSearch") ?: JSONObject()
        val books = parseBookList(body, resp.url, source, rule, runtime, key, page)

        // Fallback: search redirected straight to a book detail page (302 / bookUrlPattern match)
        if (books.length() == 0 && resp.statusCode in 200..399) {
            val infoRule = source.optJSONObject("ruleBookInfo")
            val pattern = source.optString("bookUrlPattern", "").trim()
            val matchesPattern = pattern.isNotEmpty() && try {
                Regex(pattern).containsMatchIn(resp.url)
            } catch (_: Exception) {
                false
            }
            val redirected = resp.url != req.url && (infoRule?.optString("name")?.isNotBlank() == true)
            if (infoRule != null && (matchesPattern || redirected)) {
                var detailBody: Any? = body
                val init = infoRule.optString("init", "")
                if (init.isNotBlank()) {
                    val initOut = evalRuleRaw(detailBody, init, resp.url, runtime)
                    if (initOut != null && initOut.toString().isNotBlank()) detailBody = initOut
                }
                val name = evalRuleString(detailBody, infoRule.optString("name"), resp.url, runtime)
                if (name.isNotBlank()) {
                    val author = evalRuleString(detailBody, infoRule.optString("author"), resp.url, runtime)
                    val intro = stripHtml(evalRuleString(detailBody, infoRule.optString("intro"), resp.url, runtime))
                    val kind = evalRuleString(detailBody, infoRule.optString("kind"), resp.url, runtime)
                    val lastChapter = evalRuleString(detailBody, infoRule.optString("lastChapter"), resp.url, runtime)
                    val updateTime = evalRuleString(detailBody, infoRule.optString("updateTime"), resp.url, runtime)
                    val coverRaw = evalRuleString(detailBody, infoRule.optString("coverUrl"), resp.url, runtime)
                    val tocRaw = evalRuleString(detailBody, infoRule.optString("tocUrl"), resp.url, runtime)
                    val tocUrl = if (tocRaw.isNotBlank()) LegadoAnalyzeUrl.resolveUrl(tocRaw, resp.url) else resp.url
                    books.put(
                        JSONObject()
                            .put("origin", source.optString("bookSourceUrl", ""))
                            .put("originName", source.optString("bookSourceName", ""))
                            .put("name", name)
                            .put("author", author)
                            .put("intro", intro)
                            .put("kind", kind)
                            .put("lastChapter", lastChapter)
                            .put("latestChapterTitle", lastChapter)
                            .put("updateTime", updateTime)
                            .put("time", updateTime)
                            .put("bookUrl", resp.url)
                            .put("tocUrl", tocUrl)
                            .put("coverUrl", if (coverRaw.isNotBlank()) LegadoAnalyzeUrl.resolveUrl(coverRaw, resp.url) else "")
                    )
                }
            }
        }

        return JSONObject()
            .put("books", books)
            .put("url", resp.url)
            .put("logs", JSONArray(runtime.logs))
            .toString()
    }

    fun evalExploreUrl(sourceJsonStr: String): String {
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val raw = source.optString("exploreUrl", "").trim()
        if (raw.isEmpty()) return "[]"
        val evaluated = if (raw.contains("@js:", true) || raw.contains("<js>", true)) {
            try {
                val segments = LegadoRuleAnalyzer.splitJsSegments(raw)
                var v: Any? = ""
                for (seg in segments) {
                    v = if (seg.isJs) runtime.eval(
                        seg.content,
                        result = v,
                        baseUrl = source.optString("bookSourceUrl", "")
                    ) else seg.content
                }
                v?.toString()?.trim() ?: ""
            } catch (_: Exception) {
                return "[]"
            }
        } else {
            raw
        }

        val out = JSONArray()
        if (evaluated.startsWith("[")) {
            try {
                val arr = JSONArray(evaluated)
                for (i in 0 until arr.length()) {
                    val obj = arr.optJSONObject(i) ?: continue
                    val title = obj.optString("title", "").trim()
                    val url = obj.optString("url", "").trim()
                    if (title.isNotEmpty() && url.isNotEmpty()) {
                        out.put(JSONObject().put("title", title).put("url", url))
                    }
                }
                return out.toString()
            } catch (_: Exception) {
                try {
                    val reader = JsonReader(StringReader(evaluated)).apply { isLenient = true }
                    val parsed = JsonParser.parseReader(reader)
                    if (parsed.isJsonArray) {
                        for (el in parsed.asJsonArray) {
                            if (!el.isJsonObject) continue
                            val obj = el.asJsonObject
                            val title = obj.get("title")?.takeIf { !it.isJsonNull }?.asString?.trim() ?: ""
                            val url = obj.get("url")?.takeIf { !it.isJsonNull }?.asString?.trim() ?: ""
                            if (title.isNotEmpty() && url.isNotEmpty()) {
                                out.put(JSONObject().put("title", title).put("url", url))
                            }
                        }
                        return out.toString()
                    }
                } catch (_: Exception) {
                }
            }
        }
        val entries = evaluated.split(Regex("""(&&|\r?\n)+"""))
        for (entry in entries) {
            val line = entry.trim()
            if (line.isEmpty() || line.startsWith("#")) continue
            val sep = line.indexOf("::")
            var title = ""
            var url = ""
            if (sep > 0) {
                title = line.substring(0, sep).trim()
                url = line.substring(sep + 2).trim()
            } else {
                val comma = line.indexOf(",")
                if (comma > 0) {
                    val left = line.substring(0, comma).trim()
                    val right = line.substring(comma + 1).trim()
                    if (left.isNotEmpty() &&
                        !left.startsWith("http://", true) &&
                        !left.startsWith("https://", true) &&
                        !left.startsWith("/") &&
                        (right.startsWith("http://", true) ||
                            right.startsWith("https://", true) ||
                            right.startsWith("/"))
                    ) {
                        title = left
                        url = right
                    }
                }
            }
            if (title.isNotEmpty() && url.isNotEmpty()) {
                out.put(JSONObject().put("title", title).put("url", url))
            }
        }
        return out.toString()
    }

    private fun mergeExploreRule(source: JSONObject): JSONObject {
        val er = source.optJSONObject("ruleExplore")
        val sr = source.optJSONObject("ruleSearch")
        if (er == null || er.optString("bookList").isBlank()) {
            return sr ?: JSONObject()
        }
        val merged = JSONObject()
        if (sr != null) {
            val keys = sr.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                merged.put(k, sr.opt(k))
            }
        }
        val fieldKeys = arrayOf(
            "bookList",
            "name",
            "author",
            "intro",
            "kind",
            "lastChapter",
            "updateTime",
            "bookUrl",
            "coverUrl",
            "wordCount"
        )
        for (k in fieldKeys) {
            val v = er.optString(k, "")
            if (v.isNotBlank()) {
                merged.put(k, v)
            }
        }
        return merged
    }

    fun explore(
        sourceJsonStr: String,
        exploreUrl: String,
        page: Int = 1,
        timeoutMs: Int = 12000,
        cancelGroup: String = ""
    ): String {
        if (LegadoHttpClient.isGroupCancelled(cancelGroup)) {
            return JSONObject().put("books", JSONArray()).put("logs", JSONArray()).toString()
        }
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val req = LegadoAnalyzeUrl.buildRequest(
            rawUrlTemplate = exploreUrl,
            baseUrl = source.optString("bookSourceUrl", ""),
            sourceJson = source,
            runtime = runtime,
            page = page
        )
        val resp = execHttp(source, req, timeoutMs = timeoutMs, cancelGroup = cancelGroup)
        val body = applyLoginCheckJs(source, runtime, resp)
        val rule = mergeExploreRule(source)
        val books = parseBookList(body, resp.url, source, rule, runtime, "", page)
        return JSONObject()
            .put("books", books)
            .put("url", resp.url)
            .put("logs", JSONArray(runtime.logs))
            .toString()
    }

    private fun parseBookList(
        body: String,
        baseUrl: String,
        source: JSONObject,
        rule: JSONObject,
        runtime: LegadoRhinoRuntime,
        key: String,
        page: Int
    ): JSONArray {
        val out = JSONArray()
        val listRule = rule.optString("bookList", "")
        if (listRule.isBlank()) return out
        val origin = source.optString("bookSourceUrl", "")
        val originName = source.optString("bookSourceName", "")
        val items = evalRuleElements(body, listRule, baseUrl, runtime)
        for (item in items) {
            val name = evalRuleString(item, rule.optString("name"), baseUrl, runtime, key, page)
            val bookUrlRaw = evalRuleString(item, rule.optString("bookUrl"), baseUrl, runtime, key, page)
            if (name.isEmpty() || bookUrlRaw.isEmpty()) continue
            val author = evalRuleString(item, rule.optString("author"), baseUrl, runtime, key, page)
            val intro = evalRuleString(item, rule.optString("intro"), baseUrl, runtime, key, page)
            val kind = evalRuleString(item, rule.optString("kind"), baseUrl, runtime, key, page)
            val lastChapter = evalRuleString(item, rule.optString("lastChapter"), baseUrl, runtime, key, page)
            val updateTime = evalRuleString(item, rule.optString("updateTime"), baseUrl, runtime, key, page)
            val coverRaw = evalRuleString(item, rule.optString("coverUrl"), baseUrl, runtime, key, page)
            val wordCount = evalRuleString(item, rule.optString("wordCount"), baseUrl, runtime, key, page)

            out.put(
                JSONObject()
                    .put("origin", origin)
                    .put("originName", originName)
                    .put("name", name)
                    .put("author", author)
                    .put("intro", stripHtml(intro))
                    .put("kind", kind)
                    .put("lastChapter", lastChapter)
                    .put("latestChapterTitle", lastChapter)
                    .put("updateTime", updateTime)
                    .put("time", updateTime)
                    .put("wordCount", wordCount)
                    .put("bookUrl", LegadoAnalyzeUrl.resolveUrl(bookUrlRaw, baseUrl))
                    .put("coverUrl", if (coverRaw.isNotEmpty()) LegadoAnalyzeUrl.resolveUrl(coverRaw, baseUrl) else "")
            )
        }
        return out
    }

    fun getBookInfo(
        sourceJsonStr: String,
        bookUrl: String,
        bookJsonStr: String? = null,
        timeoutMs: Int = 20000,
        maxTocPages: Int = 30,
        cancelGroup: String = ""
    ): String {
        val deadlineMs = System.currentTimeMillis() + timeoutMs.toLong().coerceIn(3000L, 60000L)
        fun remainingMs(): Int = (deadlineMs - System.currentTimeMillis()).toInt().coerceAtLeast(1500)
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val bookMap: Map<String, Any?>? = bookJsonStr
            ?.takeIf { it.isNotBlank() }
            ?.let { raw ->
                try {
                    val obj = JSONObject(raw)
                    val m = linkedMapOf<String, Any?>()
                    val keys = obj.keys()
                    while (keys.hasNext()) {
                        val k = keys.next()
                        m[k] = obj.opt(k)
                    }
                    m
                } catch (_: Exception) {
                    null
                }
            }
        val req = LegadoAnalyzeUrl.buildRequest(
            rawUrlTemplate = bookUrl,
            baseUrl = source.optString("bookSourceUrl", ""),
            sourceJson = source,
            runtime = runtime,
            book = bookMap
        )
        val resp = execHttp(source, req, timeoutMs = remainingMs(), cancelGroup = cancelGroup)
        var body: Any? = applyLoginCheckJs(source, runtime, resp)
        val rule = source.optJSONObject("ruleBookInfo") ?: JSONObject()
        val init = rule.optString("init", "")
        if (init.isNotBlank()) {
            val initOut = evalRuleRaw(body, init, resp.url, runtime, book = bookMap)
            if (initOut != null && initOut.toString().isNotBlank()) body = initOut
        }
        val name = evalRuleString(body, rule.optString("name"), resp.url, runtime, book = bookMap)
        val author = evalRuleString(body, rule.optString("author"), resp.url, runtime, book = bookMap)
        val intro = stripHtml(evalRuleString(body, rule.optString("intro"), resp.url, runtime, book = bookMap))
        val kind = evalRuleString(body, rule.optString("kind"), resp.url, runtime, book = bookMap)
        val lastChapter = evalRuleString(body, rule.optString("lastChapter"), resp.url, runtime, book = bookMap)
        val updateTime = evalRuleString(body, rule.optString("updateTime"), resp.url, runtime, book = bookMap)
        val coverRaw = evalRuleString(body, rule.optString("coverUrl"), resp.url, runtime, book = bookMap)
        val tocRaw = evalRuleString(body, rule.optString("tocUrl"), resp.url, runtime, book = bookMap)
            .ifBlank { bookMap?.get("tocUrl")?.toString()?.trim() ?: "" }
        val tocUrl = if (tocRaw.isNotBlank()) LegadoAnalyzeUrl.resolveUrl(tocRaw, resp.url) else resp.url

        val chapters = if (resp.statusCode in 200..399) {
            parseChapterListFromPage(
                source,
                runtime,
                body,
                resp.url,
                tocUrl,
                bookMap,
                deadlineMs = deadlineMs,
                maxTocPages = maxTocPages.coerceIn(1, 30),
                cancelGroup = cancelGroup
            )
        } else {
            JSONArray()
        }
        return JSONObject()
            .put("name", name)
            .put("author", author)
            .put("intro", intro)
            .put("kind", kind)
            .put("lastChapter", lastChapter)
            .put("updateTime", updateTime)
            .put("coverUrl", if (coverRaw.isNotBlank()) LegadoAnalyzeUrl.resolveUrl(coverRaw, resp.url) else "")
            .put("tocUrl", tocUrl)
            .put("statusCode", resp.statusCode)
            .put("chapters", chapters)
            .put("logs", JSONArray(runtime.logs))
            .toString()
    }

    private fun parseChapterListFromPage(
        source: JSONObject,
        runtime: LegadoRhinoRuntime,
        initialBody: Any?,
        initialUrl: String,
        tocUrl: String,
        bookMap: Map<String, Any?>? = null,
        deadlineMs: Long = Long.MAX_VALUE,
        maxTocPages: Int = 30,
        cancelGroup: String = ""
    ): JSONArray {
        val rule = source.optJSONObject("ruleToc") ?: JSONObject()
        val rawListRule = rule.optString("chapterList", "").trim()
        val reversed = rawListRule.startsWith("-")
        val listRule = if (reversed) rawListRule.substring(1).trim() else rawListRule
        val nameRule = rule.optString("chapterName", "")
        val urlRule = rule.optString("chapterUrl", "").ifBlank { "tag.a@href" }
        val nextRule = rule.optString("nextTocUrl", "")
        val preJs = rule.optString("preUpdateJs", "")
        val formatJs = rule.optString("formatJs", "").trim()

        var currentBody: Any? = initialBody
        var currentUrl = initialUrl
        if (tocUrl.isNotBlank() && tocUrl != initialUrl) {
            val rem = (deadlineMs - System.currentTimeMillis()).toInt().coerceAtLeast(1500)
            val tocReq = LegadoAnalyzeUrl.buildRequest(tocUrl, initialUrl, source, runtime, book = bookMap)
            val tocResp = execHttp(source, tocReq, timeoutMs = rem, cancelGroup = cancelGroup)
            currentBody = applyLoginCheckJs(source, runtime, tocResp)
            currentUrl = tocResp.url
        }

        val rawCollected = mutableListOf<Pair<String, String>>()
        val visitedPages = hashSetOf<String>()
        val queue = ArrayDeque<String>()
        var pageCount = 0

        while (pageCount < maxTocPages) {
            if (LegadoHttpClient.isGroupCancelled(cancelGroup)) break
            visitedPages.add(currentUrl)
            pageCount++
            if (preJs.isNotBlank()) {
                val pre = runtime.eval(preJs, result = currentBody, baseUrl = currentUrl, book = bookMap)
                if (pre != null && pre.toString().isNotBlank()) currentBody = pre
            }
            val items = evalRuleElements(currentBody, listRule, currentUrl, runtime)
            for (item in items) {
                val titles = if (nameRule.isNotBlank()) {
                    evalRuleStringList(item, nameRule, currentUrl, runtime, book = bookMap)
                } else {
                    emptyList()
                }
                val hrefs = evalRuleStringList(item, urlRule, currentUrl, runtime, book = bookMap)
                val n = minOf(titles.size, hrefs.size)
                for (i in 0 until n) {
                    val t = titles[i].trim()
                    val h = hrefs[i].trim()
                    if (t.isEmpty() || h.isEmpty()) continue
                    if (h.startsWith("javascript:", true) || h.startsWith("mailto:", true)) continue
                    val full = LegadoAnalyzeUrl.resolveUrl(h, currentUrl)
                    if (full.isEmpty()) continue
                    rawCollected.add(t to full)
                }
            }
            if (nextRule.isNotBlank()) {
                val nextCandidates = evalRuleStringList(currentBody, nextRule, currentUrl, runtime, book = bookMap)
                for (rawNext in nextCandidates) {
                    val resolved = LegadoAnalyzeUrl.resolveUrl(rawNext, currentUrl)
                    if (resolved.isNotBlank() && resolved !in visitedPages && resolved !in queue) {
                        queue.addLast(resolved)
                    }
                }
            }
            val nextUrl = queue.pollFirst() ?: break
            val rem = (deadlineMs - System.currentTimeMillis()).toInt()
            if (rem < 1200) break
            val nextReq = LegadoAnalyzeUrl.buildRequest(nextUrl, currentUrl, source, runtime, book = bookMap)
            val nextResp = execHttp(source, nextReq, timeoutMs = rem, cancelGroup = cancelGroup)
            currentBody = applyLoginCheckJs(source, runtime, nextResp)
            currentUrl = nextResp.url
        }

        // Legado 3.0 目录去重规则：若 `-` 倒序则先反转，再按 URL 保留「最后一次出现」，剥离笔趣阁等站点顶部的「最新章节」倒序区。
        if (reversed) rawCollected.reverse()
        val deduped = ArrayList<Pair<String, String>>(rawCollected.size)
        val seenUrls = HashSet<String>(rawCollected.size)
        for (i in rawCollected.size - 1 downTo 0) {
            val pair = rawCollected[i]
            if (seenUrls.add(pair.second)) {
                deduped.add(pair)
            }
        }
        deduped.reverse()

        val arr = JSONArray()
        for (idx in deduped.indices) {
            var t = deduped[idx].first
            val full = deduped[idx].second
            if (formatJs.isNotEmpty()) {
                val fmt = runtime.eval(
                    script = formatJs,
                    result = t,
                    baseUrl = currentUrl,
                    book = bookMap,
                    chapter = mapOf("title" to t, "url" to full, "index" to idx),
                    title = t
                )?.toString()?.trim()
                if (!fmt.isNullOrEmpty()) t = fmt
            }
            arr.put(JSONObject().put("title", t).put("href", full))
        }
        return arr
    }

    private fun parseJsonToMap(raw: String?): Map<String, Any?>? {
        if (raw.isNullOrBlank()) return null
        return try {
            val obj = JSONObject(raw)
            val m = linkedMapOf<String, Any?>()
            val keys = obj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                m[k] = obj.opt(k)
            }
            m
        } catch (_: Exception) {
            null
        }
    }

    private val audioExtRegex = Regex(
        """https?://[^\s"'<>\\]+?\.(?:mp3|m4a|aac|ogg|wav|flac|m3u8|mp4)(?:\?[^\s"'<>\\]*)?""",
        RegexOption.IGNORE_CASE
    )
    private val anyHttpUrlRegex = Regex("""https?://[^\s"'<>\\]+""", RegexOption.IGNORE_CASE)
    private val imageExtRegex = Regex(
        """\.(?:jpe?g|png|webp|gif|avif|bmp)(?:[?#][^\s"'<>]*)?$""",
        RegexOption.IGNORE_CASE
    )

    private fun extractAudioUrl(raw: String, baseUrl: String): String {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return ""
        if (trimmed.startsWith("http://", true) || trimmed.startsWith("https://", true)) {
            if (!trimmed.contains('<') && !trimmed.contains('\n')) return trimmed
        }
        if (trimmed.contains('<')) {
            try {
                val doc = Jsoup.parse(trimmed, baseUrl)
                val audioEl = doc.selectFirst("audio[src], audio[data-src], source[src], source[data-src]")
                val src = audioEl?.attr("src")?.ifBlank { audioEl.attr("data-src") }?.trim() ?: ""
                if (src.isNotEmpty()) {
                    return LegadoAnalyzeUrl.resolveUrl(src, baseUrl)
                }
            } catch (_: Exception) {
            }
        }
        audioExtRegex.find(trimmed)?.value?.let { return it }
        anyHttpUrlRegex.find(trimmed)?.value?.let { return it }
        return if (!trimmed.contains(' ') && !trimmed.contains('<')) {
            LegadoAnalyzeUrl.resolveUrl(trimmed, baseUrl)
        } else {
            ""
        }
    }

    private fun buildPlaybackHeaders(
        source: JSONObject,
        runtime: LegadoRhinoRuntime,
        baseUrl: String,
        finalUrl: String,
        extraHeaders: Map<String, String> = emptyMap()
    ): LinkedHashMap<String, String> {
        val headers = linkedMapOf<String, String>()
        val sourceHeader = source.optString("header", "").trim()
        if (sourceHeader.isNotEmpty()) {
            try {
                val parsed = LegadoAnalyzeUrl.buildRequest(
                    rawUrlTemplate = finalUrl.ifBlank { baseUrl },
                    baseUrl = baseUrl,
                    sourceJson = source,
                    runtime = runtime
                )
                headers.putAll(parsed.headers)
            } catch (_: Exception) {
            }
        }
        for ((k, v) in extraHeaders) {
            if (k.isNotBlank() && v.isNotBlank()) headers[k] = v
        }
        if (headers.keys.none { it.equals("User-Agent", ignoreCase = true) }) {
            headers["User-Agent"] = LegadoHttpClient.DEFAULT_UA
        }
        if (headers.keys.none { it.equals("Referer", ignoreCase = true) } && baseUrl.isNotBlank()) {
            headers["Referer"] = baseUrl
        }
        if (headers.keys.none { it.equals("Cookie", ignoreCase = true) } && finalUrl.isNotBlank()) {
            val c = LegadoHttpClient.getCookie(finalUrl)
            if (c.isNotBlank()) headers["Cookie"] = c
        }
        return headers
    }

    fun getContent(
        sourceJsonStr: String,
        chapterUrl: String,
        nextChapterUrl: String = "",
        bookJsonStr: String? = null,
        chapterJsonStr: String? = null
    ): String {
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val bookSourceType = source.optInt("bookSourceType", 0)
        val rule = source.optJSONObject("ruleContent") ?: JSONObject()
        val contentRule = rule.optString("content", "")
        val nextContentRule = rule.optString("nextContentUrl", "")
        val replaceRegex = rule.optString("replaceRegex", "")
        val webJs = rule.optString("webJs", "").takeIf { it.isNotBlank() }
        val sourceRegex = rule.optString("sourceRegex", "").takeIf { it.isNotBlank() }
        val bookMap = parseJsonToMap(bookJsonStr)
        val chapterMap = parseJsonToMap(chapterJsonStr) ?: mapOf("url" to chapterUrl)
        val sourceBase = source.optString("bookSourceUrl", "")

        // Audiobook branch (`bookSourceType == 1`)
        if (bookSourceType == 1) {
            if (contentRule.isBlank() && sourceRegex == null && webJs == null) {
                val req = LegadoAnalyzeUrl.buildRequest(
                    chapterUrl,
                    sourceBase,
                    source,
                    runtime,
                    book = bookMap,
                    chapter = chapterMap
                )
                val headers = buildPlaybackHeaders(source, runtime, sourceBase, req.url, req.headers)
                return JSONObject()
                    .put("content", req.url)
                    .put("audioUrl", req.url)
                    .put("headers", JSONObject(headers))
                    .put("url", chapterUrl)
                    .put("logs", JSONArray(runtime.logs))
                    .toString()
            }
            val req = LegadoAnalyzeUrl.buildRequest(
                chapterUrl,
                sourceBase,
                source,
                runtime,
                book = bookMap,
                chapter = chapterMap
            ).let {
                if (webJs != null || sourceRegex != null) {
                    it.copy(useWebView = true, webJs = webJs, sourceRegex = sourceRegex)
                } else {
                    it
                }
            }
            val resp = execHttp(source, req)
            val body = applyLoginCheckJs(source, runtime, resp)
            val raw = if (contentRule.isNotBlank()) {
                evalRuleString(body, contentRule, resp.url, runtime, book = bookMap, chapter = chapterMap)
            } else {
                body
            }
            val audioCandidate = extractAudioUrl(raw, resp.url)
                .ifBlank { extractAudioUrl(body, resp.url) }
            if (audioCandidate.isBlank()) {
                return JSONObject()
                    .put("content", "")
                    .put("audioUrl", "")
                    .put("headers", JSONObject())
                    .put("url", chapterUrl)
                    .put("logs", JSONArray(runtime.logs))
                    .toString()
            }
            val playReq = LegadoAnalyzeUrl.buildRequest(
                audioCandidate,
                resp.url,
                source,
                runtime,
                book = bookMap,
                chapter = chapterMap
            )
            val headers = buildPlaybackHeaders(source, runtime, resp.url, playReq.url, playReq.headers)
            return JSONObject()
                .put("content", playReq.url)
                .put("audioUrl", playReq.url)
                .put("headers", JSONObject(headers))
                .put("url", chapterUrl)
                .put("logs", JSONArray(runtime.logs))
                .toString()
        }

        val isManga = bookSourceType == 2
        val parts = mutableListOf<String>()
        val visited = hashSetOf<String>()
        var currentUrl = chapterUrl
        var lastRespUrl = chapterUrl
        var pageCount = 0

        while (currentUrl.isNotBlank() && pageCount < 25) {
            if (!visited.add(currentUrl)) break
            if (nextChapterUrl.isNotBlank() && currentUrl == nextChapterUrl) break
            pageCount++
            val req = LegadoAnalyzeUrl.buildRequest(
                currentUrl,
                sourceBase,
                source,
                runtime,
                book = bookMap,
                chapter = chapterMap
            ).let {
                if (webJs != null || sourceRegex != null) {
                    it.copy(useWebView = true, webJs = webJs, sourceRegex = sourceRegex)
                } else {
                    it
                }
            }
            val resp = execHttp(source, req)
            lastRespUrl = resp.url
            val body = applyLoginCheckJs(source, runtime, resp)
            val raw = evalRuleString(body, contentRule, resp.url, runtime, book = bookMap, chapter = chapterMap)
            var cleaned = stripHtmlPreserveParagraphs(raw, baseUrl = resp.url, isManga = isManga)
            if (replaceRegex.isNotBlank()) {
                cleaned = applyContentReplaceRegex(cleaned, replaceRegex)
            }
            if (cleaned.isNotBlank()) parts.add(cleaned)

            if (nextContentRule.isBlank()) break
            val nextRaw = evalRuleString(body, nextContentRule, resp.url, runtime, book = bookMap, chapter = chapterMap)
            if (nextRaw.isBlank()) break
            val resolvedNext = LegadoAnalyzeUrl.resolveUrl(nextRaw, resp.url)
            if (resolvedNext.isBlank() || resolvedNext in visited || resolvedNext == nextChapterUrl) break
            currentUrl = resolvedNext
        }

        val headers = buildPlaybackHeaders(source, runtime, lastRespUrl, lastRespUrl)
        return JSONObject()
            .put("content", parts.joinToString("\n\n"))
            .put("headers", JSONObject(headers))
            .put("url", chapterUrl)
            .put("logs", JSONArray(runtime.logs))
            .toString()
    }

    fun fetchImageBytes(
        sourceJsonStr: String,
        imageUrl: String,
        refererUrl: String = ""
    ): ByteArray {
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val sourceBase = source.optString("bookSourceUrl", "")
        val baseRef = refererUrl.ifBlank { sourceBase }
        val req = LegadoAnalyzeUrl.buildRequest(
            rawUrlTemplate = imageUrl,
            baseUrl = baseRef,
            sourceJson = source,
            runtime = runtime
        )
        val mergedHeaders = LinkedHashMap(req.headers)
        if (mergedHeaders.keys.none { it.equals("Referer", ignoreCase = true) } && baseRef.isNotBlank()) {
            mergedHeaders["Referer"] = baseRef
        }
        return LegadoHttpClient.executeBytes(req.copy(headers = mergedHeaders))
    }

    fun runLoginAction(
        sourceJsonStr: String,
        actionJs: String,
        loginInfoJson: String? = null
    ): String {
        val source = JSONObject(sourceJsonStr)
        val sourceKey = source.optString("bookSourceUrl", "")
        if (!loginInfoJson.isNullOrBlank() && sourceKey.isNotEmpty()) {
            LegadoRuntimeStore.putLoginInfo(sourceKey, loginInfoJson)
        }
        val runtime = LegadoRhinoRuntime(source)
        val loginUrl = source.optString("loginUrl", "").trim()
        val combined = buildString {
            if (loginUrl.isNotEmpty() && !loginUrl.startsWith("http://", true) && !loginUrl.startsWith("https://", true)) {
                val stripped = loginUrl
                    .removePrefix("@js:")
                    .removePrefix("<js>")
                    .removeSuffix("</js>")
                append(stripped)
                append('\n')
            }
            append(actionJs.removePrefix("@js:").removePrefix("<js>").removeSuffix("</js>"))
        }
        return try {
            val out = runtime.eval(script = combined, baseUrl = sourceKey)
            val cookie = if (sourceKey.isNotEmpty()) LegadoHttpClient.getCookie(sourceKey) else ""
            JSONObject()
                .put("ok", true)
                .put("result", out?.toString() ?: "")
                .put("cookie", cookie)
                .put("logs", JSONArray(runtime.logs))
                .toString()
        } catch (t: Throwable) {
            runtime.logs.add("loginAction error: ${t.message ?: t.javaClass.simpleName}")
            JSONObject()
                .put("ok", false)
                .put("result", "")
                .put("cookie", if (sourceKey.isNotEmpty()) LegadoHttpClient.getCookie(sourceKey) else "")
                .put("logs", JSONArray(runtime.logs))
                .toString()
        }
    }

    fun getReview(sourceJsonStr: String, reviewUrl: String): String {
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val rule = source.optJSONObject("ruleReview") ?: return "[]"
        val req = LegadoAnalyzeUrl.buildRequest(reviewUrl, source.optString("bookSourceUrl", ""), source, runtime)
        val resp = LegadoHttpClient.execute(req)
        val items = evalRuleElements(resp.body, rule.optString("reviewList"), resp.url, runtime)
        val out = JSONArray()
        for (item in items) {
            val content = evalRuleString(item, rule.optString("contentRule"), resp.url, runtime)
            if (content.isBlank()) continue
            out.put(
                JSONObject()
                    .put("author", evalRuleString(item, rule.optString("authorRule"), resp.url, runtime))
                    .put("content", stripHtml(content))
                    .put("time", evalRuleString(item, rule.optString("timeRule"), resp.url, runtime))
            )
        }
        return out.toString()
    }

    fun evalDictRule(dictRuleJsonStr: String, word: String): String {
        val rule = JSONObject(dictRuleJsonStr)
        val urlRule = rule.optString("urlRule", "")
        val showRule = rule.optString("showRule", "")
        val runtime = LegadoRhinoRuntime(JSONObject().put("bookSourceName", rule.optString("name", "dict")))
        val req = LegadoAnalyzeUrl.buildRequest(
            rawUrlTemplate = urlRule,
            baseUrl = "",
            sourceJson = JSONObject(),
            runtime = runtime,
            key = word
        )
        val body = if (req.url.startsWith("data:;base64,", true)) {
            val b64 = req.url.substringAfter("base64,")
            runtime.eval("java.base64Decode('$b64')")?.toString() ?: word
        } else {
            LegadoHttpClient.execute(req).body
        }
        val html = if (showRule.isNotBlank()) {
            evalRuleString(body, showRule, req.url, runtime, key = word)
        } else {
            body
        }
        return JSONObject()
            .put("name", rule.optString("name", ""))
            .put("html", html)
            .put("logs", JSONArray(runtime.logs))
            .toString()
    }

    fun fetchRssArticles(rssSourceJsonStr: String, sortUrl: String, page: Int = 1): String {
        val source = JSONObject(rssSourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val url = sortUrl.ifBlank { source.optString("sourceUrl", "") }
        val req = LegadoAnalyzeUrl.buildRequest(url, source.optString("sourceUrl", ""), source, runtime, page = page)
        val resp = LegadoHttpClient.execute(req)
        val ruleArticles = source.optString("ruleArticles", "")
        val out = JSONArray()
        if (ruleArticles.isNotBlank()) {
            val items = evalRuleElements(resp.body, ruleArticles, resp.url, runtime)
            for (item in items) {
                val title = evalRuleString(item, source.optString("ruleTitle"), resp.url, runtime)
                val linkRaw = evalRuleString(item, source.optString("ruleLink"), resp.url, runtime)
                if (title.isBlank() || linkRaw.isBlank()) continue
                out.put(
                    JSONObject()
                        .put("origin", source.optString("sourceUrl", ""))
                        .put("title", title)
                        .put("link", LegadoAnalyzeUrl.resolveUrl(linkRaw, resp.url))
                        .put("pubDate", evalRuleString(item, source.optString("rulePubDate"), resp.url, runtime))
                        .put("description", stripHtml(evalRuleString(item, source.optString("ruleDescription"), resp.url, runtime)))
                        .put("image", LegadoAnalyzeUrl.resolveUrl(evalRuleString(item, source.optString("ruleImage"), resp.url, runtime), resp.url))
                )
            }
        }
        return out.toString()
    }

    fun fetchRssContent(rssSourceJsonStr: String, articleUrl: String): String {
        val source = JSONObject(rssSourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val req = LegadoAnalyzeUrl.buildRequest(articleUrl, source.optString("sourceUrl", ""), source, runtime)
        val resp = LegadoHttpClient.execute(req)
        val ruleContent = source.optString("ruleContent", "")
        val html = if (ruleContent.isNotBlank()) {
            evalRuleString(resp.body, ruleContent, resp.url, runtime)
        } else {
            resp.body
        }
        return html
    }

    fun debugSource(sourceJsonStr: String, key: String): String {
        val steps = JSONArray()
        fun addStep(stage: String, ok: Boolean, detail: String) {
            steps.put(JSONObject().put("stage", stage).put("ok", ok).put("detail", detail))
        }
        try {
            val searchJson = JSONObject(search(sourceJsonStr, key, 1))
            val books = searchJson.optJSONArray("books") ?: JSONArray()
            val logs = searchJson.optJSONArray("logs") ?: JSONArray()
            addStep("搜索", books.length() > 0, "命中 ${books.length()} 本${if (logs.length() > 0) "\n日志: $logs" else ""}")
            if (books.length() > 0) {
                val firstBook = books.getJSONObject(0)
                val bookUrl = firstBook.optString("bookUrl")
                addStep("首本", true, "${firstBook.optString("name")} / ${firstBook.optString("author")}\n$bookUrl")
                val infoJson = JSONObject(getBookInfo(sourceJsonStr, bookUrl))
                val chapters = infoJson.optJSONArray("chapters") ?: JSONArray()
                addStep("详情/目录", chapters.length() > 0, "目录共 ${chapters.length()} 章")
                if (chapters.length() > 0) {
                    val ch0 = chapters.getJSONObject(0)
                    val contentJson = JSONObject(getContent(sourceJsonStr, ch0.optString("href")))
                    val text = contentJson.optString("content", "")
                    addStep("正文", text.isNotBlank(), "首章 ${ch0.optString("title")} · ${text.length} 字\n${text.take(180)}")
                }
            }
        } catch (e: Exception) {
            addStep("异常", false, e.message ?: e.toString())
        }
        return steps.toString()
    }

    private fun stripHtml(html: String): String {
        if (html.isBlank()) return ""
        return Jsoup.parse(html.replace(Regex("""<br\s*/?>""", RegexOption.IGNORE_CASE), "\n")).text().trim()
    }

    private fun stripHtmlPreserveParagraphs(
        html: String,
        baseUrl: String = "",
        isManga: Boolean = false
    ): String {
        if (html.isBlank()) return ""
        if (html.contains("<img", ignoreCase = true)) {
            val doc = Jsoup.parse(html, baseUrl)
            doc.select("script, style").remove()
            // Preserve image tags as markdown-like markers so both text & manga readers can render them
            for (img in doc.select("img")) {
                val attrs = listOf("data-src", "data-original", "data-lazy-src", "data-echo", "data-actualsrc", "src")
                var chosen = ""
                for (a in attrs) {
                    val v = img.attr(a).trim()
                    if (v.isEmpty()) continue
                    if (v.startsWith("data:image/gif", true) || v.startsWith("data:image/svg", true)) continue
                    chosen = v
                    break
                }
                if (chosen.isNotBlank()) {
                    val resolved = if (baseUrl.isNotBlank()) {
                        LegadoAnalyzeUrl.resolveUrl(chosen, baseUrl)
                    } else {
                        chosen
                    }
                    if (resolved.isNotBlank()) img.after("\n[img:$resolved]\n")
                }
                img.remove()
            }
            val cleanedHtml = doc.body().html()
                .replace(Regex("""<br\s*/?>""", RegexOption.IGNORE_CASE), "\n")
                .replace(Regex("""</p>""", RegexOption.IGNORE_CASE), "\n")
            return Jsoup.parse(cleanedHtml).wholeText()
                .lines().map { it.trim() }.filter { it.isNotEmpty() }.joinToString("\n\n")
        }
        if (isManga) {
            val imgLines = mutableListOf<String>()
            for (line in html.lines()) {
                val t = line.trim()
                if (t.isEmpty()) continue
                if (t.startsWith("[img:", true)) {
                    imgLines.add(t)
                } else if (t.startsWith("http://", true) || t.startsWith("https://", true)) {
                    imgLines.add("[img:$t]")
                } else if (imageExtRegex.containsMatchIn(t)) {
                    val resolved = if (baseUrl.isNotBlank()) LegadoAnalyzeUrl.resolveUrl(t, baseUrl) else t
                    if (resolved.isNotBlank()) imgLines.add("[img:$resolved]")
                }
            }
            if (imgLines.isNotEmpty()) return imgLines.joinToString("\n\n")
        }
        val normalized = html
            .replace(Regex("""<br\s*/?>""", RegexOption.IGNORE_CASE), "\n")
            .replace(Regex("""</p>""", RegexOption.IGNORE_CASE), "\n")
            .replace(Regex("""</div>""", RegexOption.IGNORE_CASE), "\n")
        val doc = Jsoup.parse(normalized)
        doc.select("script, style").remove()
        return doc.wholeText()
            .replace("\u00A0", " ")
            .lines()
            .map { it.trim() }
            .filter { it.isNotEmpty() }
            .joinToString("\n\n")
    }

    private fun applyContentReplaceRegex(text: String, raw: String): String {
        var out = text
        for (line in raw.split('\n')) {
            val trimmed = line.trim()
            if (trimmed.isEmpty()) continue
            val parts = trimmed.split("##")
            val regex = parts.getOrNull(0)?.trim() ?: continue
            if (regex.isEmpty()) continue
            val repl = parts.getOrNull(1) ?: ""
            out = LegadoParsers.applyRegexReplace(out, regex, repl, parts.size >= 3)
        }
        return out
    }
}
