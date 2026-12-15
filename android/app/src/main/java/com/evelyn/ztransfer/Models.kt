package com.evelyn.ztransfer

import android.content.ContentValues
import android.content.Context
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import java.io.File
import java.io.FileOutputStream
import java.io.OutputStream
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale

/**
 * Sony mirrorless model detection: ILCE/ILME/ZV codes reported by
 * GetDeviceInfo / InitCommandAck / USB product name → marketing name,
 * plus SDIO generation for per-generation fallback ordering.
 * Android has no body-photo assets; this table is the model mapping
 * shown in the UI (camera title) for every Sony mirrorless line.
 */
object SonyModels {
    enum class Generation { OLD, MID, NEW, UNKNOWN }

    private val names = mapOf(
        // a1 / a9
        "ILCE-1" to "Sony a1", "ILCE-1M2" to "Sony a1 II",
        "ILCE-9" to "Sony a9", "ILCE-9M2" to "Sony a9 II", "ILCE-9M3" to "Sony a9 III",
        // a7 / a7R / a7S / a7C
        "ILCE-7" to "Sony a7", "ILCE-7M2" to "Sony a7 II",
        "ILCE-7M3" to "Sony a7 III", "ILCE-7M4" to "Sony a7 IV", "ILCE-7M5" to "Sony a7 V",
        "ILCE-7R" to "Sony a7R", "ILCE-7RM2" to "Sony a7R II",
        "ILCE-7RM3" to "Sony a7R III", "ILCE-7RM3A" to "Sony a7R IIIA",
        "ILCE-7RM4" to "Sony a7R IV", "ILCE-7RM4A" to "Sony a7R IVA",
        "ILCE-7RM5" to "Sony a7R V",
        "ILCE-7S" to "Sony a7S", "ILCE-7SM2" to "Sony a7S II", "ILCE-7SM3" to "Sony a7S III",
        "ILCE-7C" to "Sony a7C", "ILCE-7CM2" to "Sony a7C II", "ILCE-7CR" to "Sony a7CR",
        // a6x00
        "ILCE-6000" to "Sony a6000", "ILCE-6100" to "Sony a6100",
        "ILCE-6300" to "Sony a6300", "ILCE-6400" to "Sony a6400",
        "ILCE-6500" to "Sony a6500", "ILCE-6600" to "Sony a6600",
        "ILCE-6700" to "Sony a6700",
        // ZV / FX
        "ZV-E10" to "Sony ZV-E10", "ZV-E10M2" to "Sony ZV-E10 II",
        "ZV-E1" to "Sony ZV-E1",
        "ILME-FX2" to "Sony FX2", "ILME-FX3" to "Sony FX3",
        "ILME-FX3A" to "Sony FX3A", "ILME-FX30" to "Sony FX30"
    )

    private val oldCodes = setOf(
        "ILCE-7", "ILCE-7M2", "ILCE-7R", "ILCE-7RM2", "ILCE-7S", "ILCE-7SM2",
        "ILCE-6000", "ILCE-6300", "ILCE-6500"
    )
    private val midCodes = setOf(
        "ILCE-9", "ILCE-7M3", "ILCE-7RM3", "ILCE-7RM3A", "ILCE-7RM4",
        "ILCE-6100", "ILCE-6400", "ILCE-6600", "ZV-E10"
    )

    /** Normalise "ILCE-7M4", "ILCE_7M4", "Sony ILCE-7M4" etc. to a code. */
    fun codeOf(raw: String): String {
        val upper = raw.trim().uppercase().replace('_', '-').replace(" ", "")
        val match = Regex("(ILCE|ILME|ZV)-[A-Z0-9]+").find(upper)
        return match?.value ?: upper
    }

    fun displayName(raw: String): String? {
        val code = codeOf(raw)
        names[code]?.let { return it }
        // Generic fallback for future bodies: ILCE-7M6 → a7 VI etc.
        val roman = mapOf(1 to "I", 2 to "II", 3 to "III", 4 to "IV", 5 to "V", 6 to "VI")
        Regex("ILCE-7([RSC]?)M([0-9])").matchEntire(code)?.let { m ->
            val gen = m.groupValues[2].toIntOrNull()
            if (gen != null && roman.containsKey(gen)) {
                return "Sony a7${m.groupValues[1]} ${roman[gen]}"
            }
        }
        Regex("ILCE-([19])M([0-9])").matchEntire(code)?.let { m ->
            val gen = m.groupValues[2].toIntOrNull()
            if (gen != null && roman.containsKey(gen)) {
                return "Sony a${m.groupValues[1]} ${roman[gen]}"
            }
        }
        Regex("ILCE-(6[0-9]00)").matchEntire(code)?.let {
            return "Sony a${it.groupValues[1]}"
        }
        Regex("ZV-E([0-9]+)M([0-9])").matchEntire(code)?.let { m ->
            val gen = m.groupValues[2].toIntOrNull()
            if (gen != null && roman.containsKey(gen)) {
                return "Sony ZV-E${m.groupValues[1]} ${roman[gen]}"
            }
        }
        return null
    }

    fun generation(raw: String): Generation {
        val code = codeOf(raw)
        return when {
            code in oldCodes -> Generation.OLD
            code in midCodes -> Generation.MID
            names.containsKey(code) -> Generation.NEW
            code.startsWith("ILCE-") || code.startsWith("ILME-") ||
                code.startsWith("ZV-") -> Generation.NEW
            else -> Generation.UNKNOWN
        }
    }
}

enum class Brand(val displayName: String, val defaultIp: String, val usbVendorId: Int) {
    NIKON("尼康 Nikon", "192.168.1.1", 0x04B0),
    SONY("索尼 Sony", "192.168.122.1", 0x054C)
}

/**
 * Date grouping (same semantics as iOS v5): only three buttons
 * 「最近 / 其次 / 全部」, grouped by capture calendar day, not by today.
 * 最近 = latest shooting day only; 其次 = latest three shooting days;
 * 全部 = no limit. (Old today/1-day/1-month filters showed an empty list
 * when the newest card photos were months old.)
 */
enum class DateRange(val label: String, val groupLimit: Int?) {
    LATEST("最近", 1),
    RECENT_THREE("其次", 3),
    ALL("全部", null);

    /** Grouping has no fixed cutoff instant; filtering is [filterByDateGroup]. */
    fun cutoffMillis(now: Long = System.currentTimeMillis()): Long? = null
}

/** Capture calendar day (local midnight millis), null when undated. */
fun dayKeyMillis(captureMillis: Long?): Long? {
    if (captureMillis == null) return null
    val cal = Calendar.getInstance()
    cal.timeInMillis = captureMillis
    cal.set(Calendar.HOUR_OF_DAY, 0)
    cal.set(Calendar.MINUTE, 0)
    cal.set(Calendar.SECOND, 0)
    cal.set(Calendar.MILLISECOND, 0)
    return cal.timeInMillis
}

/**
 * Trim [items] (newest first) to the 最近/其次 day groups. Undated files
 * only appear under 全部; if nothing is dated, return everything so the
 * page is never blank for that reason alone (matches iOS).
 */
fun filterByDateGroup(items: List<CameraFileItem>, range: DateRange): List<CameraFileItem> {
    val limit = range.groupLimit ?: return items
    val days = items.mapNotNull { dayKeyMillis(it.captureMillis) }.toSortedSet(reverseOrder())
    if (days.isEmpty()) return items
    val kept = days.take(limit).toSet()
    return items.filter { dayKeyMillis(it.captureMillis) in kept }
}

/** One photo already imported to the gallery (边拍边传 / manual import). */
data class ImportedRecord(
    val name: String,
    val uriString: String,
    val importedAtMillis: Long
)

/** Persistent imported-photos list (newest first, capped), for 边拍边传. */
object ImportedStore {
    private const val PREFS = "ztransfer"
    private const val KEY = "importedRecords.v1"
    private const val MAX = 300

    @Synchronized
    fun list(context: Context): List<ImportedRecord> {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY, "") ?: ""
        if (raw.isEmpty()) return emptyList()
        return raw.split("\n").mapNotNull { line ->
            val parts = line.split("|", limit = 3)
            if (parts.size < 3) null
            else ImportedRecord(parts[0], parts[1], parts[2].toLongOrNull() ?: 0L)
        }
    }

    @Synchronized
    fun add(context: Context, record: ImportedRecord): List<ImportedRecord> {
        val updated = (listOf(record) + list(context).filter { it.uriString != record.uriString })
            .take(MAX)
        val raw = updated.joinToString("\n") {
            "${it.name.replace("|", "_")}|${it.uriString}|${it.importedAtMillis}"
        }
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putString(KEY, raw).apply()
        return updated
    }
}

data class CameraFileItem(
    val handle: Long, // PTP object handle (unsigned 32-bit stored in Long)
    val name: String,
    val sizeBytes: Long,
    val captureMillis: Long?, // null = camera reported no date
    val formatCode: Int
) {
    val id: String get() = "ptp-$handle"
    val extension: String get() = name.substringAfterLast('.', "").lowercase(Locale.US)
    val badge: String get() = if (extension.isEmpty()) "文件" else extension.uppercase(Locale.US).take(4)
    val isVideo: Boolean get() = extension in setOf("mov", "mp4", "m4v", "avi", "mkv")
    val isRaw: Boolean get() = extension in setOf("nef", "nrw", "arw", "dng", "cr2", "cr3", "raf", "orf", "rw2")
    /** Cross-session dedupe key (1.5): name|size|captureMillis.
     *  Shared by manual import, PTP tether and FTP tether. */
    val dedupeKey: String get() = "$name|$sizeBytes|${captureMillis ?: 0L}"
    /** Pre-1.5 key, still honoured when checking (never written). */
    val legacyDedupeKey: String get() = "$name|$sizeBytes"

    val sizeText: String
        get() = when {
            sizeBytes < 0 -> "大小未知"
            sizeBytes < 1024 -> "$sizeBytes B"
            sizeBytes < 1024 * 1024 -> String.format(Locale.US, "%.0f KB", sizeBytes / 1024.0)
            sizeBytes < 1024L * 1024 * 1024 -> String.format(Locale.US, "%.1f MB", sizeBytes / 1048576.0)
            else -> String.format(Locale.US, "%.2f GB", sizeBytes / 1073741824.0)
        }

    val dateText: String
        get() = captureMillis?.let {
            SimpleDateFormat("yyyy-MM-dd HH:mm", Locale.US).format(Date(it))
        } ?: ""
}

object ImportLedger {
    private const val PREFS = "ztransfer"
    private const val KEY = "importedKeys.v1"
    // In-memory cache: the photo grid checks the ledger on every bind.
    @Volatile private var cached: Set<String>? = null

    fun isImported(context: Context, item: CameraFileItem): Boolean =
        isImported(context, item.name, item.sizeBytes, item.captureMillis)

    /**
     * Shared dedupe check (manual / PTP tether / FTP tether):
     * exact name|size|time, or a pre-1.5 name|size key. When the
     * capture time is unknown (FTP file without EXIF date), any
     * name|size|* entry counts, so camera retries don't duplicate.
     */
    fun isImported(
        context: Context, name: String, sizeBytes: Long, captureMillis: Long?
    ): Boolean {
        val all = keys(context)
        if (all.contains("$name|$sizeBytes")) return true
        if (captureMillis != null && captureMillis > 0) {
            if (all.contains("$name|$sizeBytes|$captureMillis")) return true
            // Imported via FTP before its EXIF date was known.
            return all.contains("$name|$sizeBytes|0")
        }
        val prefix = "$name|$sizeBytes|"
        return all.any { it.startsWith(prefix) }
    }

    @Synchronized
    fun markImported(context: Context, item: CameraFileItem) {
        markImported(context, item.name, item.sizeBytes, item.captureMillis)
    }

    @Synchronized
    fun markImported(
        context: Context, name: String, sizeBytes: Long, captureMillis: Long?
    ) {
        val updated = keys(context).toMutableSet()
        updated.add("$name|$sizeBytes|${captureMillis ?: 0L}")
        cached = updated
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putStringSet(KEY, updated).apply()
    }

    private fun keys(context: Context): Set<String> {
        cached?.let { return it }
        val loaded = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getStringSet(KEY, emptySet()) ?: emptySet()
        cached = loaded
        return loaded
    }
}

/**
 * Saves downloaded / exported files into Pictures/影调即传 via MediaStore
 * (scoped storage on API 29+, legacy public directory + media scan on 26–28).
 */
object MediaStoreSaver {
    const val ALBUM = "影调即传"

    fun mimeTypeFor(fileName: String): String =
        when (fileName.substringAfterLast('.', "").lowercase(Locale.US)) {
            "jpg", "jpeg" -> "image/jpeg"
            "png" -> "image/png"
            "heic" -> "image/heic"
            "heif" -> "image/heif"
            "tif", "tiff" -> "image/tiff"
            "nef" -> "image/x-nikon-nef"
            "nrw" -> "image/x-nikon-nrw"
            "arw" -> "image/x-sony-arw"
            "dng" -> "image/x-adobe-dng"
            "mov" -> "video/quicktime"
            "mp4", "m4v" -> "video/mp4"
            else -> "application/octet-stream"
        }

    /**
     * Opens an OutputStream for a new MediaStore entry. Caller must call
     * [finish] after closing the stream (clears IS_PENDING on API 29+), or
     * [discard] on failure so no half-written entry stays in the gallery.
     */
    class PendingSave(
        val stream: OutputStream,
        val uri: Uri?,
        val displayPath: String,
        private val legacyFile: File?,
        private val captureMillis: Long? = null
    ) {
        fun finish(context: Context) {
            // Legacy: stamp capture time after writing (writes would
            // otherwise overwrite a pre-set mtime).
            if (legacyFile != null && captureMillis != null) {
                try { legacyFile.setLastModified(captureMillis) } catch (_: Exception) {}
            }
            if (uri != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                val values = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
                try {
                    context.contentResolver.update(uri, values, null, null)
                } catch (e: Exception) {
                    LogStore.append("[保存] 清除 IS_PENDING 失败: ${e.message}")
                }
            }
            if (legacyFile != null) {
                try {
                    MediaScannerConnection.scanFile(
                        context, arrayOf(legacyFile.absolutePath), null, null
                    )
                } catch (e: Exception) {
                    LogStore.append("[保存] 媒体扫描失败: ${e.message}")
                }
            }
        }

        fun discard(context: Context) {
            try { stream.close() } catch (_: Exception) {}
            if (uri != null) {
                try { context.contentResolver.delete(uri, null, null) } catch (_: Exception) {}
            }
            legacyFile?.delete()
        }
    }

    fun open(
        context: Context,
        fileName: String,
        captureMillis: Long? = null
    ): PendingSave {
        val mime = mimeTypeFor(fileName)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val collection = when {
                mime.startsWith("video/") -> MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                mime.startsWith("image/") -> MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                else -> MediaStore.Files.getContentUri("external")
            }
            val values = ContentValues().apply {
                put(MediaStore.MediaColumns.DISPLAY_NAME, fileName)
                put(MediaStore.MediaColumns.MIME_TYPE, mime)
                put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_PICTURES + "/" + ALBUM)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
                if (captureMillis != null && collection != MediaStore.Files.getContentUri("external")) {
                    // DATE_TAKEN exists only on Images/Video collections.
                    put(MediaStore.MediaColumns.DATE_TAKEN, captureMillis)
                }
            }
            var uri = try {
                context.contentResolver.insert(collection, values)
            } catch (e: Exception) {
                LogStore.append("[保存] MediaStore 插入失败($mime): ${e.message}，尝试 Files 集合")
                null
            }
            if (uri == null && collection != MediaStore.Files.getContentUri("external")) {
                // Some OEMs reject RAW/unknown image types in the Images collection.
                values.remove(MediaStore.MediaColumns.DATE_TAKEN)
                uri = context.contentResolver.insert(
                    MediaStore.Files.getContentUri("external"), values
                )
            }
            val finalUri = uri ?: throw IllegalStateException("MediaStore 无法创建文件 $fileName")
            val stream = try {
                context.contentResolver.openOutputStream(finalUri, "w")
            } catch (e: Exception) {
                try { context.contentResolver.delete(finalUri, null, null) } catch (_: Exception) {}
                throw e
            } ?: run {
                try { context.contentResolver.delete(finalUri, null, null) } catch (_: Exception) {}
                throw IllegalStateException("MediaStore 无法打开输出流 $fileName")
            }
            return PendingSave(stream, finalUri, "Pictures/$ALBUM/$fileName", null)
        }
        // API 26–28 legacy path (needs WRITE_EXTERNAL_STORAGE, requested by UI).
        @Suppress("DEPRECATION")
        val dir = File(
            Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES), ALBUM
        )
        if (!dir.exists()) dir.mkdirs()
        var file = File(dir, fileName)
        var index = 1
        val base = fileName.substringBeforeLast('.')
        val ext = fileName.substringAfterLast('.', "")
        while (file.exists()) {
            file = File(dir, if (ext.isEmpty()) "${base}_$index" else "${base}_$index.$ext")
            index++
        }
        return PendingSave(FileOutputStream(file), null, file.absolutePath, file, captureMillis)
    }
}
