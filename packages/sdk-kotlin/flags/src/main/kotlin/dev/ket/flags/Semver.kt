// Strict SemVer 2.0 (05 §3.3), same rules as Ket.Flags.Semver: no `v` prefix, no leading zeros in numeric ids,
// build metadata ignored. Numeric ids compare by (length, digits): exact at any size.
@file:JvmName("Semvers")

package dev.ket.flags

/** A parsed version: three numeric core ids and the pre-release ids (build metadata dropped). */
public class Semver internal constructor(public val core: List<String>, public val pre: List<String>)

private val NUM = Regex("0|[1-9][0-9]*")
private val DIGITS = Regex("[0-9]+")
private val ID = Regex("[0-9A-Za-z-]+")

/** Parses [s] as a strict SemVer 2.0 string; null when it is not one. */
public fun parseSemver(s: Any?): Semver? {
    if (s !is String) return null
    val plus = s.indexOf('+')
    if (plus >= 0 && !s.substring(plus + 1).split('.').all { ID.matches(it) }) return null
    val main = if (plus < 0) s else s.substring(0, plus)
    val dash = main.indexOf('-')
    val core = (if (dash < 0) main else main.substring(0, dash)).split('.')
    if (core.size != 3 || !core.all { NUM.matches(it) }) return null
    val pre = if (dash < 0) emptyList() else main.substring(dash + 1).split('.')
    if (!pre.all { ID.matches(it) && (!DIGITS.matches(it) || NUM.matches(it)) }) return null
    return Semver(core, pre)
}

private fun cmpNum(a: String, b: String): Int = if (a.length != b.length) a.length - b.length else a.compareTo(b)

/** Negative, zero or positive, by SemVer precedence. */
public fun compareSemver(a: Semver, b: Semver): Int {
    for (i in 0 until 3) cmpNum(a.core[i], b.core[i]).let { if (it != 0) return it }
    val pa = a.pre
    val pb = b.pre
    // a release ranks above any of its pre-releases
    if (pa.isEmpty() || pb.isEmpty()) return pb.size - pa.size
    for (i in 0 until minOf(pa.size, pb.size)) {
        val na = DIGITS.matches(pa[i])
        val nb = DIGITS.matches(pb[i])
        val c = if (na && nb) cmpNum(pa[i], pb[i]) else if (na) -1 else if (nb) 1 else pa[i].compareTo(pb[i])
        if (c != 0) return c
    }
    return pa.size - pb.size
}
