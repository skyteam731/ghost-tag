package com.ghosttag.client

import android.graphics.Paint
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.nativeCanvas
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.LifecycleStartEffect
import kotlin.math.PI
import kotlin.math.atan
import kotlin.math.ceil
import kotlin.math.cos
import kotlin.math.floor
import kotlin.math.ln
import kotlin.math.log2
import kotlin.math.pow
import kotlin.math.roundToInt
import kotlin.math.sinh
import kotlin.math.tan
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

internal fun Room.roleAt(position: Position): Role =
    players.firstOrNull { it.id == position.playerId }?.role ?: if (position.playerId == "gm") Role.GM else Role.UNASSIGNED

private const val minZoom = 2.0
private const val maxZoom = 19.0
private const val streetZoom = 17.0
private const val mercatorLimit = 85.05112878
private const val earthCircumferenceMeters = 40_075_016.686

private data class WorldPoint(val x: Double, val y: Double)
private data class StreetCamera(val center: WorldPoint, val zoom: Double)
private data class StreetMarker(val position: Position, val point: WorldPoint, val role: Role, val own: Boolean)
private data class VisibleStreetTile(val key: StreetTileKey, val column: Int)
private data class StreetScale(val meters: Double, val pixels: Float)

@Composable
internal fun LivePositionsMap(room: Room, positions: List<Position>) {
    val markers = remember(positions, room.players, room.viewer.id) {
        val roles = room.players.associate { it.id to it.role }
        positions.asSequence()
            .filter { it.latitude in -90.0..90.0 && it.longitude in -180.0..180.0 }
            .distinctBy(Position::playerId)
            .map { position ->
                val role = roles[position.playerId] ?: if (position.playerId == "gm") Role.GM else Role.UNASSIGNED
                StreetMarker(position, project(position.latitude, position.longitude), role, position.playerId == room.viewer.id)
            }
            .sortedWith(compareBy<StreetMarker> { it.own }.thenBy { it.position.playerId })
            .toList()
    }
    if (markers.isEmpty()) return

    val context = LocalContext.current.applicationContext
    val uri = LocalUriHandler.current
    val density = LocalDensity.current
    val tilePixels = 256.0 * density.density.coerceAtMost(2f)
    val fitPadding = with(density) { 45.dp.toPx() }
    val maxScalePixels = with(density) { 84.dp.toPx() }
    val latestMarkers by rememberUpdatedState(markers)
    val own = markers.firstOrNull(StreetMarker::own)
    val labelPaint = remember { Paint(Paint.ANTI_ALIAS_FLAG).apply { textAlign = Paint.Align.CENTER } }
    var camera by remember(room.code) { mutableStateOf<StreetCamera?>(null) }
    var viewport by remember { mutableStateOf(IntSize.Zero) }
    var viewportOnScreen by remember { mutableStateOf(false) }
    var started by remember { mutableStateOf(false) }
    var selectedId by remember(room.code) { mutableStateOf<String?>(null) }
    var images by remember(room.code) { mutableStateOf<Map<StreetTileKey, ImageBitmap>>(emptyMap()) }
    var failed by remember(room.code) { mutableStateOf<Set<StreetTileKey>>(emptySet()) }
    var retry by remember(room.code) { mutableIntStateOf(0) }

    LifecycleStartEffect(Unit) {
        started = true
        onStopOrDispose { started = false }
    }

    LaunchedEffect(room.code, viewport, markers) {
        if (camera == null && viewport != IntSize.Zero) {
            camera = fitCamera(markers, viewport, tilePixels, fitPadding)
        }
        if (selectedId != null && markers.none { it.position.playerId == selectedId }) selectedId = null
    }

    val current = camera
    val visibleTiles = remember(current, viewport, tilePixels) {
        if (current == null || viewport == IntSize.Zero) emptyList() else visibleTiles(current, viewport, tilePixels)
    }
    val visibleKeys = remember(visibleTiles) { visibleTiles.mapTo(mutableSetOf(), VisibleStreetTile::key) }
    val shouldLoad = started && viewportOnScreen && visibleKeys.isNotEmpty()
    LaunchedEffect(shouldLoad, visibleKeys, retry) {
        if (!shouldLoad) return@LaunchedEffect
        images = images.filterKeys { it in visibleKeys }
        failed = emptySet()
        // Wait briefly for the viewport to settle, then request only displayed tiles.
        delay(140)
        coroutineScope {
            for (key in visibleKeys - images.keys) {
                launch {
                    val image = OpenStreetMapTiles.load(context, key)
                    if (image != null) images = images + (key to image) else failed = failed + key
                }
            }
        }
    }

    GameCard {
        Text(if (room.locationSharing.sharingDisabled) "本机地图" else "可见位置 · ${markers.size}",
            style = MaterialTheme.typography.titleMedium)
        Box(
            Modifier.fillMaxWidth().height(318.dp).clip(ButtonShape).background(CanvasWhite)
                .onGloballyPositioned { coordinates ->
                    viewport = coordinates.size
                    val clipped = coordinates.boundsInWindow()
                    viewportOnScreen = clipped.width > 0f && clipped.height > 0f
                }
                .semantics { contentDescription = "实时街道地图。可拖动和平移，用下方按钮或双指缩放。" }
                .pointerInput(room.code, tilePixels) {
                    detectTransformGestures { centroid, pan, zoom, _ ->
                        val previous = camera ?: return@detectTransformGestures
                        val fromCenter = centroid - Offset(viewport.width / 2f, viewport.height / 2f)
                        val newZoom = (previous.zoom + log2(zoom.toDouble())).coerceIn(minZoom, maxZoom)
                        val oldWidth = worldPixels(previous.zoom, tilePixels)
                        val newWidth = worldPixels(newZoom, tilePixels)
                        camera = StreetCamera(
                            WorldPoint(
                                wrapWorld(previous.center.x + fromCenter.x / oldWidth - (fromCenter.x + pan.x) / newWidth),
                                (previous.center.y + fromCenter.y / oldWidth - (fromCenter.y + pan.y) / newWidth).coerceIn(0.0, 1.0)
                            ),
                            newZoom
                        )
                    }
                }
                .pointerInput(room.code, tilePixels) {
                    detectTapGestures(onTap = { tap ->
                        val previous = camera ?: return@detectTapGestures
                        val hitRadius = 25.dp.toPx()
                        val nearby = latestMarkers.mapNotNull { marker ->
                            val distance = (markerOffset(marker.point, previous, viewport, tilePixels) - tap).getDistance()
                            marker.position.playerId.takeIf { distance <= hitRadius }?.let { it to distance }
                        }.sortedBy { it.second }.map { it.first }
                        val selectedIndex = nearby.indexOf(selectedId)
                        selectedId = nearby.getOrNull(selectedIndex + 1) ?: nearby.firstOrNull()
                    })
                }
        ) {
            Canvas(Modifier.fillMaxSize()) {
                val view = current ?: return@Canvas
                val worldWidth = worldPixels(view.zoom, tilePixels)
                if (images.size < visibleKeys.size) {
                    val step = 26.dp.toPx()
                    for (column in 1..(size.width / step).toInt()) {
                        val x = column * step
                        drawLine(Line, Offset(x, 0f), Offset(x, size.height))
                    }
                    for (row in 1..(size.height / step).toInt()) {
                        val y = row * step
                        drawLine(Line, Offset(0f, y), Offset(size.width, y))
                    }
                }
                visibleTiles.forEach { tile ->
                    val image = images[tile.key] ?: return@forEach
                    val count = 1 shl tile.key.zoom
                    val edge = worldWidth / count
                    val left = center.x + tile.column * edge - view.center.x * worldWidth
                    val top = center.y + tile.key.y * edge - view.center.y * worldWidth
                    val x = left.roundToInt()
                    val y = top.roundToInt()
                    drawImage(
                        image, dstOffset = IntOffset(x, y),
                        dstSize = IntSize((left + edge).roundToInt() - x, (top + edge).roundToInt() - y),
                        filterQuality = FilterQuality.Medium
                    )
                }
                val radius = 12.dp.toPx()
                labelPaint.color = Paper.toArgb()
                labelPaint.textSize = 11.dp.toPx()
                markers.sortedBy { it.position.playerId == selectedId }.forEach { marker ->
                    val point = markerOffset(marker.point, view, viewport, tilePixels)
                    if (marker.own || marker.position.playerId == selectedId) {
                        drawCircle(Ink, radius + 4.dp.toPx(), point)
                    }
                    drawCircle(Paper, radius + 2.dp.toPx(), point)
                    val (color, label) = markerStyle(marker.role)
                    drawCircle(color, radius, point)
                    val baseline = point.y - (labelPaint.ascent() + labelPaint.descent()) / 2
                    drawContext.canvas.nativeCanvas.drawText(if (marker.own) "我" else label, point.x, baseline, labelPaint)
                }
            }
            Surface(
                modifier = Modifier.align(Alignment.TopEnd).padding(8.dp),
                shape = ButtonShape, color = Paper.copy(alpha = .95f), shadowElevation = 2.dp
            ) {
                Column {
                    MapZoomButton("＋", "放大地图", current != null && current.zoom < maxZoom) {
                        camera = camera?.let { it.copy(zoom = (it.zoom + 1).coerceAtMost(maxZoom)) }
                    }
                    MapZoomButton("−", "缩小地图", current != null && current.zoom > minZoom) {
                        camera = camera?.let { it.copy(zoom = (it.zoom - 1).coerceAtLeast(minZoom)) }
                    }
                }
            }
            if (current != null) {
                val scale = streetScale(current, tilePixels, maxScalePixels)
                Surface(Modifier.align(Alignment.BottomStart), shape = RoundedCornerShape(topEnd = 8.dp), color = Paper.copy(alpha = .95f)) {
                    Column(Modifier.padding(horizontal = 7.dp, vertical = 3.dp)) {
                        val label = if (scale.meters >= 1_000) "${(scale.meters / 1_000).roundToInt()} 公里"
                            else "${scale.meters.roundToInt()} 米"
                        Text(label, style = MaterialTheme.typography.labelSmall)
                        Canvas(Modifier.width(with(density) { scale.pixels.toDp() }).height(5.dp)) {
                            drawLine(Ink, Offset(1f, 1f), Offset(1f, size.height), strokeWidth = 1.dp.toPx())
                            drawLine(Ink, Offset(1f, size.height), Offset(size.width - 1f, size.height), strokeWidth = 1.dp.toPx())
                            drawLine(Ink, Offset(size.width - 1f, 1f), Offset(size.width - 1f, size.height), strokeWidth = 1.dp.toPx())
                        }
                    }
                }
            }
            Surface(
                Modifier.align(Alignment.BottomEnd), shape = RoundedCornerShape(topStart = 8.dp),
                color = Paper.copy(alpha = .97f)
            ) {
                Text("© OpenStreetMap contributors",
                    Modifier.clickable { uri.openUri(OpenStreetMapTiles.attributionUrl) }
                        .padding(horizontal = 7.dp, vertical = 5.dp),
                    color = Ink, style = MaterialTheme.typography.labelSmall)
            }
        }

        Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            SecondaryAction("显示全部", { camera = fitCamera(markers, viewport, tilePixels, fitPadding) },
                Modifier.weight(1f), enabled = viewport != IntSize.Zero)
            if (own != null) {
                SecondaryAction("回到自己", {
                    camera = StreetCamera(own.point, maxOf(camera?.zoom ?: streetZoom, streetZoom))
                    selectedId = own.position.playerId
                }, Modifier.weight(1f))
            }
        }
        markers.firstOrNull { it.position.playerId == selectedId }?.let { marker ->
            val name = marker.position.nickname + if (marker.own) "（我）" else ""
            Text("$name · ${marker.role.label}", style = MaterialTheme.typography.bodyLarge, maxLines = 1,
                overflow = TextOverflow.Ellipsis)
        }
        if (failed.isNotEmpty()) {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text(if (images.isEmpty()) "地图服务当前无法连接（国内网络可能受限）。位置标记仍可查看，已缓存区域可离线显示。" else "部分地图区域未加载，已加载区域和玩家位置仍可查看。",
                    Modifier.weight(1f), color = QuietInk, style = MaterialTheme.typography.bodyMedium)
                TextButton(onClick = { retry++ }) { Text("重试") }
            }
        }
    }
}

@Composable
private fun MapZoomButton(text: String, description: String, enabled: Boolean, onClick: () -> Unit) {
    IconButton(onClick = onClick, enabled = enabled, modifier = Modifier.size(48.dp).semantics {
        contentDescription = description
    }) {
        Text(text, fontSize = 21.sp)
    }
}

private fun fitCamera(markers: List<StreetMarker>, viewport: IntSize, tilePixels: Double, padding: Float): StreetCamera {
    val first = markers.first().point
    if (markers.size == 1) return StreetCamera(first, streetZoom)
    val xs = markers.map { first.x + deltaWorld(it.point.x - first.x) }
    val minX = xs.min()
    val maxX = xs.max()
    val minY = markers.minOf { it.point.y }
    val maxY = markers.maxOf { it.point.y }
    val availableWidth = (viewport.width - 2 * padding).coerceAtLeast(1f)
    val availableHeight = (viewport.height - 2 * padding).coerceAtLeast(1f)
    val zoomX = log2(availableWidth / ((maxX - minX).coerceAtLeast(1e-9) * tilePixels))
    val zoomY = log2(availableHeight / ((maxY - minY).coerceAtLeast(1e-9) * tilePixels))
    return StreetCamera(WorldPoint(wrapWorld((minX + maxX) / 2), (minY + maxY) / 2),
        minOf(zoomX, zoomY).coerceIn(minZoom, streetZoom))
}

private fun visibleTiles(camera: StreetCamera, viewport: IntSize, tilePixels: Double): List<VisibleStreetTile> {
    val zoom = floor(camera.zoom).toInt()
    val count = 1 shl zoom
    val edge = worldPixels(camera.zoom, tilePixels) / count
    val centerX = camera.center.x * count
    val centerY = camera.center.y * count
    val firstColumn = floor(centerX - viewport.width / 2 / edge).toInt()
    val lastColumn = ceil(centerX + viewport.width / 2 / edge).toInt() - 1
    val firstRow = floor(centerY - viewport.height / 2 / edge).toInt().coerceAtLeast(0)
    val lastRow = (ceil(centerY + viewport.height / 2 / edge).toInt() - 1).coerceAtMost(count - 1)
    return buildList {
        for (row in firstRow..lastRow) {
            for (column in firstColumn..lastColumn) add(VisibleStreetTile(StreetTileKey(zoom, Math.floorMod(column, count), row), column))
        }
    }
}

private fun worldPixels(zoom: Double, tilePixels: Double) = tilePixels * 2.0.pow(zoom)
private fun wrapWorld(x: Double) = x - floor(x)
private fun deltaWorld(dx: Double) = wrapWorld(dx + .5) - .5

private fun project(latitude: Double, longitude: Double): WorldPoint {
    val phi = Math.toRadians(latitude.coerceIn(-mercatorLimit, mercatorLimit))
    val x = wrapWorld((longitude + 180) / 360)
    val y = ((1 - ln(tan(phi) + 1 / cos(phi)) / PI) / 2).coerceIn(0.0, 1.0)
    return WorldPoint(x, y)
}

private fun markerOffset(point: WorldPoint, camera: StreetCamera, viewport: IntSize, tilePixels: Double): Offset {
    val width = worldPixels(camera.zoom, tilePixels)
    return Offset(
        viewport.width / 2f + (deltaWorld(point.x - camera.center.x) * width).toFloat(),
        viewport.height / 2f + ((point.y - camera.center.y) * width).toFloat()
    )
}

private fun streetScale(camera: StreetCamera, tilePixels: Double, maxPixels: Float): StreetScale {
    val latitude = atan(sinh(PI * (1 - 2 * camera.center.y)))
    val metersPerPixel = earthCircumferenceMeters * cos(latitude) / worldPixels(camera.zoom, tilePixels)
    val maxMeters = maxPixels * metersPerPixel
    val base = 10.0.pow(floor(kotlin.math.log10(maxMeters)))
    val meters = when {
        base * 5 <= maxMeters -> base * 5
        base * 2 <= maxMeters -> base * 2
        else -> base
    }
    return StreetScale(meters, (meters / metersPerPixel).toFloat())
}

private fun markerStyle(role: Role): Pair<Color, String> = when (role) {
    Role.GM -> Color(0xFF77501E) to "GM"
    Role.HUMAN -> Color(0xFF375F40) to "人"
    Role.GHOST -> Color(0xFF693A81) to "鬼"
    Role.UNASSIGNED -> DarkLine to "员"
}
