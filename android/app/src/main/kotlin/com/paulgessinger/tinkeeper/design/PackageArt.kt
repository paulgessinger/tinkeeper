package com.paulgessinger.tinkeeper.design

import android.util.LruCache
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Canvas
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Paint
import androidx.compose.ui.graphics.PaintingStyle
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.PathEffect
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.scale
import androidx.compose.ui.graphics.drawscope.translate
import androidx.compose.ui.graphics.vector.PathParser
import androidx.compose.ui.unit.dp
import com.paulgessinger.tinkeeper.api.PackageLook
import com.paulgessinger.tinkeeper.api.PackageShape
import java.util.UUID
import kotlin.math.ceil
import kotlin.math.min
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

/** The drawings of `brand/packages.json`. They are made from the SVGs, see "Package drawings" in `brand/README.md`. */
object Packages {
    @Serializable
    private class File(
        val metals: Map<String, Metal>,
        val palettes: Map<String, Map<String, String>>,
        val shapes: Map<String, Drawing>,
    )

    @Serializable
    private class Metal(val light: String, val dark: String)

    /** Sizes are in dp, at scale 1. */
    @Serializable
    class Drawing(
        val width: Float,
        val height: Float,
        /** Picked by the product's id, so their order matters. */
        val palettes: List<String>,
        /** From back to front. */
        val parts: List<Part>,
        private val missing: String,
    ) {
        val outline: Path by lazy { parse(missing) }
    }

    @Serializable
    class Part(
        private val path: String,
        /** A role, not a colour. */
        val color: String,
        val opacity: Float = 1f,
        /** The width of a line. A filled area has none. */
        val stroke: Float? = null,
        val round: Boolean = false,
    ) {
        val shape: Path by lazy { parse(path) }
    }

    private data class Look(val art: PackageArt, val pixels: Float, val isDark: Boolean)

    private lateinit var file: File

    /** A package has up to 40 parts, which is too much to draw again in every frame while scrolling. */
    private val images = object : LruCache<Look, ImageBitmap>(16 * 1024 * 1024) {
        override fun sizeOf(key: Look, value: ImageBitmap) = 4 * value.width * value.height
        override fun create(key: Look) = render(key)
    }

    /** Has to come before anything is drawn. */
    fun load(json: String) {
        file = Json.decodeFromString(json)
    }

    val names: Set<String> get() = file.shapes.keys

    fun drawing(name: String): Drawing = file.shapes.getValue(name)

    /** @param pixels Per unit of the drawing. */
    fun image(art: PackageArt, pixels: Float, isDark: Boolean): ImageBitmap = images[Look(art, pixels, isDark)]

    private fun render(look: Look): ImageBitmap {
        val drawing = look.art.drawing
        val image = ImageBitmap(ceil(drawing.width * look.pixels).toInt(), ceil(drawing.height * look.pixels).toInt())
        val canvas = Canvas(image)
        canvas.scale(look.pixels, look.pixels)
        for (part in drawing.parts) {
            val paint = Paint().apply {
                isAntiAlias = true
                color = color(part.color, look).copy(alpha = part.opacity)
                if (part.stroke != null) {
                    style = PaintingStyle.Stroke
                    strokeWidth = part.stroke
                    strokeCap = if (part.round) StrokeCap.Round else StrokeCap.Butt
                }
            }
            canvas.drawPath(part.shape, paint)
        }
        return image
    }

    private fun color(role: String, look: Look): Color = when (role) {
        "white" -> Color.White
        "black" -> Color.Black
        else -> {
            val metal = file.metals[role]
            val hex = when {
                metal == null -> file.palettes.getValue(look.art.palette).getValue(role)
                look.isDark -> metal.dark
                else -> metal.light
            }
            Color(0xFF000000 or hex.removePrefix("#").toLong(16))
        }
    }

    private fun parse(path: String): Path = PathParser().parsePathString(path).toPath()
}

/** What a package looks like. Its shape and product decide, unless the user chose a look. */
data class PackageArt(val name: String, val palette: String) {
    val drawing: Packages.Drawing get() = Packages.drawing(name)
    val width: Float get() = drawing.width
    val height: Float get() = drawing.height

    /** The scale at which it fills the space, but not larger than [limit]. */
    fun scale(width: Float, height: Float, limit: Float = 1.55f): Float =
        min(min(width / this.width, height / this.height), limit)

    companion object {
        fun of(shape: PackageShape, look: PackageLook?, productId: UUID): PackageArt {
            val names = if (shape == PackageShape.BOX) listOf("tall-box", "flat-box") else listOf(shape.key)
            // A newer server may know more colours.
            if (look != null && look.drawing in names && look.palette in Packages.drawing(look.drawing).palettes) {
                return PackageArt(look.drawing, look.palette)
            }
            val hash = stableHash(productId)
            // Spaghetti or fish fingers: without a look, the contract does not say which kind of box it is.
            val name = names[((hash shr 35) % names.size.toULong()).toInt()]
            val palettes = Packages.drawing(name).palettes
            return PackageArt(name, palettes[(hash % palettes.size.toULong()).toInt()])
        }

        /** FNV-1a, the same in both apps and on the web. */
        fun stableHash(id: UUID): ULong {
            var hash = 0xcbf29ce484222325uL
            for (half in listOf(id.mostSignificantBits, id.leastSignificantBits)) {
                for (shift in 56 downTo 0 step 8) {
                    hash = (hash xor (half ushr shift and 0xff).toULong()) * 0x100000001b3uL
                }
            }
            return hash
        }
    }
}

/** @param isMissing Draws only the dashed outline of a missing item. */
@Composable
fun PackageDrawing(art: PackageArt, modifier: Modifier = Modifier, scale: Float = 1f, isMissing: Boolean = false) {
    val colors = Theme.colors
    Spacer(
        modifier
            .size((art.width * scale).dp, (art.height * scale).dp)
            .drawBehind { drawPackage(art, scale, isMissing, colors) },
    )
}

/** With its bottom left corner in that corner of the drawing area, moved to the right by [x] dp. */
fun DrawScope.drawPackage(art: PackageArt, scale: Float, isMissing: Boolean, colors: ShelfColors, x: Float = 0f) {
    val pixels = scale * density
    translate(left = x * density, top = size.height - art.height * pixels) {
        if (isMissing) {
            scale(pixels, pivot = Offset.Zero) { drawPath(art.drawing.outline, colors.ghost, style = missingLine) }
        } else {
            drawImage(Packages.image(art, pixels, colors.isDark))
        }
    }
}

private val missingLine = Stroke(width = 1.5f, pathEffect = PathEffect.dashPathEffect(floatArrayOf(2.6f, 2.2f)))
