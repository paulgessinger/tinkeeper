package com.paulgessinger.tinkeeper.design

import com.paulgessinger.tinkeeper.api.Package
import com.paulgessinger.tinkeeper.api.PackageLook
import com.paulgessinger.tinkeeper.api.PackageShape
import com.paulgessinger.tinkeeper.api.ParentSummary
import java.util.UUID
import kotlin.math.max
import kotlin.math.min

/** The packages that fit side by side on one shelf, missing ones last. All sizes are in dp. */
class ShelfLine(
    parent: ParentSummary,
    width: Float,
    scale: Float = 1f,
    /** Drawings shrink down to this scale before items are left out. */
    smallest: Float = scale,
) {
    data class Item(
        val productId: UUID,
        val shape: PackageShape,
        val look: PackageLook? = null,
        val isMissing: Boolean = false,
    ) {
        val art = PackageArt.of(shape, look, productId)
    }

    val items: List<Item>

    /** Items at home that did not fit. */
    val hidden: Int
    val scale: Float

    init {
        val stock = parent.packages.filter { it.count > 0 }.map { item(it) to it.count }
        val missing = parent.missing?.count ?: 0
        val ghost = parent.missing?.let { item(it).copy(isMissing = true) }
            ?: Item(parent.id, PackageShape.OTHER, isMissing = true)

        // Every width includes the gap after it, so the line may be one gap longer.
        val stockWidth = stock.sumOf { (item, count) -> count * (item.art.width + GAP).toDouble() }.toFloat()
        val ghostWidth = ghost.art.width + GAP
        val fullWidth = stockWidth + missing * ghostWidth
        this.scale = min(scale, max(smallest, width / max(1f, fullWidth - GAP)))

        var room = width / this.scale + GAP
        if (fullWidth <= room + 0.01f) {
            items = stock.flatMap { (item, count) -> List(count) { item } } + List(missing) { ghost }
            hidden = 0
        } else {
            // One outline always stays, to show that something is missing.
            val reserved = if (missing > 0) ghostWidth else 0f
            if (stockWidth > room - reserved) room -= LABEL_WIDTH / this.scale
            room -= reserved
            val shown = mutableListOf<Item>()
            for (item in stock.asSequence().flatMap { (item, count) -> generateSequence { item }.take(count) }) {
                if (item.art.width + GAP > room) break
                shown += item
                room -= item.art.width + GAP
            }
            hidden = stock.sumOf { it.second } - shown.size
            val ghosts = if (missing > 0) 1 + (max(0f, room) / ghostWidth).toInt() else 0
            items = shown + List(min(missing, ghosts)) { ghost }
        }
    }

    /** Where the first [count] packages end, or null if they are not all drawn. */
    fun end(count: Int): Float? {
        if (count <= 0 || hidden > 0 || count > items.size) return null
        return (items.take(count).sumOf { (it.art.width + GAP).toDouble() }.toFloat() - GAP) * scale
    }

    companion object {
        const val GAP = 3f

        /** Room for "+123" next to the packages. */
        const val LABEL_WIDTH = 38f

        private fun item(it: Package) = Item(it.productId, it.shape, it.look)
    }
}
