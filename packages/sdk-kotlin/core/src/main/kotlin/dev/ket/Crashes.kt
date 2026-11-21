package dev.ket

import java.io.File

// 06 §2.1: crash envelopes are written on crash and sent on the next start; at most 30 or 5 MB, oldest dropped.
private const val MAX_CRASHES = 30
private const val MAX_CRASH_BYTES = 5L * 1024 * 1024

/** Crash envelopes waiting to be sent, by id (a UUIDv7, so names sort by time). Thread-safe. */
internal interface CrashStore {
    /** Must be durable when it returns: it runs on the crashing thread. */
    fun put(id: String, envelope: ByteArray)

    /** Ids, oldest first. */
    fun ids(): List<String>

    fun read(id: String): ByteArray?

    fun delete(id: String)

    /** False: crashes are lost with the process (send them before it ends). */
    val durable: Boolean
}

internal class MemoryCrashStore : CrashStore {
    private val m = LinkedHashMap<String, ByteArray>()

    @Synchronized override fun put(id: String, envelope: ByteArray) {
        m[id] = envelope
        var bytes = m.values.sumOf { it.size.toLong() }
        while (m.size > MAX_CRASHES || (bytes > MAX_CRASH_BYTES && m.size > 1)) {
            val first = m.keys.first()
            bytes -= m.remove(first)!!.size
        }
    }

    @Synchronized override fun ids(): List<String> = m.keys.toList()

    @Synchronized override fun read(id: String): ByteArray? = m[id]

    @Synchronized override fun delete(id: String) {
        m.remove(id)
    }

    override val durable: Boolean get() = false
}

/** One file per envelope in [dir]: written to a temp file, then renamed, so a crash mid-write leaves no half file. */
internal class FileCrashStore(private val dir: File) : CrashStore {
    private fun files(): List<File> =
        (dir.listFiles { f -> f.name.endsWith(".env") } ?: emptyArray()).sortedBy { it.name }

    @Synchronized override fun put(id: String, envelope: ByteArray) {
        dir.mkdirs()
        val tmp = File(dir, "$id.tmp")
        tmp.writeBytes(envelope)
        if (!tmp.renameTo(File(dir, "$id.env"))) throw java.io.IOException("cannot store crash $id")
        val all = files()
        var bytes = all.sumOf { it.length() }
        var n = all.size
        for (f in all) {
            if (n <= MAX_CRASHES && (bytes <= MAX_CRASH_BYTES || n <= 1)) break
            bytes -= f.length()
            n--
            f.delete()
        }
    }

    @Synchronized override fun ids(): List<String> = files().map { it.name.removeSuffix(".env") }

    @Synchronized override fun read(id: String): ByteArray? = File(dir, "$id.env").takeIf { it.isFile }?.readBytes()

    @Synchronized override fun delete(id: String) {
        File(dir, "$id.env").delete()
    }

    override val durable: Boolean get() = true
}
