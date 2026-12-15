package com.evelyn.ztransfer.recipes

import android.graphics.Bitmap
import java.util.Random
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min

/**
 * Parametric recipe engine — Android approximation of the iOS CIColorCube
 * pipeline, documented honestly:
 *
 * iOS builds a 32³ colour cube in Core Image and adds temperature/tint,
 * vignette and grain as separate filters. Android has no CIColorCube, so
 * here the same per-pixel transform (exposure → highlights/shadows →
 * contrast S-curve → fade/black point → saturation/vibrance/selective HSL
 * → split toning → sepia, formulas ported from BuiltInRecipes.swift) is
 * baked into a cached 32³ LUT per recipe and applied with trilinear
 * interpolation. Temperature/tint, which iOS does with
 * CITemperatureAndTint, are approximated as per-channel gains folded into
 * the LUT. Vignette and grain are applied per pixel after the LUT.
 * The result is visually equivalent in direction and strength, not
 * bit-identical to iOS.
 *
 * 强度 (strength 0..1) blends processed over original.
 * 颗粒 (grainAmount 0..100) is a separate user slider, independent of the
 * recipe's own grain parameter; the UI defaults it low because the iOS
 * field feedback was that recipe grain was far too strong.
 */
object RecipeEngine {

    private const val LUT_DIM = 32
    private val lutCache = object : android.util.LruCache<String, IntArray>(8) {}

    /**
     * Returns a NEW bitmap with the recipe applied; [source] is untouched.
     * Safe to call on a background thread. For full-resolution export pass
     * the full-size bitmap; processing is row-chunked to bound memory.
     */
    fun apply(source: Bitmap, recipe: Recipe, strength: Double, grainAmount: Double): Bitmap {
        val clampedStrength = strength.coerceIn(0.0, 1.0)
        val output = source.copy(Bitmap.Config.ARGB_8888, true)
            ?: throw IllegalStateException("无法复制图片（内存不足？）")
        if (clampedStrength <= 0.001 && grainAmount <= 0.0) return output

        val lut = lutFor(recipe)
        val width = output.width
        val height = output.height
        val centerX = width / 2.0
        val centerY = height / 2.0
        val maxRadius = max(centerX, centerY).coerceAtLeast(1.0)
        val vignetteStrength = recipe.vignette / 100.0 * 0.55
        // Grain sigma: amount 100 ≈ ±38/255 noise; default UI value is low.
        val grainSigma = grainAmount / 100.0 * 38.0
        val random = Random(0x5EEDL) // deterministic grain, stable between preview/export

        val rowChunk = 64
        val pixels = IntArray(width * rowChunk)
        var y = 0
        while (y < height) {
            val rows = min(rowChunk, height - y)
            output.getPixels(pixels, 0, width, 0, y, width, rows)
            for (row in 0 until rows) {
                val py = y + row
                val dy = (py - centerY) / maxRadius
                for (x in 0 until width) {
                    val index = row * width + x
                    val pixel = pixels[index]
                    val a = (pixel ushr 24) and 0xFF
                    val r0 = (pixel shr 16) and 0xFF
                    val g0 = (pixel shr 8) and 0xFF
                    val b0 = pixel and 0xFF

                    var processed = lutLookup(lut, r0, g0, b0)
                    var r = (processed shr 16) and 0xFF
                    var g = (processed shr 8) and 0xFF
                    var b = processed and 0xFF

                    if (vignetteStrength > 0.0) {
                        val dx = (x - centerX) / maxRadius
                        val dist2 = dx * dx + dy * dy
                        val factor = (1.0 - vignetteStrength * dist2 * 0.5).coerceIn(0.0, 1.0)
                        r = (r * factor).toInt()
                        g = (g * factor).toInt()
                        b = (b * factor).toInt()
                    }

                    // Strength blend over the original.
                    r = blend(r0, r, clampedStrength)
                    g = blend(g0, g, clampedStrength)
                    b = blend(b0, b, clampedStrength)

                    if (grainSigma > 0.0) {
                        val noise = (random.nextGaussian() * grainSigma).toInt()
                        r = (r + noise).coerceIn(0, 255)
                        g = (g + noise).coerceIn(0, 255)
                        b = (b + noise).coerceIn(0, 255)
                    }
                    pixels[index] = (a shl 24) or (r shl 16) or (g shl 8) or b
                }
            }
            output.setPixels(pixels, 0, width, 0, y, width, rows)
            y += rows
        }
        return output
    }

    private fun blend(original: Int, processed: Int, strength: Double): Int =
        (original + (processed - original) * strength).toInt().coerceIn(0, 255)

    // ---- LUT ----

    private fun lutFor(recipe: Recipe): IntArray {
        synchronized(lutCache) {
            lutCache.get(recipe.id)?.let { return it }
        }
        val dim = LUT_DIM
        val lut = IntArray(dim * dim * dim)
        val denom = (dim - 1).toDouble()
        var index = 0
        for (b in 0 until dim) {
            for (g in 0 until dim) {
                for (r in 0 until dim) {
                    val out = transform(r / denom, g / denom, b / denom, recipe)
                    lut[index++] = (to255(out.first) shl 16) or
                        (to255(out.second) shl 8) or to255(out.third)
                }
            }
        }
        synchronized(lutCache) { lutCache.put(recipe.id, lut) }
        return lut
    }

    private fun to255(v: Double): Int = (v.coerceIn(0.0, 1.0) * 255.0 + 0.5).toInt()

    /** Trilinear interpolation in the 32³ LUT. Input/output packed RGB 0..255. */
    private fun lutLookup(lut: IntArray, r: Int, g: Int, b: Int): Int {
        val dim = LUT_DIM
        val scale = (dim - 1) / 255.0
        val fr = r * scale
        val fg = g * scale
        val fb = b * scale
        val r0 = floor(fr).toInt().coerceIn(0, dim - 2)
        val g0 = floor(fg).toInt().coerceIn(0, dim - 2)
        val b0 = floor(fb).toInt().coerceIn(0, dim - 2)
        val tr = fr - r0
        val tg = fg - g0
        val tb = fb - b0

        fun at(rr: Int, gg: Int, bb: Int): Int = lut[(bb * dim + gg) * dim + rr]
        fun channel(pixel: Int, shift: Int): Double = ((pixel shr shift) and 0xFF).toDouble()
        fun interp(shift: Int): Int {
            val c000 = channel(at(r0, g0, b0), shift)
            val c100 = channel(at(r0 + 1, g0, b0), shift)
            val c010 = channel(at(r0, g0 + 1, b0), shift)
            val c110 = channel(at(r0 + 1, g0 + 1, b0), shift)
            val c001 = channel(at(r0, g0, b0 + 1), shift)
            val c101 = channel(at(r0 + 1, g0, b0 + 1), shift)
            val c011 = channel(at(r0, g0 + 1, b0 + 1), shift)
            val c111 = channel(at(r0 + 1, g0 + 1, b0 + 1), shift)
            val v = c000 * (1 - tr) * (1 - tg) * (1 - tb) +
                c100 * tr * (1 - tg) * (1 - tb) +
                c010 * (1 - tr) * tg * (1 - tb) +
                c110 * tr * tg * (1 - tb) +
                c001 * (1 - tr) * (1 - tg) * tb +
                c101 * tr * (1 - tg) * tb +
                c011 * (1 - tr) * tg * tb +
                c111 * tr * tg * tb
            return (v + 0.5).toInt().coerceIn(0, 255)
        }
        return (interp(16) shl 16) or (interp(8) shl 8) or interp(0)
    }

    // ---- per-pixel transform, ported from iOS RecipeEngine.transform ----

    private fun transform(
        red: Double, green: Double, blue: Double, recipe: Recipe
    ): Triple<Double, Double, Double> {
        var r = red
        var g = green
        var b = blue

        // Temperature/tint as channel gains (Android approximation of
        // CITemperatureAndTint; +temperature warms, +tint adds magenta).
        if (recipe.temperature != 0.0 || recipe.tint != 0.0) {
            val t = recipe.temperature / 100.0
            val tint = recipe.tint / 100.0
            r *= 1.0 + t * 0.18 + tint * 0.05
            g *= 1.0 - tint * 0.10
            b *= 1.0 - t * 0.22 + tint * 0.05
        }

        if (recipe.exposure != 0.0) {
            val scale = 1 + recipe.exposure / 200.0
            r *= scale; g *= scale; b *= scale
        }

        if (recipe.highlights != 0.0 || recipe.shadows != 0.0) {
            val lum = luminance(r, g, b)
            val shadowWeight = (1 - lum) * (1 - lum)
            val highlightWeight = lum * lum
            val factor = 1 +
                recipe.shadows / 100.0 * 0.35 * shadowWeight +
                recipe.highlights / 100.0 * 0.35 * highlightWeight
            r *= factor; g *= factor; b *= factor
        }

        if (recipe.contrast != 0.0) {
            val k = recipe.contrast / 100.0
            r = contrastCurve(r, k)
            g = contrastCurve(g, k)
            b = contrastCurve(b, k)
        }

        val lift = recipe.fade / 100.0 * 0.16 + recipe.blackPoint / 100.0 * 0.12
        if (lift != 0.0) {
            r = r * (1 - lift) + lift
            g = g * (1 - lift) + lift
            b = b * (1 - lift) + lift
        }

        r = clamp01(r); g = clamp01(g); b = clamp01(b)

        if (recipe.monochrome) {
            val lum = luminance(r, g, b)
            r = lum; g = lum; b = lum
        } else {
            val hsv = rgbToHsv(r, g, b)
            var h = hsv.first
            var s = hsv.second
            val v = hsv.third
            var satScale = 1 + recipe.saturation / 100.0
            if (recipe.vibrance != 0.0) {
                satScale *= 1 + recipe.vibrance / 100.0 * (1 - s) * 0.8
            }
            val ranges = arrayOf(
                doubleArrayOf(0.0, 35.0, recipe.hueRed, recipe.satRed),
                doubleArrayOf(30.0, 30.0, recipe.hueSkin, recipe.satSkin),
                doubleArrayOf(55.0, 30.0, recipe.hueYellow, recipe.satYellow),
                doubleArrayOf(120.0, 55.0, recipe.hueGreen, recipe.satGreen),
                doubleArrayOf(220.0, 55.0, recipe.hueBlue, recipe.satBlue)
            )
            val chromaGate = min(1.0, s * 2.5)
            if (chromaGate > 0) {
                for (range in ranges) {
                    val center = range[0]; val width = range[1]
                    val hueShift = range[2]; val satShift = range[3]
                    if (hueShift == 0.0 && satShift == 0.0) continue
                    var distance = abs(h - center)
                    if (distance > 180) distance = 360 - distance
                    if (distance >= width) continue
                    val t = 1 - distance / width
                    val weight = t * t * (3 - 2 * t) * chromaGate
                    h += hueShift * weight
                    satScale *= 1 + satShift / 100.0 * weight
                }
            }
            s = clamp01(s * max(satScale, 0.0))
            h %= 360.0
            if (h < 0) h += 360
            val rgb = hsvToRgb(h, s, v)
            r = rgb.first; g = rgb.second; b = rgb.third
        }

        if (recipe.splitTone != 0.0 || recipe.highlightTone != 0.0) {
            val lum = luminance(r, g, b)
            val shadowWeight = (1 - lum) * (1 - lum)
            val highlightWeight = lum * lum
            val shadow = recipe.splitTone / 100.0
            if (shadow < 0) {
                val t = -shadow
                r -= 0.10 * t * shadowWeight
                g += 0.04 * t * shadowWeight
                b += 0.08 * t * shadowWeight
            } else if (shadow > 0) {
                r += 0.07 * shadow * shadowWeight
                g += 0.01 * shadow * shadowWeight
                b += 0.03 * shadow * shadowWeight
            }
            val highlight = recipe.highlightTone / 100.0
            if (highlight > 0) {
                r += 0.07 * highlight * highlightWeight
                g += 0.03 * highlight * highlightWeight
                b -= 0.06 * highlight * highlightWeight
            } else if (highlight < 0) {
                val t = -highlight
                r -= 0.05 * t * highlightWeight
                g += 0.01 * t * highlightWeight
                b += 0.07 * t * highlightWeight
            }
        }

        if (recipe.sepia > 0) {
            val lum = luminance(r, g, b)
            val mix = recipe.sepia / 100.0 * if (recipe.monochrome) 0.85 else 0.45
            r += (lum * 1.07 - r) * mix
            g += (lum * 0.95 - g) * mix
            b += (lum * 0.78 - b) * mix
        }

        return Triple(clamp01(r), clamp01(g), clamp01(b))
    }

    private fun contrastCurve(x: Double, k: Double): Double {
        val clamped = clamp01(x)
        return if (k >= 0) {
            val smooth = clamped * clamped * (3 - 2 * clamped)
            clamped + k * 0.6 * (smooth - clamped)
        } else {
            clamped + k * 0.45 * (clamped - 0.5)
        }
    }

    private fun luminance(r: Double, g: Double, b: Double): Double =
        0.2126 * r + 0.7152 * g + 0.0722 * b

    private fun clamp01(x: Double): Double = x.coerceIn(0.0, 1.0)

    private fun rgbToHsv(r: Double, g: Double, b: Double): Triple<Double, Double, Double> {
        val maxV = max(r, max(g, b))
        val minV = min(r, min(g, b))
        val delta = maxV - minV
        var h = 0.0
        if (delta > 0.000001) {
            h = when (maxV) {
                r -> 60 * (((g - b) / delta) % 6)
                g -> 60 * ((b - r) / delta + 2)
                else -> 60 * ((r - g) / delta + 4)
            }
            if (h < 0) h += 360
        }
        val s = if (maxV > 0.000001) delta / maxV else 0.0
        return Triple(h, s, maxV)
    }

    private fun hsvToRgb(h: Double, s: Double, v: Double): Triple<Double, Double, Double> {
        if (s <= 0.000001) return Triple(v, v, v)
        val sector = h / 60
        val i = floor(sector).toInt() % 6
        val f = sector - floor(sector)
        val p = v * (1 - s)
        val q = v * (1 - s * f)
        val t = v * (1 - s * (1 - f))
        return when (i) {
            0 -> Triple(v, t, p)
            1 -> Triple(q, v, p)
            2 -> Triple(p, v, t)
            3 -> Triple(p, q, v)
            4 -> Triple(t, p, v)
            else -> Triple(v, p, q)
        }
    }
}
