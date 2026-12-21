package com.example.operit_flutter_project.legado

import org.json.JSONArray
import org.json.JSONObject
import org.jsoup.Jsoup
import org.jsoup.nodes.Element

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

    // =========================================================================
    // Public WebBook API
    // =========================================================================

    fun search(sourceJsonStr: String, key: String, page: Int = 1): String {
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
        val resp = LegadoHttpClient.execute(req)
        val rule = source.optJSONObject("ruleSearch") ?: JSONObject()
        val books = parseBookList(resp.body, resp.url, source, rule, runtime, key, page)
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
            val segments = LegadoRuleAnalyzer.splitJsSegments(raw)
            var v: Any? = ""
            for (seg in segments) {
                v = if (seg.isJs) runtime.eval(seg.content, result = v, baseUrl = source.optString("bookSourceUrl", "")) else seg.content
            }
            v?.toString()?.trim() ?: ""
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
            }
        }
        val entries = evaluated.split(Regex("""[\n\r&]+"""))
        for (entry in entries) {
            val line = entry.trim()
            if (line.isEmpty()) continue
            val sep = line.indexOf("::")
            if (sep > 0) {
                val title = line.substring(0, sep).trim()
                val url = line.substring(sep + 2).trim()
                if (title.isNotEmpty() && url.isNotEmpty()) {
                    out.put(JSONObject().put("title", title).put("url", url))
                }
            }
        }
        return out.toString()
    }

    fun explore(sourceJsonStr: String, exploreUrl: String, page: Int = 1): String {
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val req = LegadoAnalyzeUrl.buildRequest(
            rawUrlTemplate = exploreUrl,
            baseUrl = source.optString("bookSourceUrl", ""),
            sourceJson = source,
            runtime = runtime,
            page = page
        )
        val resp = LegadoHttpClient.execute(req)
        val rule = source.optJSONObject("ruleExplore")?.takeIf { it.optString("bookList").isNotBlank() }
            ?: source.optJSONObject("ruleSearch")
            ?: JSONObject()
        val books = parseBookList(resp.body, resp.url, source, rule, runtime, "", page)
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
                    .put("updateTime", updateTime)
                    .put("wordCount", wordCount)
                    .put("bookUrl", LegadoAnalyzeUrl.resolveUrl(bookUrlRaw, baseUrl))
                    .put("coverUrl", if (coverRaw.isNotEmpty()) LegadoAnalyzeUrl.resolveUrl(coverRaw, baseUrl) else "")
            )
        }
        return out
    }

    fun getBookInfo(sourceJsonStr: String, bookUrl: String): String {
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val req = LegadoAnalyzeUrl.buildRequest(bookUrl, source.optString("bookSourceUrl", ""), source, runtime)
        val resp = LegadoHttpClient.execute(req)
        var body: Any? = resp.body
        val rule = source.optJSONObject("ruleBookInfo") ?: JSONObject()
        val init = rule.optString("init", "")
        if (init.isNotBlank()) {
            val initOut = evalRuleString(body, init, resp.url, runtime)
            if (initOut.isNotBlank()) body = initOut
        }
        val name = evalRuleString(body, rule.optString("name"), resp.url, runtime)
        val author = evalRuleString(body, rule.optString("author"), resp.url, runtime)
        val intro = stripHtml(evalRuleString(body, rule.optString("intro"), resp.url, runtime))
        val kind = evalRuleString(body, rule.optString("kind"), resp.url, runtime)
        val lastChapter = evalRuleString(body, rule.optString("lastChapter"), resp.url, runtime)
        val updateTime = evalRuleString(body, rule.optString("updateTime"), resp.url, runtime)
        val coverRaw = evalRuleString(body, rule.optString("coverUrl"), resp.url, runtime)
        val tocRaw = evalRuleString(body, rule.optString("tocUrl"), resp.url, runtime)
        val tocUrl = if (tocRaw.isNotBlank()) LegadoAnalyzeUrl.resolveUrl(tocRaw, resp.url) else resp.url

        val chapters = parseChapterListFromPage(source, runtime, body, resp.url, tocUrl)
        return JSONObject()
            .put("name", name)
            .put("author", author)
            .put("intro", intro)
            .put("kind", kind)
            .put("lastChapter", lastChapter)
            .put("updateTime", updateTime)
            .put("coverUrl", if (coverRaw.isNotBlank()) LegadoAnalyzeUrl.resolveUrl(coverRaw, resp.url) else "")
            .put("tocUrl", tocUrl)
            .put("chapters", chapters)
            .put("logs", JSONArray(runtime.logs))
            .toString()
    }

    private fun parseChapterListFromPage(
        source: JSONObject,
        runtime: LegadoRhinoRuntime,
        initialBody: Any?,
        initialUrl: String,
        tocUrl: String
    ): JSONArray {
        val rule = source.optJSONObject("ruleToc") ?: JSONObject()
        val rawListRule = rule.optString("chapterList", "").trim()
        val reversed = rawListRule.startsWith("-")
        val listRule = if (reversed) rawListRule.substring(1).trim() else rawListRule
        val nameRule = rule.optString("chapterName", "")
        val urlRule = rule.optString("chapterUrl", "").ifBlank { "tag.a@href" }
        val nextRule = rule.optString("nextTocUrl", "")
        val preJs = rule.optString("preUpdateJs", "")

        var currentBody: Any? = initialBody
        var currentUrl = initialUrl
        if (tocUrl.isNotBlank() && tocUrl != initialUrl) {
            val tocReq = LegadoAnalyzeUrl.buildRequest(tocUrl, initialUrl, source, runtime)
            val tocResp = LegadoHttpClient.execute(tocReq)
            currentBody = tocResp.body
            currentUrl = tocResp.url
        }

        val collected = mutableListOf<JSONObject>()
        val seenUrls = hashSetOf<String>()
        val visitedPages = hashSetOf<String>()
        var pageCount = 0

        while (pageCount < 20) {
            visitedPages.add(currentUrl)
            pageCount++
            if (preJs.isNotBlank()) {
                val pre = runtime.eval(preJs, result = currentBody, baseUrl = currentUrl)
                if (pre != null && pre.toString().isNotBlank()) currentBody = pre
            }
            val items = evalRuleElements(currentBody, listRule, currentUrl, runtime)
            for (item in items) {
                val titles = if (nameRule.isNotBlank()) evalRuleStringList(item, nameRule, currentUrl, runtime) else emptyList()
                val hrefs = evalRuleStringList(item, urlRule, currentUrl, runtime)
                val n = minOf(titles.size, hrefs.size)
                for (i in 0 until n) {
                    val t = titles[i].trim()
                    val h = hrefs[i].trim()
                    if (t.isEmpty() || h.isEmpty()) continue
                    if (h.startsWith("javascript:", true) || h.startsWith("mailto:", true)) continue
                    val full = LegadoAnalyzeUrl.resolveUrl(h, currentUrl)
                    if (full.isEmpty() || !seenUrls.add(full)) continue
                    collected.add(JSONObject().put("title", t).put("href", full))
                }
            }
            if (nextRule.isBlank()) break
            val nextRaw = evalRuleString(currentBody, nextRule, currentUrl, runtime)
            if (nextRaw.isBlank()) break
            val nextUrl = LegadoAnalyzeUrl.resolveUrl(nextRaw, currentUrl)
            if (nextUrl.isBlank() || nextUrl in visitedPages) break
            val nextReq = LegadoAnalyzeUrl.buildRequest(nextUrl, currentUrl, source, runtime)
            val nextResp = LegadoHttpClient.execute(nextReq)
            currentBody = nextResp.body
            currentUrl = nextResp.url
        }

        if (reversed) collected.reverse()
        val arr = JSONArray()
        for (c in collected) arr.put(c)
        return arr
    }

    fun getContent(sourceJsonStr: String, chapterUrl: String, nextChapterUrl: String = ""): String {
        val source = JSONObject(sourceJsonStr)
        val runtime = LegadoRhinoRuntime(source)
        val rule = source.optJSONObject("ruleContent") ?: JSONObject()
        val contentRule = rule.optString("content", "")
        val nextContentRule = rule.optString("nextContentUrl", "")
        val replaceRegex = rule.optString("replaceRegex", "")
        val webJs = rule.optString("webJs", "").takeIf { it.isNotBlank() }

        val parts = mutableListOf<String>()
        val visited = hashSetOf<String>()
        var currentUrl = chapterUrl
        var pageCount = 0

        while (currentUrl.isNotBlank() && pageCount < 25) {
            if (!visited.add(currentUrl)) break
            if (nextChapterUrl.isNotBlank() && currentUrl == nextChapterUrl) break
            pageCount++
            val req = LegadoAnalyzeUrl.buildRequest(
                currentUrl,
                source.optString("bookSourceUrl", ""),
                source,
                runtime
            ).let { if (webJs != null) it.copy(webJs = webJs, useWebView = true) else it }
            val resp = LegadoHttpClient.execute(req)
            val raw = evalRuleString(resp.body, contentRule, resp.url, runtime)
            var cleaned = stripHtmlPreserveParagraphs(raw)
            if (replaceRegex.isNotBlank()) {
                cleaned = applyContentReplaceRegex(cleaned, replaceRegex)
            }
            if (cleaned.isNotBlank()) parts.add(cleaned)

            if (nextContentRule.isBlank()) break
            val nextRaw = evalRuleString(resp.body, nextContentRule, resp.url, runtime)
            if (nextRaw.isBlank()) break
            val resolvedNext = LegadoAnalyzeUrl.resolveUrl(nextRaw, resp.url)
            if (resolvedNext.isBlank() || resolvedNext in visited || resolvedNext == nextChapterUrl) break
            currentUrl = resolvedNext
        }

        return JSONObject()
            .put("content", parts.joinToString("\n\n"))
            .put("url", chapterUrl)
            .put("logs", JSONArray(runtime.logs))
            .toString()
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

    private fun stripHtmlPreserveParagraphs(html: String): String {
        if (html.isBlank()) return ""
        if (html.contains("<img", ignoreCase = true)) {
            val doc = Jsoup.parse(html)
            doc.select("script, style").remove()
            // Preserve image tags as markdown-like markers so both text & manga readers can render them
            for (img in doc.select("img")) {
                val src = img.attr("data-src").ifBlank { img.attr("data-original") }.ifBlank { img.attr("src") }
                if (src.isNotBlank()) img.after("\n[img:$src]\n")
                img.remove()
            }
            val cleanedHtml = doc.body().html()
                .replace(Regex("""<br\s*/?>""", RegexOption.IGNORE_CASE), "\n")
                .replace(Regex("""</p>""", RegexOption.IGNORE_CASE), "\n")
            return Jsoup.parse(cleanedHtml).wholeText()
                .lines().map { it.trim() }.filter { it.isNotEmpty() }.joinToString("\n\n")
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
