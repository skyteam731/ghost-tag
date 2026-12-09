package com.ghosttag.client

import android.content.Context
import android.graphics.BitmapFactory
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import java.io.File
import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlin.random.Random
import kotlin.coroutines.resume
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Cache
import okhttp3.Call
import okhttp3.Callback
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response

internal data class StreetTileKey(val zoom: Int, val x: Int, val y: Int)

internal object OpenStreetMapTiles {
    const val attributionUrl = "https://www.openstreetmap.org/copyright"
    private const val tileEndpoint = "https://tile.openstreetmap.org"
    // Retain previously viewed areas for offline revisits. The cache remains private
    // to this app and OkHttp still honors the tile server's cache headers.
    private const val cacheBytes = 192L * 1024 * 1024
    private var client: OkHttpClient? = null

    @Synchronized
    private fun client(context: Context): OkHttpClient = client ?: OkHttpClient.Builder()
        // OkHttp's disk cache handles expiry, ETag and conditional revalidation.
        .cache(Cache(File(context.cacheDir, "osm-raster"), cacheBytes))
        .callTimeout(20, TimeUnit.SECONDS)
        .connectTimeout(10, TimeUnit.SECONDS)
        .readTimeout(12, TimeUnit.SECONDS)
        .followRedirects(false)
        .build().also { client = it }

    suspend fun load(context: Context, key: StreetTileKey): ImageBitmap? {
        // A single retry helps with short mobile-network drops without creating a
        // request storm when the provider is unreachable.
        repeat(2) { attempt ->
            val image = loadOnce(context, key)
            if (image != null) return image
            if (attempt == 0) kotlinx.coroutines.delay(350L + Random.nextLong(300L))
        }
        // Use a recently viewed tile while offline. No new tile is prefetched;
        // the normal requests above remain limited to the visible viewport.
        return loadCached(context, key)
    }

    private suspend fun loadOnce(context: Context, key: StreetTileKey): ImageBitmap? = suspendCancellableCoroutine { continuation ->
        val request = tileRequest(key).build()
        val call = client(context).newCall(request)
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, error: IOException) {
                continuation.resume(null)
            }

            override fun onResponse(call: Call, response: Response) {
                val image = try {
                    response.use {
                        if (it.isSuccessful && it.body?.contentType()?.type == "image") {
                            it.body?.byteStream()?.use(BitmapFactory::decodeStream)?.asImageBitmap()
                        } else null
                    }
                } catch (_: IOException) {
                    null
                }
                continuation.resume(image)
            }
        })
    }

    private suspend fun loadCached(context: Context, key: StreetTileKey): ImageBitmap? = suspendCancellableCoroutine { continuation ->
        val request = tileRequest(key)
            .cacheControl(okhttp3.CacheControl.Builder().onlyIfCached().maxStale(14, TimeUnit.DAYS).build())
            .build()
        val call = client(context).newCall(request)
        continuation.invokeOnCancellation { call.cancel() }
        call.enqueue(object : Callback {
            override fun onFailure(call: Call, error: IOException) { continuation.resume(null) }
            override fun onResponse(call: Call, response: Response) {
                val image = try {
                    response.use {
                        if (it.isSuccessful && it.body?.contentType()?.type == "image") {
                            it.body?.byteStream()?.use(BitmapFactory::decodeStream)?.asImageBitmap()
                        } else null
                    }
                } catch (_: IOException) { null }
                continuation.resume(image)
            }
        })
    }

    private fun tileRequest(key: StreetTileKey) = Request.Builder()
        .url("$tileEndpoint/${key.zoom}/${key.x}/${key.y}.png")
        .header("User-Agent", "GhostTag-Android/${BuildConfig.VERSION_NAME} (${BuildConfig.APPLICATION_ID})")
}
