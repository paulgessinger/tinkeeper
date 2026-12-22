package com.paulgessinger.tinkeeper

import android.content.res.AssetManager
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.Barcode
import com.paulgessinger.tinkeeper.api.BarcodeLookup
import com.paulgessinger.tinkeeper.api.EventRequest
import com.paulgessinger.tinkeeper.api.EventResult
import com.paulgessinger.tinkeeper.api.History
import com.paulgessinger.tinkeeper.api.InboxCreate
import com.paulgessinger.tinkeeper.api.InboxItem
import com.paulgessinger.tinkeeper.api.InboxResolve
import com.paulgessinger.tinkeeper.api.Location
import com.paulgessinger.tinkeeper.api.ParentCreate
import com.paulgessinger.tinkeeper.api.ParentDetail
import com.paulgessinger.tinkeeper.api.ParentMerge
import com.paulgessinger.tinkeeper.api.ParentRef
import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.api.ParentUpdate
import com.paulgessinger.tinkeeper.api.Product
import com.paulgessinger.tinkeeper.api.ProductCreate
import com.paulgessinger.tinkeeper.api.ProductUpdate
import com.paulgessinger.tinkeeper.api.Session
import com.paulgessinger.tinkeeper.api.Stock
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.api.TinkeeperJson
import com.paulgessinger.tinkeeper.api.User
import com.paulgessinger.tinkeeper.design.containsLoosely
import java.time.Instant
import java.util.UUID

/** Answers from `api/examples`, always the same, and stores nothing. */
class ExampleApi(private val assets: AssetManager) : TinkeeperApi {
    private inline fun <reified T> load(name: String): T =
        TinkeeperJson.decodeFromString(assets.open("$name.json").use { it.readBytes().decodeToString() })

    override suspend fun me(): User = load<Session>("session").user
    override suspend fun signOut() {}
    override suspend fun stock(): Stock = load("stock")
    override suspend fun createLocation(location: Location): Location = location

    override suspend fun parents(query: String): List<ParentSummary> =
        stock().parents.filter { it.name.containsLoosely(query) }

    override suspend fun parent(id: UUID): ParentDetail = load("parent")

    override suspend fun createParent(request: ParentCreate): ParentSummary = ParentSummary(
        id = request.id,
        name = request.name,
        count = 0,
        minimum = request.minimum,
        isLow = request.minimum != null,
        defaultLocationId = request.defaultLocationId,
        asksForExpiry = request.asksForExpiry,
        locationIds = emptyList(),
        packages = emptyList(),
    )

    override suspend fun updateParent(id: UUID, request: ParentUpdate): ParentSummary = parent(id).parent.copy(
        name = request.name,
        minimum = request.minimum,
        defaultLocationId = request.defaultLocationId,
        asksForExpiry = request.asksForExpiry,
    )

    override suspend fun mergeParent(id: UUID, request: ParentMerge): ParentSummary = parent(id).parent

    override suspend fun createProduct(request: ProductCreate): Product = Product(
        id = request.id,
        parent = ParentRef(request.parentId, "Example"),
        info = request.edits,
        displayName = request.edits.name ?: "Example",
        editedFields = emptyList(),
        barcodes = listOfNotNull(request.barcode),
        count = 0,
        lots = emptyList(),
    )

    override suspend fun updateProduct(id: UUID, request: ProductUpdate): Product = knownProduct()
    override suspend fun addBarcode(productId: UUID, barcode: Barcode): Product = knownProduct()

    /** Known, found or not found, for the codes in the example files. */
    override suspend fun lookUp(code: String): BarcodeLookup =
        listOf("lookup-known", "lookup-found").map { load<BarcodeLookup>(it) }.find { it.code == code }
            ?: BarcodeLookup(code, BarcodeLookup.Status.NOT_FOUND, itemsPerScan = 1)

    override suspend fun picture(path: String): ByteArray = throw ApiException.UnexpectedResponse(404)
    override suspend fun send(event: EventRequest): EventResult = load("event-result")
    override suspend fun history(before: UUID?): History = load("history")
    override suspend fun inbox(): List<InboxItem> = load("inbox")

    override suspend fun addToInbox(request: InboxCreate): InboxItem = InboxItem(
        id = request.id,
        code = request.code,
        scans = request.scans,
        locationId = request.locationId,
        expiresOn = request.expiresOn,
        userName = "Demo",
        createdAt = Instant.now(),
    )

    override suspend fun resolveInboxItem(id: UUID, request: InboxResolve): EventResult = load("event-result")
    override suspend fun discardInboxItem(id: UUID) {}

    private fun knownProduct(): Product = checkNotNull(load<BarcodeLookup>("lookup-known").product)
}
