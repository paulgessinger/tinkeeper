package com.paulgessinger.tinkeeper.stock

import com.paulgessinger.tinkeeper.api.ExpiringLot
import com.paulgessinger.tinkeeper.api.Location
import com.paulgessinger.tinkeeper.api.Minimum
import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.api.Product
import com.paulgessinger.tinkeeper.api.Size
import com.paulgessinger.tinkeeper.api.StockEvent
import com.paulgessinger.tinkeeper.design.DateStyle
import com.paulgessinger.tinkeeper.design.text
import java.time.LocalDate
import java.util.UUID
import kotlin.math.abs

/** How stock is put into words, on screen and for TalkBack. */
object StockText {
    fun size(size: Size): String {
        val isLarge = size.value >= 1000
        val unit = when (size.unit) {
            Size.Unit.GRAM -> if (isLarge) "kg" else "g"
            Size.Unit.MILLILITRE -> if (isLarge) "l" else "ml"
        }
        return "${(if (isLarge) size.value / 1000 else size.value).text(maxDecimals = 2)} $unit"
    }

    /** "4" for items, "2.5 kg" for an amount. */
    fun minimum(minimum: Minimum): String = when (minimum.unit) {
        Minimum.Unit.ITEMS -> minimum.value.text(maxDecimals = 0, isGrouped = false)
        Minimum.Unit.GRAM -> size(Size(minimum.value, Size.Unit.GRAM))
        Minimum.Unit.MILLILITRE -> size(Size(minimum.value, Size.Unit.MILLILITRE))
    }

    /** "Mutti Peeled tomatoes" */
    fun name(product: Product): String {
        val brand = product.info.brand
        val isNamed = brand.isNullOrEmpty() || product.displayName.startsWith(brand, ignoreCase = true)
        return if (isNamed) product.displayName else "$brand ${product.displayName}"
    }

    fun names(ids: List<UUID>, locations: List<Location>): List<String> =
        ids.mapNotNull { id -> locations.find { it.id == id }?.name }

    /** "2 products". Null for one, which is the usual case and looks like the parent product itself. */
    fun productCount(parent: ParentSummary): String? =
        if (parent.productCount > 1) "${parent.productCount} products" else null

    /** "7 at home, 2 products" */
    fun atHome(parent: ParentSummary): String =
        listOfNotNull("${parent.count} at home", productCount(parent)).joinToString()

    /** "Parent product of 2 products" */
    fun parentLabel(products: List<Product>): String = when (products.size) {
        0 -> "Parent product"
        1 -> "Parent product of “${name(products[0])}”"
        else -> "Parent product of ${products.size} products"
    }

    /** "Canned tomatoes, 7, Pantry and Cellar, 2 products" */
    fun label(parent: ParentSummary, locations: List<Location>): String = buildList {
        add(parent.name)
        add(if (parent.count == 0) "none" else "${parent.count}")
        val places = names(parent.locationIds, locations)
        if (places.size > 1) {
            add("${places.dropLast(1).joinToString()} and ${places.last()}")
        } else {
            addAll(places)
        }
        productCount(parent)?.let { add(it) }
        if (parent.isLow && parent.minimum != null) add("low, keep ${minimum(parent.minimum)}")
    }.joinToString()

    fun label(lot: ExpiringLot, today: LocalDate = LocalDate.now()): String {
        val state = if (lot.expiresOn < today) "expired on" else "use by"
        return "${lot.parent.name}, ${lot.count}, $state ${lot.expiresOn.text(DateStyle.WEEKDAY_LONG)}"
    }

    /** Why a minimum by weight or volume may look lower than it should. */
    fun uncounted(parent: ParentSummary): String? {
        val minimum = parent.minimum ?: return null
        if (parent.uncounted == 0) return null
        val items = if (parent.uncounted == 1) "1 item does" else "${parent.uncounted} items do"
        val kind = if (minimum.unit == Minimum.Unit.GRAM) "weight" else "volume"
        return "$items not count towards the minimum, because the $kind is not known. Tap a product to add its size."
    }

    /** Everything at home together, if the size of each item is known and they are of one kind. */
    fun totalSize(products: List<Product>): Size? {
        val stock = products.filter { it.count > 0 }
        val unit = stock.firstOrNull()?.info?.size?.unit ?: return null
        if (stock.any { it.info.size?.unit != unit }) return null
        return Size(stock.sumOf { it.count * (it.info.size?.value ?: 0.0) }, unit)
    }

    /** "Used 1 Cirio Chopped tomatoes" */
    fun sentence(event: StockEvent): String {
        val count = abs(event.delta)
        val name = event.productName
        val moved = event.moved
        val dated = event.dated
        return when (event.type) {
            StockEvent.Type.ADD -> "Put in $count $name"
            StockEvent.Type.USE -> "Used $count $name"
            StockEvent.Type.DISCARD -> "Discarded $count $name"
            StockEvent.Type.MOVE ->
                if (moved != null) "Moved ${moved.count} $name to ${moved.location}" else "Moved $name"
            StockEvent.Type.SET_EXPIRY ->
                if (dated != null) sentence(dated, name) else "Changed the date of $name"
            StockEvent.Type.CORRECT -> "Corrected $name by ${signed(event.delta)}"
            StockEvent.Type.UNDO -> when {
                event.delta != 0 -> "Undid a change: ${signed(event.delta)} $name"
                moved != null -> "Moved ${moved.count} $name back to ${moved.location}"
                dated != null -> sentence(dated, name, isUndo = true)
                else -> "Undid a change to $name"
            }
        }
    }

    private fun sentence(dated: StockEvent.Dated, name: String, isUndo: Boolean = false): String {
        val date = dated.expiresOn ?: return "Removed the date of ${dated.count} $name" + if (isUndo) " again" else ""
        val to = if (isUndo) "back to" else "to"
        return "Set the date of ${dated.count} $name $to ${date.text(DateStyle.DAY)}"
    }

    private fun signed(delta: Int): String = if (delta < 0) "−${-delta}" else "+$delta"
}
