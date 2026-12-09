package com.ghosttag.client

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ImageDecoder
import android.graphics.Paint
import android.graphics.Rect
import android.net.Uri
import java.io.ByteArrayOutputStream
import java.io.IOException
import kotlin.math.roundToInt

internal const val MAX_PHOTO_BYTES = 2 * 1024 * 1024

internal fun readTaskPhoto(resolver: ContentResolver, uri: Uri): ByteArray {
    val source = ImageDecoder.createSource(resolver, uri)
    val decoded = ImageDecoder.decodeBitmap(source) { decoder, image, _ ->
        val original = image.size
        require(original.width > 0 && original.height > 0) { "照片尺寸无效" }
        val factor = minOf(1.0, 1600.0 / maxOf(original.width, original.height))
        decoder.setTargetSize((original.width * factor).roundToInt().coerceAtLeast(1),
            (original.height * factor).roundToInt().coerceAtLeast(1))
        decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
    }
    try {
        var scale = 1.0
        repeat(3) {
            val width = (decoded.width * scale).roundToInt().coerceAtLeast(1)
            val height = (decoded.height * scale).roundToInt().coerceAtLeast(1)
            val flattened = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
            try {
                Canvas(flattened).apply {
                    drawColor(Color.WHITE)
                    drawBitmap(decoded, null, Rect(0, 0, width, height), Paint(Paint.FILTER_BITMAP_FLAG))
                }
                val output = ByteArrayOutputStream()
                for (quality in listOf(88, 76, 62)) {
                    output.reset()
                    if (flattened.compress(Bitmap.CompressFormat.JPEG, quality, output) && output.size() in 1..MAX_PHOTO_BYTES) {
                        return output.toByteArray()
                    }
                }
            } finally {
                flattened.recycle()
            }
            scale *= 0.75
        }
    } finally {
        decoded.recycle()
    }
    throw IOException("照片无法压缩至 2 MiB，请换一张")
}
