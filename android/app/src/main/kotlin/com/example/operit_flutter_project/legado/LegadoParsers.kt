package com.example.operit_flutter_project.legado

import com.jayway.jsonpath.Configuration
import com.jayway.jsonpath.JsonPath
import com.jayway.jsonpath.Option
import org.jsoup.Jsoup
import org.jsoup.nodes.Document
import org.jsoup.nodes.Element
import org.jsoup.nodes.TextNode
import org.jsoup.select.Elements
import org.seimicrawler.xpath.JXDocument
import org.seimicrawler.xpath.JXNode
import java.util.regex.Pattern

/**
 * Native Legado 3.0 parsers backed by Jsoup, JsoupXpath, Jayway JsonPath and java.util.regex.
 */
object LegadoParsers {
    private val jsonPathConfig: Configuration = Configuration.builder()
        .options(Option.SUPPRESS_EXCEPTIONS)
        .build()

    fun isJsonText(raw: String): Boolean {
        val t = raw.trimStart()
        return t.startsWith("{") || t.startsWith("[")
    }

    fun isXmlText(raw: String): Boolean {
        val t = raw.trimStart()
        return t.startsWith("<?xml") || (t.startsWith("<rss") || t.startsWith("<feed"))
    }

    // =========================================================================
    // AnalyzeByJSoup (full Legado CSS / shorthand syntax)
    // =========================================================================

    fun parseDocument(content: Any?, baseUrl: String = ""): Document {
        return when (content) {
            is Document -> content
            is Element -> {
                val doc = Jsoup.parse(content.outerHtml(), baseUrl)
                doc
            }
            else -> Jsoup.parse(content?.toString() ?: "", baseUrl)
        }
    }

    fun parseElements(content: Any?, rule: String, baseUrl: String = ""): Elements {
        val clean = rule.removePrefix("@css:").removePrefix("@CSS:").trim()
        if (clean.isEmpty()) return Elements()
        val root: Element = when (content) {
            is Element -> content
            is Document -> content
            else -> parseDocument(content, baseUrl)
        }
        val orParts = LegadoRuleAnalyzer.splitTopLevel(clean, "||")
        for (alt in orParts) {
            val trimmed = alt.trim()
            if (trimmed.isEmpty()) continue
            val els = evalJsoupElementsChain(root, trimmed)
            if (els.isNotEmpty()) return els
        }
        return Elements()
    }

    private fun evalJsoupElementsChain(root: Element, rule: String): Elements {
        val andParts = LegadoRuleAnalyzer.splitTopLevel(rule, "&&")
        if (andParts.size > 1) {
            val out = Elements()
            for (p in andParts) {
                out.addAll(evalJsoupElementsChain(root, p.trim()))
            }
            return out
        }
        val interParts = LegadoRuleAnalyzer.splitTopLevel(rule, "%%")
        if (interParts.size > 1) {
            val lists = interParts.map { evalJsoupElementsChain(root, it.trim()) }
            val maxLen = lists.maxOfOrNull { it.size } ?: 0
            val out = Elements()
            for (i in 0 until maxLen) {
                for (l in lists) {
                    if (i < l.size) out.add(l[i])
                }
            }
            return out
        }

        val steps = LegadoRuleAnalyzer.splitTopLevel(rule, "@")
        var current = Elements(root)
        for ((idx, rawStep) in steps.withIndex()) {
            val step = rawStep.trim()
            if (step.isEmpty()) continue
            val isLast = idx == steps.lastIndex
            if (isLast && isAttrSelector(step)) break
            val next = Elements()
            for (el in current) {
                next.addAll(selectFromElement(el, step, allowSelf = idx == 0))
            }
            current = next
            if (current.isEmpty()) break
        }
        return current
    }

    fun getJsoupStrings(content: Any?, rule: String, baseUrl: String = ""): List<String> {
        val clean = rule.removePrefix("@css:").removePrefix("@CSS:").trim()
        if (clean.isEmpty()) return emptyList()
        val root: Element = when (content) {
            is Element -> content
            else -> parseDocument(content, baseUrl)
        }
        val steps = LegadoRuleAnalyzer.splitTopLevel(clean, "@")
        if (steps.isEmpty()) return emptyList()
        val last = steps.last().trim()
        val hasAttr = isAttrSelector(last)
        val elSteps = if (hasAttr) steps.dropLast(1) else steps
        var current = Elements(root)
        for ((idx, rawStep) in elSteps.withIndex()) {
            val step = rawStep.trim()
            if (step.isEmpty()) continue
            val next = Elements()
            for (el in current) {
                next.addAll(selectFromElement(el, step, allowSelf = idx == 0))
            }
            current = next
            if (current.isEmpty()) return emptyList()
        }
        if (hasAttr) {
            return extractAttr(current, last)
        }
        return current.map { it.text().trim() }.filter { it.isNotEmpty() }
    }

    private fun isAttrSelector(step: String): Boolean {
        val s = step.lowercase()
        return s in setOf(
            "text", "textnodes", "owntext", "html", "all",
            "href", "src", "content", "alt", "title", "value",
            "data-src", "data-original", "data-url", "data-href",
            "style", "class", "id", "name", "type", "action"
        ) || s.startsWith("attr(") || (!step.contains('.') && !step.contains('#') &&
            !step.contains('[') && !step.contains(' ') && !step.contains(':') &&
            !step.contains('>') && s.startsWith("data-"))
    }

    private fun extractAttr(elements: Elements, attr: String): List<String> {
        val lower = attr.lowercase()
        return when (lower) {
            "text" -> elements.map { it.text().trim() }.filter { it.isNotEmpty() }
            "owntext" -> elements.map { it.ownText().trim() }.filter { it.isNotEmpty() }
            "textnodes" -> elements.flatMap { el ->
                el.childNodes().filterIsInstance<TextNode>().map { it.text().trim() }
            }.filter { it.isNotEmpty() }
            "html" -> elements.map { el ->
                val clone = el.clone()
                clone.select("script, style").remove()
                clone.html()
            }
            "all" -> elements.map { it.outerHtml() }
            else -> {
                val attrName = if (lower.startsWith("attr(") && lower.endsWith(")")) {
                    attr.substring(5, attr.length - 1).trim().trim('"', '\'')
                } else {
                    attr
                }
                elements.mapNotNull { el ->
                    val v = el.attr(attrName).trim()
                    v.takeIf { it.isNotEmpty() }
                }
            }
        }
    }

    private fun selectFromElement(el: Element, rawStep: String, allowSelf: Boolean): Elements {
        var step = rawStep.trim()
        // Split trailing index/exclusion syntax: `class.item.0`, `tag.a!0:1`, `div.row[0:3]`
        var includeSpec: String? = null
        var excludeSpec: String? = null

        val exclIdx = step.indexOf('!')
        if (exclIdx > 0 && !step.contains('[') && !step.contains('(')) {
            excludeSpec = step.substring(exclIdx + 1).trim()
            step = step.substring(0, exclIdx).trim()
        } else if (step.endsWith(']') && !step.contains('=')) {
            val openIdx = step.lastIndexOf('[')
            if (openIdx > 0) {
                val inside = step.substring(openIdx + 1, step.length - 1).trim()
                if (inside.matches(Regex("""^[!:\-0-9,\s]+$"""))) {
                    if (inside.startsWith('!')) {
                        excludeSpec = inside.substring(1)
                    } else {
                        includeSpec = inside
                    }
                    step = step.substring(0, openIdx).trim()
                }
            }
        }

        // Handle Legado shorthand: children, class.x.0, tag.a.1, id.foo, text.bar
        val rawEls: Elements = when {
            step.equals("children", ignoreCase = true) -> el.children()
            step.startsWith("class.") -> {
                val rest = step.removePrefix("class.")
                val dotParts = rest.split(".")
                val lastPart = dotParts.lastOrNull() ?: ""
                val (cls, idxStr) = if (dotParts.size >= 2 && lastPart.matches(Regex("""^-?\d+$"""))) {
                    dotParts.dropLast(1).joinToString(" ") to lastPart
                } else {
                    dotParts.joinToString(" ") to null
                }
                if (idxStr != null && includeSpec == null) includeSpec = idxStr
                val css = cls.trim().split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString("") { ".$it" }
                safeSelect(el, css, allowSelf)
            }
            step.startsWith("tag.") -> {
                val rest = step.removePrefix("tag.")
                val dotParts = rest.split(".")
                val tag = dotParts[0]
                if (dotParts.size >= 2 && dotParts[1].matches(Regex("""^-?\d+$""")) && includeSpec == null) {
                    includeSpec = dotParts[1]
                }
                safeSelect(el, tag, allowSelf)
            }
            step.startsWith("id.") -> {
                val rest = step.removePrefix("id.")
                val dotParts = rest.split(".")
                val id = dotParts[0]
                if (dotParts.size >= 2 && dotParts[1].matches(Regex("""^-?\d+$""")) && includeSpec == null) {
                    includeSpec = dotParts[1]
                }
                safeSelect(el, "#$id", allowSelf)
            }
            step.startsWith("text.") -> {
                val target = step.removePrefix("text.")
                el.getElementsContainingOwnText(target)
            }
            else -> {
                val dotIndex = Regex("""^(.*)\.(-?\d+)$""").matchEntire(step)
                if (dotIndex != null && !step.contains('(') && !step.contains('[')) {
                    val left = dotIndex.groupValues[1]
                    val right = dotIndex.groupValues[2]
                    if (includeSpec == null && !left.contains(' ') && !left.endsWith('.')) {
                        // Only treat as index when left looks like a tag/selector
                        if (left.matches(Regex("""^[a-zA-Z0-9_\-#]+$"""))) {
                            includeSpec = right
                            safeSelect(el, left, allowSelf)
                        } else {
                            safeSelect(el, step, allowSelf)
                        }
                    } else {
                        safeSelect(el, step, allowSelf)
                    }
                } else {
                    safeSelect(el, step, allowSelf)
                }
            }
        }

        return applyIndexFilter(rawEls, includeSpec, excludeSpec)
    }

    private fun safeSelect(el: Element, css: String, allowSelf: Boolean): Elements {
        if (css.isBlank()) return Elements()
        return try {
            val found = el.select(css)
            if (found.isNotEmpty()) return found
            if (allowSelf && el.parent() != null && el.`is`(css)) {
                return Elements(el)
            }
            // If el is a parsed fragment container (`#root`), check direct children matching `css`
            if (allowSelf) {
                val body = el.selectFirst("body")
                if (body != null) {
                    for (child in body.children()) {
                        if (child.`is`(css)) return Elements(child)
                    }
                }
            }
            found
        } catch (_: Exception) {
            Elements()
        }
    }

    private fun applyIndexFilter(elements: Elements, includeSpec: String?, excludeSpec: String?): Elements {
        if (elements.isEmpty()) return elements
        val size = elements.size
        fun resolveIndices(spec: String): List<Int> {
            val out = mutableListOf<Int>()
            for (token in spec.split(',', ';')) {
                val t = token.trim()
                if (t.isEmpty()) continue
                if (t.contains(':')) {
                    val parts = t.split(':')
                    val startRaw = parts.getOrNull(0)?.toIntOrNull() ?: 0
                    val endRaw = parts.getOrNull(1)?.toIntOrNull() ?: (size - 1)
                    val stepRaw = parts.getOrNull(2)?.toIntOrNull() ?: 1
                    val s = if (startRaw < 0) size + startRaw else startRaw
                    val e = if (endRaw < 0) size + endRaw else endRaw
                    val st = if (stepRaw == 0) 1 else stepRaw
                    if (st > 0) {
                        var i = s.coerceAtLeast(0)
                        val lim = e.coerceAtMost(size - 1)
                        while (i <= lim) {
                            out.add(i)
                            i += st
                        }
                    } else {
                        var i = s.coerceAtMost(size - 1)
                        val lim = e.coerceAtLeast(0)
                        while (i >= lim) {
                            out.add(i)
                            i += st
                        }
                    }
                } else {
                    val idxRaw = t.toIntOrNull() ?: continue
                    val idx = if (idxRaw < 0) size + idxRaw else idxRaw
                    if (idx in 0 until size) out.add(idx)
                }
            }
            return out
        }

        if (excludeSpec != null && excludeSpec.isNotBlank()) {
            val ex = resolveIndices(excludeSpec).toSet()
            val out = Elements()
            for (i in 0 until size) {
                if (i !in ex) out.add(elements[i])
            }
            return out
        }
        if (includeSpec != null && includeSpec.isNotBlank()) {
            val out = Elements()
            for (i in resolveIndices(includeSpec)) {
                out.add(elements[i])
            }
            return out
        }
        return elements
    }

    // =========================================================================
    // AnalyzeByXPath (JsoupXpath)
    // =========================================================================

    fun getXPathNodes(content: Any?, rule: String): List<JXNode> {
        val clean = rule.removePrefix("@XPath:").removePrefix("@xpath:").trim()
        if (clean.isEmpty()) return emptyList()
        return try {
            val doc = when (content) {
                is JXNode -> if (content.isElement) JXDocument.create(content.asElement().outerHtml()) else return emptyList()
                is Element -> JXDocument.create(content.outerHtml())
                else -> JXDocument.create(content?.toString() ?: "")
            }
            val orParts = LegadoRuleAnalyzer.splitTopLevel(clean, "||")
            for (alt in orParts) {
                val nodes = doc.selN(alt.trim())
                if (!nodes.isNullOrEmpty()) return nodes
            }
            emptyList()
        } catch (_: Exception) {
            emptyList()
        }
    }

    fun getXPathStrings(content: Any?, rule: String): List<String> {
        return getXPathNodes(content, rule).mapNotNull { it.asString()?.trim() }.filter { it.isNotEmpty() }
    }

    // =========================================================================
    // AnalyzeByJSonPath (Jayway JsonPath)
    // =========================================================================

    fun getJsonValue(content: Any?, rule: String): Any? {
        val clean = rule.removePrefix("@Json:").removePrefix("@json:").trim()
        if (clean.isEmpty()) return null
        val jsonStr = when (content) {
            is String -> content
            else -> content?.toString() ?: return null
        }
        if (jsonStr.isBlank()) return null
        return try {
            val ctx = JsonPath.using(jsonPathConfig).parse(jsonStr)
            ctx.read<Any>(clean)
        } catch (_: Exception) {
            null
        }
    }

    fun getJsonList(content: Any?, rule: String): List<Any?> {
        val v = getJsonValue(content, rule) ?: return emptyList()
        return when (v) {
            is List<*> -> v
            else -> listOf(v)
        }
    }

    fun getJsonStrings(content: Any?, rule: String): List<String> {
        val v = getJsonValue(content, rule) ?: return emptyList()
        return when (v) {
            is List<*> -> v.mapNotNull { it?.toString()?.trim() }.filter { it.isNotEmpty() }
            else -> listOf(v.toString().trim()).filter { it.isNotEmpty() }
        }
    }

    // =========================================================================
    // AnalyzeByRegex
    // =========================================================================

    fun getRegexStrings(content: Any?, rule: String): List<String> {
        val clean = rule.removePrefix(":").removePrefix("@regex:").trim()
        if (clean.isEmpty()) return emptyList()
        val text = content?.toString() ?: return emptyList()
        return try {
            val p = Pattern.compile(clean, Pattern.MULTILINE or Pattern.DOTALL)
            val m = p.matcher(text)
            val out = mutableListOf<String>()
            while (m.find()) {
                val grp = if (m.groupCount() >= 1) m.group(1) else m.group(0)
                if (!grp.isNullOrEmpty()) out.add(grp)
            }
            out
        } catch (_: Exception) {
            emptyList()
        }
    }

    fun getRegexMatches(content: Any?, rule: String): List<List<String>> {
        val clean = rule.removePrefix(":").removePrefix("@regex:").trim()
        if (clean.isEmpty()) return emptyList()
        val text = content?.toString() ?: return emptyList()
        return try {
            val p = Pattern.compile(clean, Pattern.MULTILINE or Pattern.DOTALL)
            val m = p.matcher(text)
            val out = mutableListOf<List<String>>()
            while (m.find()) {
                val row = MutableList(m.groupCount() + 1) { idx -> m.group(idx) ?: "" }
                out.add(row)
            }
            out
        } catch (_: Exception) {
            emptyList()
        }
    }

    fun applyRegexReplace(text: String, regex: String, replacement: String, replaceFirst: Boolean): String {
        return try {
            val p = Pattern.compile(regex, Pattern.MULTILINE)
            val m = p.matcher(text)
            if (replaceFirst) {
                m.replaceFirst(replacement)
            } else {
                m.replaceAll(replacement)
            }
        } catch (_: Exception) {
            text
        }
    }
}
