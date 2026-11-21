package dev.ket.android

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import dev.ket.QueueStore
import java.io.File

/**
 * The durable queue on raw SQLite (02 §14.1: Room-free). The caps and transactions mirror
 * [dev.ket.MemoryQueueStore], which the core tests run against.
 */
internal class SqliteQueueStore(
    context: Context,
    name: String,
    private val maxEvents: Int = QueueStore.MAX_EVENTS,
    private val maxBytes: Long = QueueStore.MAX_BYTES,
) : SQLiteOpenHelper(context, name, null, 1), QueueStore {
    private val file: File = context.getDatabasePath(name)

    // Running totals for the caps, read once from the database.
    private var n = -1L
    private var bytes = 0L

    override fun onCreate(db: SQLiteDatabase) {
        db.execSQL("CREATE TABLE events (k INTEGER PRIMARY KEY AUTOINCREMENT, json TEXT NOT NULL, size INTEGER NOT NULL)")
        db.execSQL(
            "CREATE TABLE frames (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL UNIQUE, created INTEGER NOT NULL, " +
                "n INTEGER NOT NULL, bytes BLOB NOT NULL, meta TEXT NOT NULL)",
        )
    }

    override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) = Unit

    private fun SQLiteDatabase.long(sql: String, vararg args: String): Long =
        rawQuery(sql, args).use { if (it.moveToFirst()) it.getLong(0) else 0L }

    private fun db(): SQLiteDatabase {
        val db = writableDatabase
        if (n < 0) {
            n = db.long("SELECT (SELECT COUNT(*) FROM events) + (SELECT IFNULL(SUM(n), 0) FROM frames)")
            bytes = db.long("SELECT (SELECT IFNULL(SUM(size), 0) FROM events) + (SELECT IFNULL(SUM(length(bytes) + length(meta)), 0) FROM frames)")
        }
        return db
    }

    private inline fun <T> tx(f: (SQLiteDatabase) -> T): T {
        val db = db()
        val n0 = n
        val b0 = bytes
        db.beginTransaction()
        try {
            val r = f(db)
            db.setTransactionSuccessful()
            return r
        } catch (e: Exception) {
            n = n0
            bytes = b0
            throw e
        } finally {
            db.endTransaction()
        }
    }

    private fun insert(db: SQLiteDatabase, r: QueueStore.Record) {
        db.insertOrThrow(
            "frames",
            null,
            ContentValues().apply {
                put("id", r.id)
                put("created", r.created)
                put("n", r.eventCount)
                put("bytes", r.bytes)
                put("meta", r.meta)
            },
        )
        n += r.eventCount
        bytes += QueueStore.size(r)
    }

    @Synchronized override fun put(event: String): Int = tx { db ->
        db.insertOrThrow("events", null, ContentValues().apply {
            put("json", event)
            put("size", event.length)
        })
        n++
        bytes += event.length
        var dropped = 0
        while (n > maxEvents || bytes > maxBytes) {
            val frame = db.rawQuery("SELECT seq, n, length(bytes) + length(meta) FROM frames ORDER BY created, seq LIMIT 1", null).use {
                if (it.moveToFirst()) Triple(it.getLong(0), it.getLong(1), it.getLong(2)) else null
            }
            if (frame != null) {
                db.delete("frames", "seq = ?", arrayOf(frame.first.toString()))
                n -= frame.second
                bytes -= frame.third
                dropped += frame.second.toInt()
                continue
            }
            val ev = db.rawQuery("SELECT k, size FROM events ORDER BY k LIMIT 1", null).use {
                if (it.moveToFirst()) it.getLong(0) to it.getLong(1) else null
            } ?: break
            db.delete("events", "k = ?", arrayOf(ev.first.toString()))
            n--
            bytes -= ev.second
            dropped++
        }
        dropped
    }

    @Synchronized override fun pending(max: Int, maxBytes: Long): List<Pair<Long, String>> =
        db().rawQuery("SELECT k, json, size FROM events ORDER BY k LIMIT $max", null).use { c ->
            val out = ArrayList<Pair<Long, String>>()
            var size = 0L
            while (c.moveToNext()) {
                val s = c.getLong(2)
                if (out.isNotEmpty() && size + s > maxBytes) break
                out.add(c.getLong(0) to c.getString(1))
                size += s
            }
            out
        }

    @Synchronized override fun count(): Int = db().long("SELECT COUNT(*) FROM events").toInt()

    // `keys` are a prefix of pending(): the oldest rows in key order, and later puts only add larger keys,
    // so the range holds exactly these rows unless one was removed.
    @Synchronized override fun freeze(keys: List<Long>, frame: QueueStore.Record): Boolean = tx { db ->
        val lo = keys.first().toString()
        val hi = keys.last().toString()
        val found = db.long("SELECT COUNT(*) FROM events WHERE k BETWEEN ? AND ?", lo, hi)
        if (found != keys.size.toLong()) return@tx false
        val size = db.long("SELECT IFNULL(SUM(size), 0) FROM events WHERE k BETWEEN ? AND ?", lo, hi)
        db.delete("events", "k BETWEEN ? AND ?", arrayOf(lo, hi))
        n -= keys.size
        bytes -= size
        insert(db, frame)
        true
    }

    @Synchronized override fun head(): QueueStore.Record? =
        db().rawQuery("SELECT id, created, n, bytes, meta FROM frames ORDER BY created, seq LIMIT 1", null).use {
            if (it.moveToFirst()) QueueStore.Record(it.getString(0), it.getLong(1), it.getInt(2), it.getBlob(3), it.getString(4)) else null
        }

    @Synchronized override fun replace(id: String, next: List<QueueStore.Record>): Boolean = tx { db ->
        val found = db.rawQuery("SELECT n, length(bytes) + length(meta) FROM frames WHERE id = ?", arrayOf(id)).use {
            if (it.moveToFirst()) {
                n -= it.getLong(0)
                bytes -= it.getLong(1)
                true
            } else {
                false
            }
        }
        if (found) {
            db.delete("frames", "id = ?", arrayOf(id))
            for (r in next) insert(db, r)
        }
        found
    }

    @Synchronized override fun clear() {
        // A denial at start must not create the database just to empty it.
        if (n < 0 && !file.exists()) return
        tx { db ->
            db.delete("events", null, null)
            db.delete("frames", null, null)
            n = 0
            bytes = 0
        }
    }
}
