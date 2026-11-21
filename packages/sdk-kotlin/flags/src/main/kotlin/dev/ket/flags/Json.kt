package dev.ket.flags

/**
 * Minimal JSON reader for KIR, payloads and contexts: objects become `Map<String, Any?>` (insertion order),
 * arrays `List<Any?>`, numbers `Double`, plus `String`, `Boolean` and `null`. Throws [IllegalArgumentException].
 */
public object Json {
    public fun parse(text: String): Any? {
        val p = Parser(text)
        val v = p.value()
        p.ws()
        require(p.i == text.length) { "trailing data at ${p.i}" }
        return v
    }

    private val NUMBER = Regex("-?(0|[1-9][0-9]*)(\\.[0-9]+)?([eE][+-]?[0-9]+)?")

    private class Parser(val s: String) {
        var i = 0

        fun ws() {
            while (i < s.length && s[i] in " \t\r\n") i++
        }

        fun err(): Nothing = throw IllegalArgumentException("bad JSON at $i")

        fun lit(word: String, v: Any?): Any? {
            if (!s.startsWith(word, i)) err()
            i += word.length
            return v
        }

        fun value(): Any? {
            ws()
            if (i >= s.length) err()
            return when (s[i]) {
                '{' -> obj()
                '[' -> arr()
                '"' -> str()
                't' -> lit("true", true)
                'f' -> lit("false", false)
                'n' -> lit("null", null)
                else -> num()
            }
        }

        fun obj(): Map<String, Any?> {
            val m = LinkedHashMap<String, Any?>()
            i++
            ws()
            if (s.getOrNull(i) == '}') return m.also { i++ }
            while (true) {
                ws()
                if (s.getOrNull(i) != '"') err()
                val k = str()
                ws()
                if (s.getOrNull(i++) != ':') err()
                m[k] = value()
                ws()
                when (s.getOrNull(i++)) {
                    ',' -> continue
                    '}' -> return m
                    else -> err()
                }
            }
        }

        fun arr(): List<Any?> {
            val l = ArrayList<Any?>()
            i++
            ws()
            if (s.getOrNull(i) == ']') return l.also { i++ }
            while (true) {
                l.add(value())
                ws()
                when (s.getOrNull(i++)) {
                    ',' -> continue
                    ']' -> return l
                    else -> err()
                }
            }
        }

        fun str(): String {
            val b = StringBuilder()
            i++
            while (true) {
                if (i >= s.length) err()
                val c = s[i++]
                when {
                    c == '"' -> return b.toString()
                    c == '\\' -> {
                        if (i >= s.length) err()
                        when (val e = s[i++]) {
                            '"', '\\', '/' -> b.append(e)
                            'b' -> b.append('\b')
                            'f' -> b.append('\u000c')
                            'n' -> b.append('\n')
                            'r' -> b.append('\r')
                            't' -> b.append('\t')
                            'u' -> {
                                if (i + 4 > s.length) err()
                                b.append(s.substring(i, i + 4).toIntOrNull(16)?.toChar() ?: err())
                                i += 4
                            }
                            else -> err()
                        }
                    }
                    c < ' ' -> err()
                    else -> b.append(c)
                }
            }
        }

        fun num(): Double {
            val start = i
            while (i < s.length && s[i] in "+-0123456789.eE") i++
            val t = s.substring(start, i)
            if (!NUMBER.matches(t)) err()
            return t.toDouble()
        }
    }
}
