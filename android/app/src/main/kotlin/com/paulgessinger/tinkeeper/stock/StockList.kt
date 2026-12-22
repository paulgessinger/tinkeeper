package com.paulgessinger.tinkeeper.stock

import com.paulgessinger.tinkeeper.api.Location
import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.api.Stock
import com.paulgessinger.tinkeeper.design.appLocale
import java.text.Collator
import java.util.UUID

/** Which parent products Home shows, and in what order. */
object StockList {
    sealed interface Filter {
        data object All : Filter
        data object Low : Filter
        data class At(val locationId: UUID) : Filter
    }

    enum class Order(val title: String) { NAME("Name"), EXPIRY("Expiry date") }

    /** Parents with neither stock nor a minimum are only found by searching. */
    fun parents(stock: Stock, filter: Filter, order: Order): List<ParentSummary> {
        val shown = stock.parents.filter { parent ->
            when (filter) {
                Filter.All -> parent.count > 0 || parent.minimum != null
                Filter.Low -> parent.isLow
                is Filter.At -> filter.locationId in locationIds(parent)
            }
        }
        return sorted(shown, order)
    }

    /** By name, what is running low comes first, as in the mockups. By date, no date comes last. */
    fun sorted(parents: List<ParentSummary>, order: Order): List<ParentSummary> {
        val names = Collator.getInstance(appLocale)
        val first: Comparator<ParentSummary> = when (order) {
            Order.NAME -> compareByDescending { it.isLow }
            Order.EXPIRY -> compareBy(nullsLast()) { it.nextExpiry }
        }
        return parents.sortedWith(first.thenBy(names) { it.name })
    }

    fun lowCount(stock: Stock): Int = stock.parents.count { it.isLow }

    /** Locations in use, in the server's order. */
    fun locations(stock: Stock): List<Location> {
        val used = stock.parents.filter { it.count > 0 || it.minimum != null }.flatMap(::locationIds).toSet()
        return stock.locations.filter { it.id in used }
    }

    /** Falls back to all when a refresh has taken away the reason for the filter. */
    fun valid(filter: Filter, stock: Stock): Filter {
        val isValid = when (filter) {
            Filter.All -> true
            Filter.Low -> lowCount(stock) > 0
            is Filter.At -> locations(stock).any { it.id == filter.locationId }
        }
        return if (isValid) filter else Filter.All
    }

    /** Something that has run out is looked for where it belongs. */
    fun locationIds(parent: ParentSummary): List<UUID> = parent.locationIds.ifEmpty { listOf(parent.defaultLocationId) }
}
