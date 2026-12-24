package com.paulgessinger.tinkeeper.api

import java.time.Instant
import java.time.LocalDate
import java.util.UUID
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

// The API contract, see `api/openapi.json`. Names match the server's, which writes them in
// snake_case. Every type here is checked against `api/examples` in ContractTest.

typealias Id = @Serializable(UuidSerializer::class) UUID

/** A calendar day without a time or time zone, such as an expiry date. */
typealias Day = @Serializable(DaySerializer::class) LocalDate

typealias Moment = @Serializable(MomentSerializer::class) Instant

@Serializable
data class Size(val value: Double, val unit: Unit) {
    @Serializable
    enum class Unit {
        @SerialName("g") GRAM,
        @SerialName("ml") MILLILITRE,
    }
}

@Serializable(PackageShapeSerializer::class)
enum class PackageShape {
    TIN, CAN, JAR, BOTTLE, CARTON, BOX, BAG, POUCH, TUB, TUBE, SHAKER, TRAY, PUNNET, BAR, LOAF, WEDGE, NET, BLOCK,
    PACK, CONE, JUG, BUNCH, FRUIT, HEAD, CLAMSHELL, SAUSAGE, WINE, BEER, SODA, SODAGLASS, CRATE, MULTIPACK, PORTION,
    FOIL, BABYJAR, BUCKET, SACK, CUP, CANISTER, SQUEEZE, OILTIN, JUICEBOX, JERRYCAN, FLATTIN, FILMTRAY, SACHET,
    SPOUT, CONTAINER, ZIPBAG, WHEEL, PARCEL, ROLL, BUTTER, VACUUM, BAGINBOX, SIXPACK, SPARKLING, SPIRITS, SPRAY,
    DASHER, MILL, CLIPJAR, CAPSULES, SPAGHETTI, VEG, BULB, HERBPOT, BAGUETTE, BUN, POPSICLE, OTHER;

    /** As in the contract and in `packages.json`. */
    val key = name.lowercase()
}

/** A drawing and its colours, by their names in `packages.json`. */
@Serializable
data class PackageLook(val drawing: String, val palette: String)

@Serializable
enum class ProductField {
    @SerialName("name") NAME,
    @SerialName("brand") BRAND,
    @SerialName("size") SIZE,
    @SerialName("categories") CATEGORIES,
    @SerialName("shape") SHAPE,
    @SerialName("look") LOOK,
    @SerialName("picture") PICTURE,
}

@Serializable
data class ProductInfo(
    val name: String? = null,
    val brand: String? = null,
    val size: Size? = null,
    val categories: List<String>? = null,
    val shape: PackageShape? = null,
    /** Chosen by the user. Without it, the id of the product decides. */
    val look: PackageLook? = null,
    /** Path on the server. Loading it needs the session, see [TinkeeperApi.picture]. */
    val picture: String? = null,
)

@Serializable
data class Location(val id: Id, val name: String)

@Serializable
data class ParentRef(val id: Id, val name: String)

@Serializable
data class Package(val productId: Id, val shape: PackageShape, val count: Int, val look: PackageLook? = null)

/** How much should always be at home. */
@Serializable
data class Minimum(val value: Double, val unit: Unit) {
    @Serializable
    enum class Unit {
        @SerialName("items") ITEMS,
        @SerialName("g") GRAM,
        @SerialName("ml") MILLILITRE,
    }

    /** Whether a product of this size adds to it. */
    fun counts(size: Size?): Boolean = when (unit) {
        Unit.ITEMS -> true
        Unit.GRAM -> size?.unit == Size.Unit.GRAM
        Unit.MILLILITRE -> size?.unit == Size.Unit.MILLILITRE
    }
}

@Serializable
data class ParentSummary(
    val id: Id,
    val name: String,
    val count: Int,
    /** All its products, also those that are not at home now. */
    val productCount: Int = 0,
    val minimum: Minimum? = null,
    /** What counts towards the minimum, in its unit. */
    val held: Double? = null,
    /** Items at home that do not count, because no size of that kind is known. */
    val uncounted: Int = 0,
    val isLow: Boolean,
    val defaultLocationId: Id,
    val asksForExpiry: Boolean,
    val locationIds: List<Id>,
    val nextExpiry: Day? = null,
    val packages: List<Package>,
    /** What to draw for the part that is missing. */
    val missing: Package? = null,
)

@Serializable
data class ParentCreate(
    val id: Id,
    val name: String,
    val defaultLocationId: Id,
    val minimum: Minimum? = null,
    val asksForExpiry: Boolean = false,
)

@Serializable
data class ParentUpdate(
    val name: String,
    val defaultLocationId: Id,
    val minimum: Minimum?,
    val asksForExpiry: Boolean,
)

@Serializable
data class ParentMerge(val intoId: Id)

@Serializable
data class Lot(
    val id: Id,
    val productId: Id,
    val locationId: Id,
    val expiresOn: Day? = null,
    val count: Int,
)

@Serializable
data class Barcode(val code: String, val itemsPerScan: Int = 1)

@Serializable
data class Product(
    val id: Id,
    val parent: ParentRef,
    val info: ProductInfo,
    val displayName: String,
    val editedFields: List<ProductField>,
    /** What the product database says, without local edits. */
    val lookedUp: ProductInfo? = null,
    val barcodes: List<Barcode>,
    val count: Int,
    val lots: List<Lot>,
)

@Serializable
data class ProductCreate(
    val id: Id,
    val parentId: Id,
    val barcode: Barcode? = null,
    /** Only what the user typed or changed, not what was looked up. */
    val edits: ProductInfo = ProductInfo(),
)

@Serializable
data class ProductUpdate(
    val parentId: Id? = null,
    val edits: ProductInfo = ProductInfo(),
    /** Makes fields deliberately empty, whatever other sources say. */
    val clear: List<ProductField> = emptyList(),
    /** Removes the local edit of these fields. */
    val reset: List<ProductField> = emptyList(),
)

@Serializable
data class ParentDetail(val parent: ParentSummary, val products: List<Product>, val lastEvent: StockEvent? = null)

@Serializable
data class ExpiringLot(
    val lotId: Id,
    val productId: Id,
    val parent: ParentRef,
    val shape: PackageShape,
    val expiresOn: Day,
    val count: Int,
    val look: PackageLook? = null,
)

@Serializable
data class Stock(
    val parents: List<ParentSummary>,
    val useSoon: List<ExpiringLot>,
    val locations: List<Location>,
    val inboxCount: Int,
)

/** A change to send. Keep the same [id] when sending it again, so that it counts once. */
@Serializable
sealed interface EventRequest {
    val id: Id

    @Serializable
    @SerialName("add")
    data class Add(
        override val id: Id,
        val productId: Id,
        val locationId: Id,
        val expiresOn: Day?,
        val count: Int,
    ) : EventRequest

    @Serializable
    @SerialName("use")
    data class Use(override val id: Id, val lotId: Id, val count: Int) : EventRequest

    @Serializable
    @SerialName("discard")
    data class Discard(override val id: Id, val lotId: Id, val count: Int) : EventRequest

    @Serializable
    @SerialName("move")
    data class Move(override val id: Id, val lotId: Id, val locationId: Id, val count: Int) : EventRequest

    @Serializable
    @SerialName("set_expiry")
    data class SetExpiry(override val id: Id, val lotId: Id, val expiresOn: Day?, val count: Int) : EventRequest

    @Serializable
    @SerialName("correct")
    data class Correct(override val id: Id, val lotId: Id, val delta: Int) : EventRequest

    @Serializable
    @SerialName("undo")
    data class Undo(override val id: Id, val eventId: Id) : EventRequest
}

@Serializable
data class StockEvent(
    val id: Id,
    val type: Type,
    val productId: Id,
    val productName: String,
    val parent: ParentRef,
    val delta: Int,
    /** Only for a move and for undoing one. */
    val moved: Moved? = null,
    /** Only for a new expiry date and for undoing one. */
    val dated: Dated? = null,
    val userName: String,
    val createdAt: Moment,
    val undoes: Id? = null,
    val undoneBy: Id? = null,
) {
    @Serializable
    enum class Type {
        @SerialName("add") ADD,
        @SerialName("use") USE,
        @SerialName("discard") DISCARD,
        @SerialName("move") MOVE,
        @SerialName("set_expiry") SET_EXPIRY,
        @SerialName("correct") CORRECT,
        @SerialName("undo") UNDO,
    }

    /** [location] is the name of the place they are in now. */
    @Serializable
    data class Moved(val count: Int, val location: String)

    /** [expiresOn] is the date they have now. */
    @Serializable
    data class Dated(val count: Int, val expiresOn: Day? = null)

    val isUndone: Boolean get() = undoneBy != null
    val canBeUndone: Boolean get() = type != Type.UNDO && !isUndone
}

@Serializable
data class EventResult(
    val event: StockEvent,
    val replayed: Boolean,
    val lots: List<Lot>,
    val parent: ParentSummary,
)

@Serializable
data class History(val events: List<StockEvent>, val nextBefore: Id? = null)

@Serializable
data class BarcodeLookup(
    /** In the server's normal form. Use this one from here on. */
    val code: String,
    val status: Status,
    val itemsPerScan: Int,
    val product: Product? = null,
    val info: ProductInfo? = null,
    val suggestedParent: ParentRef? = null,
) {
    @Serializable
    enum class Status {
        @SerialName("known") KNOWN,
        @SerialName("found") FOUND,
        @SerialName("not_found") NOT_FOUND,
        @SerialName("shop_internal") SHOP_INTERNAL,
        @SerialName("unavailable") UNAVAILABLE,
    }
}

@Serializable
data class InboxItem(
    val id: Id,
    val code: String,
    val scans: Int,
    val locationId: Id? = null,
    val expiresOn: Day? = null,
    val info: ProductInfo? = null,
    val userName: String,
    val createdAt: Moment,
)

@Serializable
data class InboxCreate(
    val id: Id,
    val code: String,
    val scans: Int,
    val locationId: Id? = null,
    val expiresOn: Day? = null,
)

@Serializable
data class InboxResolve(val eventId: Id, val productId: Id, val locationId: Id, val expiresOn: Day? = null)

@Serializable
data class User(val id: Id, val name: String, val isAdmin: Boolean)

@Serializable
data class LoginExchange(val code: String, val codeVerifier: String)

@Serializable
data class Session(val token: String, val expiresAt: Moment, val user: User)

@Serializable
data class ErrorResponse(val error: Detail) {
    @Serializable
    data class Detail(val code: String, val message: String)
}
