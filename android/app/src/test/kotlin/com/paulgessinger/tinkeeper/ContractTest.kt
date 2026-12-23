package com.paulgessinger.tinkeeper

import com.paulgessinger.tinkeeper.api.BarcodeLookup
import com.paulgessinger.tinkeeper.api.ErrorResponse
import com.paulgessinger.tinkeeper.api.EventRequest
import com.paulgessinger.tinkeeper.api.EventResult
import com.paulgessinger.tinkeeper.api.History
import com.paulgessinger.tinkeeper.api.InboxItem
import com.paulgessinger.tinkeeper.api.PackageShape
import com.paulgessinger.tinkeeper.api.ParentDetail
import com.paulgessinger.tinkeeper.api.ParentMerge
import com.paulgessinger.tinkeeper.api.ParentUpdate
import com.paulgessinger.tinkeeper.api.ProductCreate
import com.paulgessinger.tinkeeper.api.ProductUpdate
import com.paulgessinger.tinkeeper.api.Session
import com.paulgessinger.tinkeeper.api.Stock
import com.paulgessinger.tinkeeper.api.TinkeeperJson
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.doubleOrNull
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** The examples are checked against the server's models too, so all sides agree on them. */
class ContractTest {
    @Test
    fun responses() {
        roundTrip<Stock>("stock")
        roundTrip<ParentDetail>("parent")
        roundTrip<History>("history")
        roundTrip<List<InboxItem>>("inbox")
        roundTrip<BarcodeLookup>("lookup-known")
        roundTrip<BarcodeLookup>("lookup-found")
        roundTrip<BarcodeLookup>("lookup-not-found")
        roundTrip<EventResult>("event-result")
        roundTrip<Session>("session")
        roundTrip<ErrorResponse>("error")
    }

    @Test
    fun requests() {
        roundTrip<ProductCreate>("request-product")
        roundTrip<ProductUpdate>("request-product-update")
        roundTrip<ParentUpdate>("request-parent-update")
        roundTrip<ParentMerge>("request-merge")
        assertTrue(roundTrip<EventRequest>("request-add") is EventRequest.Add)
        assertTrue(roundTrip<EventRequest>("request-use") is EventRequest.Use)
        assertTrue(roundTrip<EventRequest>("request-move") is EventRequest.Move)
        assertTrue(roundTrip<EventRequest>("request-set-expiry") is EventRequest.SetExpiry)
        assertTrue(roundTrip<EventRequest>("request-correct") is EventRequest.Correct)
        assertTrue(roundTrip<EventRequest>("request-undo") is EventRequest.Undo)
    }

    @Test
    fun unknownShapesAreOther() {
        assertEquals(PackageShape.OTHER, TinkeeperJson.decodeFromString<PackageShape>("\"zeppelin\""))
    }

    /** Decoding ignores unknown fields, so encode again to notice any the app has missed. */
    private inline fun <reified T> roundTrip(name: String): T {
        val value = Examples.load<T>(name)
        val ours = TinkeeperJson.parseToJsonElement(TinkeeperJson.encodeToString(value))
        assertEquals(name, normalised(TinkeeperJson.parseToJsonElement(Examples.text(name))), normalised(ours))
        return value
    }

    /** Without nulls, which the examples may leave out, and with 2 the same as 2.0. */
    private fun normalised(value: JsonElement): JsonElement = when (value) {
        is JsonObject -> JsonObject(value.filterValues { it != JsonNull }.mapValues { normalised(it.value) })
        is JsonArray -> JsonArray(value.map(::normalised))
        is JsonPrimitive -> value.doubleOrNull?.takeIf { !value.isString }?.let(::JsonPrimitive) ?: value
    }
}
