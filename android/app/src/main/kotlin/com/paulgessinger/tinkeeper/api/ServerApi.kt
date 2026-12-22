package com.paulgessinger.tinkeeper.api

import java.io.IOException
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationException
import okhttp3.HttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.coroutines.executeAsync

class ServerApi(private val server: HttpUrl, private val token: String?) : TinkeeperApi {
    /** The one call that works without a session. */
    suspend fun exchange(request: LoginExchange): Session = call("POST", "session", body(request))

    override suspend fun me(): User = call("GET", "me")

    override suspend fun signOut() {
        perform("DELETE", url("session"))
    }

    override suspend fun stock(): Stock = call("GET", "stock")

    override suspend fun createLocation(location: Location): Location = call("POST", "locations", body(location))

    override suspend fun parents(query: String): List<ParentSummary> = call("GET", "parents", query = "query" to query)

    override suspend fun parent(id: UUID): ParentDetail = call("GET", "parents/$id")

    override suspend fun createParent(request: ParentCreate): ParentSummary = call("POST", "parents", body(request))

    override suspend fun updateParent(id: UUID, request: ParentUpdate): ParentSummary =
        call("PUT", "parents/$id", body(request))

    override suspend fun mergeParent(id: UUID, request: ParentMerge): ParentSummary =
        call("POST", "parents/$id/merge", body(request))

    override suspend fun createProduct(request: ProductCreate): Product = call("POST", "products", body(request))

    override suspend fun updateProduct(id: UUID, request: ProductUpdate): Product =
        call("PATCH", "products/$id", body(request))

    override suspend fun addBarcode(productId: UUID, barcode: Barcode): Product =
        call("POST", "products/$productId/barcodes", body(barcode))

    override suspend fun lookUp(code: String): BarcodeLookup = call("GET", "barcodes/$code")

    override suspend fun picture(path: String): ByteArray {
        // The path comes from the server, but the token must never go anywhere else.
        val url = if (path.startsWith("/api/v1/pictures/")) server.resolve(path) else null
        return perform("GET", url ?: throw ApiException.UnexpectedResponse(0))
    }

    override suspend fun send(event: EventRequest): EventResult = call("POST", "events", body(event))

    override suspend fun history(before: UUID?): History =
        call("GET", "events", query = before?.let { "before" to "$it" })

    override suspend fun inbox(): List<InboxItem> = call("GET", "inbox")

    override suspend fun addToInbox(request: InboxCreate): InboxItem = call("POST", "inbox", body(request))

    override suspend fun resolveInboxItem(id: UUID, request: InboxResolve): EventResult =
        call("POST", "inbox/$id/resolve", body(request))

    override suspend fun discardInboxItem(id: UUID) {
        perform("DELETE", url("inbox/$id"))
    }

    private fun url(path: String, query: Pair<String, String>? = null): HttpUrl =
        server.newBuilder()
            .addPathSegments("api/v1/$path")
            .apply { if (query != null) addQueryParameter(query.first, query.second) }
            .build()

    private inline fun <reified T> body(value: T): RequestBody =
        TinkeeperJson.encodeToString(value).toRequestBody(JSON)

    private suspend inline fun <reified T> call(
        method: String,
        path: String,
        body: RequestBody? = null,
        query: Pair<String, String>? = null,
    ): T {
        val answer = perform(method, url(path, query), body).decodeToString()
        return try {
            TinkeeperJson.decodeFromString(answer)
        } catch (error: SerializationException) {
            throw ApiException.UnexpectedResponse(200, error)
        }
    }

    private suspend fun perform(method: String, url: HttpUrl, body: RequestBody? = null): ByteArray {
        val request = Request.Builder().url(url).method(method, body)
            .apply { if (token != null) header("Authorization", "Bearer $token") }
            .build()
        val (status, data) = try {
            http.newCall(request).executeAsync().use { response ->
                withContext(Dispatchers.IO) { response.code to response.body.bytes() }
            }
        } catch (error: IOException) {
            throw ApiException.Unreachable(error)
        }
        if (status in 200..299) return data
        val error = try {
            TinkeeperJson.decodeFromString<ErrorResponse>(data.decodeToString()).error
        } catch (_: SerializationException) {
            throw ApiException.UnexpectedResponse(status)
        }
        if (error.code == "not_signed_in") throw ApiException.SignedOut()
        throw ApiException.Rejected(error.code, error.message)
    }

    private companion object {
        val JSON = "application/json".toMediaType()

        /** Stock has to be current, so nothing is cached. The API never redirects. */
        val http = OkHttpClient.Builder()
            .callTimeout(20, TimeUnit.SECONDS)
            .followRedirects(false)
            .build()
    }
}
