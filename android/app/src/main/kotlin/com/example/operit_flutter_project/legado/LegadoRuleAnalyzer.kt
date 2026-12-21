package com.example.operit_flutter_project.legado

/**
 * Balanced rule splitter and segment parser matching Legado 3.0 RuleAnalyzer semantics.
 */
object LegadoRuleAnalyzer {
    data class JsSegment(val isJs: Boolean, val content: String)

    data class PutExtracted(val cleanedRule: String, val puts: Map<String, String>)

    private val jsBlockRegex = Regex("""<js>([\s\S]*?)</js>|@js:([\s\S]*)""", RegexOption.IGNORE_CASE)
    private val putRegex = Regex("""@put:\s*(\{[\s\S]*?\})""", RegexOption.IGNORE_CASE)

    /**
     * Split a rule string into alternating plain-rule and JS segments (`<js>...</js>` or `@js:...`).
     */
    fun splitJsSegments(rule: String): List<JsSegment> {
        if (rule.isEmpty()) return emptyList()
        val result = mutableListOf<JsSegment>()
        var cursor = 0
        val matches = jsBlockRegex.findAll(rule)
        for (m in matches) {
            if (m.range.first > cursor) {
                val plain = rule.substring(cursor, m.range.first).trim()
                if (plain.isNotEmpty()) {
                    result.add(JsSegment(false, plain))
                }
            }
            val js = (m.groups[1]?.value ?: m.groups[2]?.value ?: "").trim()
            if (js.isNotEmpty()) {
                result.add(JsSegment(true, js))
            }
            cursor = m.range.last + 1
        }
        if (cursor < rule.length) {
            val tail = rule.substring(cursor).trim()
            if (tail.isNotEmpty()) {
                result.add(JsSegment(false, tail))
            }
        }
        return result
    }

    /**
     * Extract `@put:{key: rule, ...}` directives from a rule string.
     */
    fun extractPuts(rule: String): PutExtracted {
        val puts = linkedMapOf<String, String>()
        val cleaned = putRegex.replace(rule) { m ->
            val objText = m.groups[1]?.value ?: return@replace ""
            try {
                val json = org.json.JSONObject(objText)
                val keys = json.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    puts[k] = json.optString(k, "")
                }
            } catch (_: Exception) {
                // Keep lenient for unquoted JS-like keys
                val inner = objText.removePrefix("{").removeSuffix("}")
                for (pair in splitTopLevel(inner, ",")) {
                    val idx = pair.indexOf(':')
                    if (idx > 0) {
                        val k = pair.substring(0, idx).trim().trim('"', '\'')
                        val v = pair.substring(idx + 1).trim().trim('"', '\'')
                        if (k.isNotEmpty()) puts[k] = v
                    }
                }
            }
            ""
        }.trim()
        return PutExtracted(cleaned, puts)
    }

    /**
     * Split a rule at top level by any delimiter string in [delimiters], respecting quotes,
     * parentheses, brackets, braces, and `{{...}}` template blocks.
     */
    fun splitTopLevel(input: String, vararg delimiters: String): List<String> {
        if (input.isEmpty()) return emptyList()
        val out = mutableListOf<String>()
        var start = 0
        var i = 0
        var inSingle = false
        var inDouble = false
        var escaped = false
        var paren = 0
        var bracket = 0
        var brace = 0
        var templateDepth = 0

        while (i < input.length) {
            val c = input[i]
            if (escaped) {
                escaped = false
                i++
                continue
            }
            if (c == '\\') {
                escaped = true
                i++
                continue
            }
            if (!inDouble && c == '\'') {
                inSingle = !inSingle
                i++
                continue
            }
            if (!inSingle && c == '"') {
                inDouble = !inDouble
                i++
                continue
            }
            if (inSingle || inDouble) {
                i++
                continue
            }
            if (i + 1 < input.length && input[i] == '{' && input[i + 1] == '{') {
                templateDepth++
                i += 2
                continue
            }
            if (i + 1 < input.length && input[i] == '}' && input[i + 1] == '}' && templateDepth > 0) {
                templateDepth--
                i += 2
                continue
            }
            if (templateDepth == 0) {
                when (c) {
                    '(' -> paren++
                    ')' -> if (paren > 0) paren--
                    '[' -> bracket++
                    ']' -> if (bracket > 0) bracket--
                    '{' -> brace++
                    '}' -> if (brace > 0) brace--
                }
            }
            if (paren == 0 && bracket == 0 && brace == 0 && templateDepth == 0) {
                var matched: String? = null
                for (d in delimiters) {
                    if (d.isNotEmpty() && input.startsWith(d, i)) {
                        if (matched == null || d.length > matched.length) {
                            matched = d
                        }
                    }
                }
                if (matched != null) {
                    out.add(input.substring(start, i))
                    i += matched.length
                    start = i
                    continue
                }
            }
            i++
        }
        out.add(input.substring(start))
        return out
    }

    /**
     * Split a single rule into `(baseRule, replaceRegex, replacement, replaceFirst)`.
     * Mirrors Legado's `rule##pattern##replacement##` syntax.
     */
    data class RegexChain(
        val baseRule: String,
        val regex: String? = null,
        val replacement: String = "",
        val replaceFirst: Boolean = false
    )

    fun splitRegexChain(rule: String): RegexChain {
        val parts = splitTopLevel(rule, "##")
        if (parts.size <= 1) return RegexChain(rule)
        val base = parts[0]
        val regex = parts.getOrNull(1)?.takeIf { it.isNotEmpty() }
        val replacement = parts.getOrNull(2) ?: ""
        val replaceFirst = parts.size >= 4
        return RegexChain(
            baseRule = base,
            regex = regex,
            replacement = replacement,
            replaceFirst = replaceFirst
        )
    }

    /**
     * Replace `{{...}}` inline template expressions using [resolver].
     */
    fun replaceInlineTemplates(input: String, resolver: (String) -> String): String {
        if (!input.contains("{{")) return input
        val sb = StringBuilder()
        var i = 0
        while (i < input.length) {
            val start = input.indexOf("{{", i)
            if (start < 0) {
                sb.append(input.substring(i))
                break
            }
            sb.append(input.substring(i, start))
            var depth = 1
            var j = start + 2
            var inSingle = false
            var inDouble = false
            var escaped = false
            var end = -1
            while (j < input.length) {
                val c = input[j]
                if (escaped) {
                    escaped = false
                    j++
                    continue
                }
                if (c == '\\') {
                    escaped = true
                    j++
                    continue
                }
                if (!inDouble && c == '\'') inSingle = !inSingle
                else if (!inSingle && c == '"') inDouble = !inDouble
                else if (!inSingle && !inDouble) {
                    if (j + 1 < input.length && input[j] == '{' && input[j + 1] == '{') {
                        depth++
                        j += 2
                        continue
                    }
                    if (j + 1 < input.length && input[j] == '}' && input[j + 1] == '}') {
                        depth--
                        if (depth == 0) {
                            end = j
                            break
                        }
                        j += 2
                        continue
                    }
                }
                j++
            }
            if (end < 0) {
                sb.append(input.substring(start))
                break
            }
            val expr = input.substring(start + 2, end).trim()
            sb.append(resolver(expr))
            i = end + 2
        }
        return sb.toString()
    }
}
