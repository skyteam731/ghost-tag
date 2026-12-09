package com.ghosttag.client

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.Typography
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

internal val CanvasWhite = Color(0xFFF6F5EF)
internal val Paper = Color(0xFFFFFFFF)
internal val Ink = Color(0xFF17251D)
internal val QuietInk = Color(0xFF49584D)
internal val Line = Color(0xFFD4DBD0)
internal val DarkLine = Color(0xFF425349)
internal val Lime = Color(0xFFD6F967)
internal val LimePaper = Color(0xFFE6EDCD)
internal val GhostPaper = Color(0xFFECE3FB)
internal val GhostInk = Color(0xFF392654)
internal val ErrorPaper = Color(0xFFFFE9E2)
internal val ErrorInk = Color(0xFF812A1D)
internal val BoardMuted = Color(0xFFCEDBCC)
internal val CardShape = RoundedCornerShape(22.dp)
internal val ButtonShape = RoundedCornerShape(14.dp)

private val GameColors = lightColorScheme(
    primary = Ink,
    onPrimary = Paper,
    primaryContainer = Lime,
    onPrimaryContainer = Ink,
    secondary = GhostInk,
    secondaryContainer = GhostPaper,
    onSecondaryContainer = GhostInk,
    error = ErrorInk,
    onError = Paper,
    errorContainer = ErrorPaper,
    onErrorContainer = ErrorInk,
    background = CanvasWhite,
    onBackground = Ink,
    surface = Paper,
    onSurface = Ink,
    surfaceVariant = LimePaper,
    onSurfaceVariant = QuietInk,
    outline = Color(0xFF738476),
    outlineVariant = Line
)

private val GameTypography = Typography(
    headlineLarge = TextStyle(fontSize = 34.sp, lineHeight = 44.sp, fontWeight = FontWeight.Bold),
    headlineMedium = TextStyle(fontSize = 27.sp, lineHeight = 37.sp, fontWeight = FontWeight.Bold),
    titleLarge = TextStyle(fontSize = 22.sp, lineHeight = 31.sp, fontWeight = FontWeight.Bold),
    titleMedium = TextStyle(fontSize = 18.sp, lineHeight = 27.sp, fontWeight = FontWeight.Bold),
    bodyLarge = TextStyle(fontSize = 16.sp, lineHeight = 24.sp),
    bodyMedium = TextStyle(fontSize = 14.sp, lineHeight = 22.sp),
    labelLarge = TextStyle(fontSize = 15.sp, lineHeight = 23.sp, fontWeight = FontWeight.Bold),
    labelMedium = TextStyle(fontSize = 13.sp, lineHeight = 20.sp, fontWeight = FontWeight.SemiBold)
)

@Composable
internal fun PlayerTheme(content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = GameColors, typography = GameTypography, content = content)
}

@Composable
internal fun GameCard(content: @Composable ColumnScope.() -> Unit) {
    Surface(modifier = Modifier.fillMaxWidth(), shape = CardShape, color = Paper, border = BorderStroke(1.dp, Line)) {
        Column(Modifier.fillMaxWidth().padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp), content = content)
    }
}

@Composable
internal fun PrimaryAction(
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    busy: Boolean = false,
    inverse: Boolean = false
) {
    Button(
        onClick = onClick,
        modifier = modifier.heightIn(min = 52.dp),
        enabled = enabled && !busy,
        shape = ButtonShape,
        colors = ButtonDefaults.buttonColors(
            containerColor = if (inverse) Lime else Ink,
            contentColor = if (inverse) Ink else Paper,
            disabledContainerColor = if (busy) LimePaper else Line,
            disabledContentColor = QuietInk
        )
    ) {
        if (busy) {
            CircularProgressIndicator(modifier = Modifier.size(16.dp), color = QuietInk, strokeWidth = 2.dp)
            Spacer(Modifier.size(10.dp))
        }
        Text(label, style = MaterialTheme.typography.labelLarge)
    }
}

@Composable
internal fun SecondaryAction(label: String, onClick: () -> Unit, modifier: Modifier = Modifier, enabled: Boolean = true) {
    OutlinedButton(onClick = onClick, modifier = modifier.heightIn(min = 50.dp),
        enabled = enabled, shape = ButtonShape, border = BorderStroke(1.dp, Line)) {
        Text(label, style = MaterialTheme.typography.labelLarge)
    }
}

@Composable
internal fun Tag(text: String, background: Color = LimePaper, foreground: Color = Ink) {
    Surface(color = background, contentColor = foreground, shape = RoundedCornerShape(50)) {
        Text(text, modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
            style = MaterialTheme.typography.labelMedium)
    }
}

@Composable
internal fun Feedback(message: String?, error: Boolean, modifier: Modifier = Modifier) {
    if (message == null) return
    Surface(modifier = modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite },
        shape = ButtonShape, color = if (error) ErrorPaper else LimePaper,
        contentColor = if (error) ErrorInk else Ink) {
        Text(message, Modifier.padding(horizontal = 14.dp, vertical = 11.dp), style = MaterialTheme.typography.bodyMedium)
    }
}

@Composable
internal fun CenteredProgress(message: String) {
    Box(Modifier.fillMaxWidth().padding(vertical = 32.dp), contentAlignment = Alignment.Center) {
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
            CircularProgressIndicator(Modifier.size(21.dp), strokeWidth = 2.dp)
            Text(message, style = MaterialTheme.typography.bodyLarge)
        }
    }
}

@Composable
internal fun ChaseMark(modifier: Modifier = Modifier, stroke: Color = Lime) {
    Canvas(modifier) {
        val d = size.minDimension
        fun at(x: Float, y: Float) = Offset(size.width * x, size.height * y)
        val outside = Path().apply {
            moveTo(at(.10f, .67f).x, at(.10f, .67f).y)
            cubicTo(at(.32f, .69f).x, at(.32f, .69f).y, at(.26f, .23f).x, at(.26f, .23f).y, at(.54f, .19f).x, at(.54f, .19f).y)
            cubicTo(at(.75f, .14f).x, at(.75f, .14f).y, at(.89f, .32f).x, at(.89f, .32f).y, at(.86f, .54f).x, at(.86f, .54f).y)
            lineTo(at(.83f, .79f).x, at(.83f, .79f).y)
            lineTo(at(.70f, .67f).x, at(.70f, .67f).y)
            lineTo(at(.56f, .77f).x, at(.56f, .77f).y)
            lineTo(at(.45f, .66f).x, at(.45f, .66f).y)
            cubicTo(at(.30f, .81f).x, at(.30f, .81f).y, at(.18f, .80f).x, at(.18f, .80f).y, at(.10f, .67f).x, at(.10f, .67f).y)
            close()
        }
        drawPath(outside, stroke)
        drawLine(Ink, at(.53f, .41f), at(.52f, .47f), d * .054f, StrokeCap.Round)
        drawLine(Ink, at(.69f, .42f), at(.68f, .48f), d * .054f, StrokeCap.Round)
        drawLine(stroke, at(.06f, .45f), at(.20f, .45f), d * .031f, StrokeCap.Round)
        drawLine(stroke, at(.03f, .53f), at(.14f, .53f), d * .026f, StrokeCap.Round)
    }
}
