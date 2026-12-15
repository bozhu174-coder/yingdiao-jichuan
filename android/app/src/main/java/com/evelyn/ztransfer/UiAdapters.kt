package com.evelyn.ztransfer

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.util.Size
import android.view.GestureDetector
import android.view.MotionEvent
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.CheckBox
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.recyclerview.widget.RecyclerView
import com.evelyn.ztransfer.recipes.Recipe

/** Blue-white palette matched to iOS Theme.swift. */
object Theme {
    val background = Color.parseColor("#F0F6FD")
    val card = Color.WHITE
    val accent = Color.parseColor("#0B5FFF")
    val accentSoft = Color.parseColor("#DFECFF")
    val ink = Color.parseColor("#0E172A")
    val textSecondary = Color.parseColor("#53657F")
    val textTertiary = Color.parseColor("#5D718F")
    val success = Color.parseColor("#06715E")
    val danger = Color.parseColor("#C72E2E")
    val hairline = Color.parseColor("#1A2A4A")
}

fun View.dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

/** For layout-param blocks where the receiver is not a View. */
fun Context.dp(value: Int): Int = (value * resources.displayMetrics.density).toInt()

fun roundedBackground(color: Int, radiusDp: Float, context: android.content.Context): GradientDrawable {
    val drawable = GradientDrawable()
    drawable.setColor(color)
    drawable.cornerRadius = radiusDp * context.resources.displayMetrics.density
    return drawable
}

class PhotoAdapter(
    private val manager: CameraManager,
    private val selected: MutableSet<Long>,
    private val onToggleSelect: (CameraFileItem) -> Unit,
    private val onPreview: (CameraFileItem) -> Unit,
    private val onLongPress: (CameraFileItem) -> Unit = {}
) : RecyclerView.Adapter<PhotoAdapter.Holder>() {

    var items: List<CameraFileItem> = emptyList()

    class Holder(val root: LinearLayout) : RecyclerView.ViewHolder(root) {
        lateinit var image: ImageView
        lateinit var badge: TextView
        lateinit var check: CheckBox
        lateinit var name: TextView
        lateinit var meta: TextView
        lateinit var imported: TextView
    }

    override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): Holder {
        val context = parent.context
        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(4), dp(4), dp(4), dp(8))
            background = roundedBackground(Theme.card, 10f, context)
            layoutParams = RecyclerView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { setMargins(dp(4), dp(4), dp(4), dp(4)) }
        }
        val holder = Holder(root)
        val imageFrame = FrameLayout(context)
        holder.image = ImageView(context).apply {
            // CENTER_CROP keeps aspect (never flattened); height scales
            // with screen width so phone cells stay compact.
            scaleType = ImageView.ScaleType.CENTER_CROP
            setBackgroundColor(Theme.accentSoft)
            val widthDp = context.resources.configuration.screenWidthDp
            val imageDp = when {
                widthDp < 420 -> 84
                widthDp < 720 -> 104
                else -> 130
            }
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, dp(imageDp)
            )
        }
        holder.badge = TextView(context).apply {
            textSize = 10f
            setTextColor(Color.WHITE)
            typeface = Typeface.DEFAULT_BOLD
            setPadding(dp(5), dp(1), dp(5), dp(1))
            background = roundedBackground(Theme.ink, 6f, context)
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.TOP or Gravity.START
            ).apply { setMargins(dp(4), dp(4), 0, 0) }
        }
        holder.check = CheckBox(context).apply {
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.TOP or Gravity.END
            )
        }
        holder.imported = TextView(context).apply {
            text = "已导入"
            textSize = 10f
            setTextColor(Color.WHITE)
            setPadding(dp(5), dp(1), dp(5), dp(1))
            background = roundedBackground(Theme.success, 6f, context)
            layoutParams = FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.START
            ).apply { setMargins(dp(4), 0, 0, dp(4)) }
        }
        imageFrame.addView(holder.image)
        imageFrame.addView(holder.badge)
        imageFrame.addView(holder.check)
        imageFrame.addView(holder.imported)
        holder.name = TextView(context).apply {
            textSize = 11f
            setTextColor(Theme.ink)
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.MIDDLE
        }
        holder.meta = TextView(context).apply {
            textSize = 10f
            setTextColor(Theme.textSecondary)
            maxLines = 2
        }
        root.addView(imageFrame)
        root.addView(holder.name)
        root.addView(holder.meta)
        return holder
    }

    override fun getItemCount(): Int = items.size

    override fun onBindViewHolder(holder: Holder, position: Int) {
        val item = items[position]
        holder.name.text = item.name
        holder.meta.text = listOf(item.dateText, item.sizeText)
            .filter { it.isNotEmpty() }.joinToString("\n")
        holder.badge.text = item.badge
        holder.imported.visibility =
            if (ImportLedger.isImported(holder.root.context, item)) View.VISIBLE else View.GONE
        holder.check.setOnCheckedChangeListener(null)
        holder.check.isChecked = selected.contains(item.handle)
        holder.check.setOnCheckedChangeListener { _, _ -> onToggleSelect(item) }
        // Gesture model (matches iOS): single tap = select/deselect,
        // double tap = enlarge preview, long press = action menu
        // (像素蛋糕 / Lightroom / share / delete in camera).
        val detector = GestureDetector(holder.root.context,
            object : GestureDetector.SimpleOnGestureListener() {
                override fun onDown(e: MotionEvent): Boolean = true
                override fun onSingleTapConfirmed(e: MotionEvent): Boolean {
                    onToggleSelect(item); return true
                }
                override fun onDoubleTap(e: MotionEvent): Boolean {
                    onPreview(item); return true
                }
                override fun onLongPress(e: MotionEvent) { onLongPress(item) }
            })
        val touch = View.OnTouchListener { _, event -> detector.onTouchEvent(event); true }
        holder.image.setOnTouchListener(touch)
        holder.root.setOnTouchListener(touch)

        holder.image.contentDescription = item.name
        holder.check.contentDescription = "勾选 ${item.name}"
        val thumb = manager.cachedThumb(item)
        if (thumb != null) {
            holder.image.setImageBitmap(thumb)
        } else {
            holder.image.setImageBitmap(null)
            holder.image.setBackgroundColor(
                if (manager.thumbFailed(item)) Theme.accentSoft else Theme.accentSoft
            )
            manager.loadThumb(item) { loaded ->
                val index = items.indexOfFirst { it.handle == loaded.handle }
                if (index >= 0) notifyItemChanged(index)
            }
        }
    }

    fun refreshItem(item: CameraFileItem) {
        val index = items.indexOfFirst { it.handle == item.handle }
        if (index >= 0) notifyItemChanged(index)
    }
}

class RecipeAdapter(
    private val thumbProvider: (Recipe, (Bitmap?) -> Unit) -> Unit,
    private val onSelect: (Recipe) -> Unit
) : RecyclerView.Adapter<RecipeAdapter.Holder>() {

    var items: List<Recipe> = emptyList()
    var selectedId: String = ""

    class Holder(val root: LinearLayout) : RecyclerView.ViewHolder(root) {
        lateinit var image: ImageView
        lateinit var name: TextView
        lateinit var category: TextView
    }

    override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): Holder {
        val context = parent.context
        // Phone (smallest width < 600dp): compact cell so ~2 rows of
        // the style grid fit under the preview+controls in portrait
        // and the rest scrolls. Tablet cells are unchanged.
        val config = context.resources.configuration
        val smallest = if (config.smallestScreenWidthDp > 0) {
            config.smallestScreenWidthDp
        } else {
            minOf(config.screenWidthDp, config.screenHeightDp)
        }
        val phone = smallest in 1..599
        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(4), dp(4), dp(4), if (phone) dp(4) else dp(8))
            layoutParams = RecyclerView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { setMargins(dp(4), dp(4), dp(4), dp(4)) }
        }
        val holder = Holder(root)
        holder.image = ImageView(context).apply {
            scaleType = ImageView.ScaleType.CENTER_CROP
            setBackgroundColor(Theme.accentSoft)
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                dp(
                    when {
                        phone -> 56
                        context.resources.configuration.screenWidthDp < 420 -> 64
                        else -> 76
                    }
                )
            ).apply { setMargins(0, 0, 0, if (phone) dp(2) else 0) }
        }
        holder.name = TextView(context).apply {
            textSize = 11f
            setTextColor(Theme.ink)
            typeface = Typeface.DEFAULT_BOLD
            // Phone: one line under the thumbnail, ellipsized -- the
            // name/category can never grow up over the image/curve.
            maxLines = if (phone) 1 else 2
            if (phone) setSingleLine(true)
            ellipsize = android.text.TextUtils.TruncateAt.END
            includeFontPadding = false
        }
        holder.category = TextView(context).apply {
            textSize = 10f
            setTextColor(Theme.textSecondary)
            maxLines = 1
            setSingleLine(true)
            ellipsize = android.text.TextUtils.TruncateAt.END
            includeFontPadding = false
        }
        root.addView(holder.image)
        root.addView(holder.name)
        root.addView(holder.category)
        return holder
    }

    override fun getItemCount(): Int = items.size

    override fun onBindViewHolder(holder: Holder, position: Int) {
        val recipe = items[position]
        holder.name.text = recipe.name
        holder.category.text = recipe.category
        val isSelected = recipe.id == selectedId
        holder.root.background = roundedBackground(
            if (isSelected) Theme.accentSoft else Theme.card, 10f, holder.root.context
        )
        holder.root.setOnClickListener { onSelect(recipe) }
        holder.image.setImageBitmap(null)
        holder.image.tag = recipe.id
        thumbProvider(recipe) { bitmap ->
            // Guard against view recycling / group switch: only set if the
            // holder is still bound to this exact recipe.
            if (holder.image.tag == recipe.id && bitmap != null) {
                holder.image.setImageBitmap(bitmap)
            }
        }
    }
}

/** 边拍边传 imported-photos grid: tap = preview, long press = send menu. */
class ImportedAdapter(
    private val onClick: (ImportedRecord) -> Unit,
    private val onLongPress: (ImportedRecord) -> Unit
) : RecyclerView.Adapter<ImportedAdapter.Holder>() {

    var items: List<ImportedRecord> = emptyList()

    class Holder(val root: LinearLayout) : RecyclerView.ViewHolder(root) {
        lateinit var image: ImageView
        lateinit var name: TextView
        lateinit var meta: TextView
    }

    override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): Holder {
        val context = parent.context
        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(4), dp(4), dp(4), dp(8))
            background = roundedBackground(Theme.card, 10f, context)
            layoutParams = RecyclerView.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { setMargins(dp(4), dp(4), dp(4), dp(4)) }
        }
        val holder = Holder(root)
        holder.image = ImageView(context).apply {
            scaleType = ImageView.ScaleType.CENTER_CROP
            setBackgroundColor(Theme.accentSoft)
            val widthDp = context.resources.configuration.screenWidthDp
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                dp(if (widthDp < 420) 88 else if (widthDp < 720) 108 else 132)
            )
        }
        holder.name = TextView(context).apply {
            textSize = 11f
            setTextColor(Theme.ink)
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.MIDDLE
        }
        holder.meta = TextView(context).apply {
            textSize = 10f
            setTextColor(Theme.textSecondary)
            maxLines = 1
        }
        root.addView(holder.image)
        root.addView(holder.name)
        root.addView(holder.meta)
        return holder
    }

    override fun getItemCount(): Int = items.size

    override fun onBindViewHolder(holder: Holder, position: Int) {
        val record = items[position]
        holder.name.text = record.name
        holder.meta.text = java.text.SimpleDateFormat("MM-dd HH:mm", java.util.Locale.US)
            .format(java.util.Date(record.importedAtMillis))
        holder.root.setOnClickListener { onClick(record) }
        holder.root.setOnLongClickListener { onLongPress(record); true }
        holder.image.tag = record.uriString
        holder.image.setImageBitmap(null)
        loadGalleryThumb(holder.root.context, record.uriString) { bitmap ->
            if (holder.image.tag == record.uriString && bitmap != null) {
                holder.image.setImageBitmap(bitmap)
            }
        }
    }

    private fun loadGalleryThumb(
        context: Context, uriString: String, callback: (Bitmap?) -> Unit
    ) {
        thumbExecutor.execute {
            val bitmap = try {
                val uri = Uri.parse(uriString)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    context.contentResolver.loadThumbnail(uri, Size(400, 400), null)
                } else {
                    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
                    context.contentResolver.openInputStream(uri)?.use { stream ->
                        BitmapFactory.decodeStream(stream, null, bounds)
                    }
                    var sample = 1
                    while (bounds.outWidth / (sample * 2) >= 400) sample *= 2
                    context.contentResolver.openInputStream(uri)?.use { stream ->
                        BitmapFactory.decodeStream(
                            stream, null,
                            BitmapFactory.Options().apply { inSampleSize = sample }
                        )
                    }
                }
            } catch (_: Exception) {
                null
            }
            holderPost(context, bitmap, callback)
        }
    }

    private companion object {
        val thumbExecutor = java.util.concurrent.Executors.newFixedThreadPool(3) { r ->
            Thread(r, "imported-thumb").apply { isDaemon = true }
        }
    }

    private fun holderPost(context: Context, bitmap: Bitmap?, callback: (Bitmap?) -> Unit) {
        android.os.Handler(android.os.Looper.getMainLooper()).post { callback(bitmap) }
    }
}
