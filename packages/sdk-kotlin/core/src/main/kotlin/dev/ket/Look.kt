package dev.ket

import kotlin.math.PI
import kotlin.math.atan2
import kotlin.math.cbrt
import kotlin.math.cos
import kotlin.math.hypot
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sin

// The kit runtime's look input (19 §13.3) from the env's three look inputs: a port of `derive` in
// `packages/ui/src/look.ts` (OKLCH, WCAG 2 minimums held by moving lightness away from the background), so the
// webview host passes custom UIs the same tokens as `@ket/js` does on the web.
internal object UiLook {
    private class Lch(val l: Double, val c: Double, val h: Double)

    private fun cube(l: Double, a: Double, b: Double) = doubleArrayOf(
        (l + 0.3963377774 * a + 0.2158037573 * b).pow(3),
        (l - 0.1055613458 * a - 0.0638541728 * b).pow(3),
        (l - 0.0894841775 * a - 1.291485548 * b).pow(3),
    )

    private fun linear(x: Lch): DoubleArray {
        val r = x.h * PI / 180
        val (a, b, c) = cube(x.l, x.c * cos(r), x.c * sin(r)).let { Triple(it[0], it[1], it[2]) }
        return doubleArrayOf(
            4.0767416621 * a - 3.3077115913 * b + 0.2309699292 * c,
            -1.2684380046 * a + 2.6097574011 * b - 0.3413193965 * c,
            -0.0041960863 * a - 0.7034186147 * b + 1.707614701 * c,
        )
    }

    private fun clamp(v: Double, lo: Double, hi: Double) = minOf(hi, maxOf(lo, v))

    private fun gamut(x: Lch): Lch {
        val l = clamp(x.l, 0.0, 1.0)
        var c = x.c
        while (c > 0.001 && linear(Lch(l, c, x.h)).any { it < -1e-4 || it > 1 + 1e-4 }) c *= 0.94
        return Lch(l, c, x.h)
    }

    private fun lum(x: Lch): Double {
        val v = linear(gamut(x)).map { clamp(it, 0.0, 1.0) }
        return 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2]
    }

    private fun ratio(a: Lch, b: Lch): Double {
        val x = maxOf(lum(a), lum(b))
        val y = minOf(lum(a), lum(b))
        return (x + 0.05) / (y + 0.05)
    }

    private val HEX = Regex("^#([0-9a-fA-F]{6})$")

    private fun fromHex(hex: Any?): Lch? {
        val m = HEX.find((hex as? String)?.trim() ?: return null) ?: return null
        val (r, g, b) = listOf(0, 2, 4).map { i ->
            val v = m.groupValues[1].substring(i, i + 2).toInt(16) / 255.0
            if (v <= 0.04045) v / 12.92 else ((v + 0.055) / 1.055).pow(2.4)
        }
        val l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        val mm = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        val s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        val a2 = 1.9779984951 * l - 2.428592205 * mm + 0.4505937099 * s
        val b2 = 0.0259040371 * l + 0.7827717662 * mm - 0.808675766 * s
        val c = hypot(a2, b2)
        return Lch(
            0.2104542553 * l + 0.793617785 * mm - 0.0040720468 * s,
            if (c < 1e-4) 0.0 else c,
            if (c < 1e-4) 0.0 else (atan2(b2, a2) * 180 / PI + 360) % 360,
        )
    }

    private fun toHex(x: Lch): String = "#" + linear(gamut(x)).joinToString("") { v ->
        val c = clamp(v, 0.0, 1.0)
        val s = if (c <= 0.0031308) 12.92 * c else 1.055 * c.pow(1 / 2.4) - 0.055
        "%02x".format((s * 255).roundToInt())
    }

    private fun away(x: Lch, bg: Lch, min: Double, dir: Int): Lch {
        var l = x.l
        while (ratio(Lch(l, x.c, x.h), bg) < min + 0.1 && l > 0 && l < 1) l = clamp(l + dir * 0.01, 0.0, 1.0)
        return Lch(l, x.c, x.h)
    }

    /** `derive(look, dark)` of look.ts: the colors of one scheme. */
    fun derive(look: Map<*, *>, dark: Boolean, accent0: String = "#1d4ed8"): Map<String, String> {
        val inp = fromHex(look["background"]) ?: Lch(1.0, 0.0, 0.0)
        val m = if (inp.l < 0.5) inp.l else 1.17 - inp.l
        val bl = if (dark) clamp(m, 0.12, 0.3) else clamp(1.17 - m, 0.9, 1.0)
        val bg = Lch(bl, minOf(inp.c, 0.04), inp.h)
        val k = clamp((look["contrast"] as? Number)?.toDouble() ?: 30.0, 0.0, 100.0)
        val spread = if (k <= 30) 0.6 + 0.4 * k / 30 else 1 + (k - 30) / 70
        val dir = if (dark) 1 else -1
        fun tone(d: Double, min: Double) = away(Lch(bl + dir * d * spread, minOf(inp.c, 0.02), inp.h), bg, min, dir)
        var acc = away(fromHex(look["accent"]) ?: fromHex(accent0) ?: Lch(0.5, 0.2, 264.0), bg, 3.0, dir)
        val white = Lch(1.0, 0.0, 0.0)
        val ink = Lch(0.15, 0.0, 0.0)
        val on = if (ratio(acc, white) >= ratio(acc, ink)) white else ink
        acc = away(acc, on, 4.5, if (on === white) -1 else 1)
        return linkedMapOf(
            "bg" to toHex(bg),
            "fg" to toHex(tone(0.78, 7.0)),
            "muted" to toHex(tone(0.42, 4.5)),
            "border" to toHex(tone(0.3, 3.0)),
            "line" to toHex(tone(0.09, 1.0)),
            "accent" to toHex(acc),
            "accent-fg" to toHex(on),
            "error" to toHex(away(Lch(if (dark) 0.78 else 0.5, 0.19, 25.0), bg, 4.5, dir)),
        )
    }

    private fun tokens(look: Map<*, *>, dark: Boolean): Map<String, String> {
        val t = derive(look, dark)
        return linkedMapOf(
            "surface" to t.getValue("bg"),
            "fg" to t.getValue("fg"),
            "muted" to t.getValue("muted"),
            "border" to t.getValue("border"),
            "line" to t.getValue("line"),
            "accent" to t.getValue("accent"),
            "accentFg" to t.getValue("accent-fg"),
            "error" to t.getValue("error"),
            "backdrop" to if (dark) "rgb(0 0 0/.6)" else "rgb(0 0 0/.4)",
        )
    }

    /** `uiLook` of `@ket/js` ui.ts: both schemes, scheme, radius and font. */
    fun ui(look: Map<*, *>?): Map<String, Any?> {
        val l = look ?: emptyMap<String, Any?>()
        return linkedMapOf(
            "light" to tokens(l, false),
            "dark" to tokens(l, true),
            "scheme" to (l["scheme"] ?: "auto"),
            "radius" to (l["radius"] ?: 12),
            "font" to (l["font"] ?: "system-ui,sans-serif"),
        )
    }
}
