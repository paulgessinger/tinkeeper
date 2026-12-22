package com.paulgessinger.tinkeeper.api

import java.util.UUID

/**
 * Everything the app asks of the server. [ServerApi] is the real one. In debug builds `ExampleApi` answers from the
 * example files, for work without a server.
 *
 * Every function throws [ApiException] if it fails.
 */
interface TinkeeperApi {
    suspend fun me(): User
    suspend fun signOut()

    suspend fun stock(): Stock
    suspend fun createLocation(location: Location): Location

    /** Includes parents without stock. An empty query returns all of them. */
    suspend fun parents(query: String): List<ParentSummary>
    suspend fun parent(id: UUID): ParentDetail
    suspend fun createParent(request: ParentCreate): ParentSummary
    suspend fun updateParent(id: UUID, request: ParentUpdate): ParentSummary

    /** Moves all products to another parent and removes this one. Returns the other one. */
    suspend fun mergeParent(id: UUID, request: ParentMerge): ParentSummary

    suspend fun createProduct(request: ProductCreate): Product
    suspend fun updateProduct(id: UUID, request: ProductUpdate): Product
    suspend fun addBarcode(productId: UUID, barcode: Barcode): Product

    suspend fun lookUp(code: String): BarcodeLookup
    suspend fun picture(path: String): ByteArray

    suspend fun send(event: EventRequest): EventResult
    suspend fun history(before: UUID? = null): History

    suspend fun inbox(): List<InboxItem>
    suspend fun addToInbox(request: InboxCreate): InboxItem
    suspend fun resolveInboxItem(id: UUID, request: InboxResolve): EventResult
    suspend fun discardInboxItem(id: UUID)
}

/** The message is for the user. */
sealed class ApiException(override val message: String, cause: Throwable? = null) : Exception(message, cause) {
    /** The server said no. [code] is one of the server's `ErrorCode` values. */
    class Rejected(val code: String, message: String) : ApiException(message)

    class SignedOut : ApiException("You are signed out.")

    /** Whether the request arrived is not known. Send it again with the same id. */
    class Unreachable(cause: Throwable? = null) : ApiException("The server cannot be reached.", cause)

    class UnexpectedResponse(status: Int, cause: Throwable? = null) :
        ApiException("The server gave an unexpected answer ($status).", cause)
}
