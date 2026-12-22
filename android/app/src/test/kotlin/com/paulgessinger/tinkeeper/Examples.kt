package com.paulgessinger.tinkeeper

import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.api.Package
import com.paulgessinger.tinkeeper.api.PackageShape
import com.paulgessinger.tinkeeper.api.ParentRef
import com.paulgessinger.tinkeeper.api.StockEvent
import com.paulgessinger.tinkeeper.api.TinkeeperJson
import com.paulgessinger.tinkeeper.api.Minimum
import com.paulgessinger.tinkeeper.design.Packages
import java.io.File
import java.time.Instant
import java.time.LocalDate
import java.util.UUID
import kotlin.math.max

/** The files of `api/examples`. */
object Examples {
    fun text(name: String): String = File("../../api/examples/$name.json").readText()

    inline fun <reified T> load(name: String): T = TinkeeperJson.decodeFromString(text(name))
}

/** Tests need it wherever sizes or colours of packages matter. */
fun loadPackages() = Packages.load(File("../../brand/packages.json").readText())

fun parent(
    name: String,
    count: Int = 1,
    minimum: Int? = null,
    locations: List<UUID> = emptyList(),
    home: UUID = UUID.randomUUID(),
    expiry: String? = null,
    packages: List<Package> = emptyList(),
): ParentSummary {
    val missing = max(0, (minimum ?: 0) - count)
    val last = packages.lastOrNull()
    return ParentSummary(
        id = UUID.randomUUID(),
        name = name,
        count = count,
        minimum = minimum?.let { Minimum(it.toDouble(), Minimum.Unit.ITEMS) },
        held = minimum?.let { count.toDouble() },
        isLow = missing > 0,
        defaultLocationId = home,
        asksForExpiry = false,
        locationIds = locations,
        nextExpiry = expiry?.let(LocalDate::parse),
        packages = packages,
        missing = if (missing == 0) {
            null
        } else {
            Package(last?.productId ?: UUID.randomUUID(), last?.shape ?: PackageShape.OTHER, missing)
        },
    )
}

fun event(
    type: StockEvent.Type,
    delta: Int,
    at: Instant = Instant.now(),
    undoneBy: UUID? = null,
    moved: StockEvent.Moved? = null,
) = StockEvent(
    id = UUID.randomUUID(),
    type = type,
    productId = UUID.randomUUID(),
    productName = "Jam",
    parent = ParentRef(UUID.randomUUID(), "Jam"),
    delta = delta,
    moved = moved,
    userName = "Demo",
    createdAt = at,
    undoneBy = undoneBy,
)
