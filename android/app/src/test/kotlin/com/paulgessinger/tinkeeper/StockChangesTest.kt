package com.paulgessinger.tinkeeper

import com.paulgessinger.tinkeeper.api.EventRequest
import com.paulgessinger.tinkeeper.api.ServerApi
import com.paulgessinger.tinkeeper.api.TinkeeperJson
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.stock.StockChanges
import java.util.UUID
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.job
import kotlinx.coroutines.runBlocking
import mockwebserver3.MockResponse
import mockwebserver3.MockWebServer
import mockwebserver3.SocketEffect
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Before
import org.junit.Test

class StockChangesTest {
    private val server = MockWebServer()
    private val model = AppModel(emptyStore())
    private val use = EventRequest.Use(UUID.randomUUID(), UUID.randomUUID(), count = 1)

    private val accepted = MockResponse(body = Examples.text("event-result"))
    private val offline = MockResponse.Builder().onResponseStart(SocketEffect.CloseSocket()).build()

    private fun rejected(code: String) =
        MockResponse(code = 409, body = """{"error": {"code": "$code", "message": "No"}}""")

    @Before
    fun setUp() = server.start()

    @After
    fun tearDown() = server.close()

    private fun run(vararg answers: MockResponse, test: suspend (StockChanges, suspend () -> Unit) -> Unit) =
        runBlocking {
            answers.forEach(server::enqueue)
            val api = ServerApi(server.url("/"), token = "t")
            model.signedIn(api)
            val scope = this
            test(StockChanges(api, model, scope)) { scope.coroutineContext.job.children.toList().joinAll() }
        }

    @Test
    fun confirmsWithUndo() = run(accepted) { changes, _ ->
        assertEquals(StockChanges.Outcome.Done, changes.send(use))
        assertEquals("Put in 1 Monini Classico", changes.confirmation?.text)
        assertNotNull(changes.confirmation?.undoes)
        assertEquals(1, model.stockRevision)

        val request = server.takeRequest()
        assertEquals("POST /api/v1/events", "${request.method} ${request.url.encodedPath}")
        assertEquals("Bearer t", request.headers["Authorization"])
    }

    @Test
    fun tryingAgainKeepsTheId() = run(offline, accepted) { changes, finish ->
        changes.perform(use)
        finish()
        assertEquals(use, changes.problem?.request)
        assertEquals(0, model.stockRevision)
        changes.perform(changes.problem!!.request!!)
        finish()
        assertNull(changes.problem)
        assertNotNull(changes.confirmation)
        repeat(2) {
            assertEquals(use, TinkeeperJson.decodeFromString<EventRequest>(server.takeRequest().body!!.utf8()))
        }
    }

    @Test
    fun givingUpLoadsAgain() = run(offline) { changes, finish ->
        changes.perform(use)
        finish()
        changes.closeProblem()
        assertNull(changes.problem)
        assertEquals(1, model.stockRevision)
    }

    @Test
    fun notEnoughStockLoadsAgain() = run(rejected("not_enough_stock")) { changes, _ ->
        assertEquals(StockChanges.Outcome.Refused("No"), changes.send(use))
        assertNull(changes.confirmation)
        assertEquals(1, model.stockRevision)
    }

    @Test
    fun endedSessionReturnsToSignIn() = run(rejected("not_signed_in")) { changes, _ ->
        assertEquals(StockChanges.Outcome.Ignored, changes.send(use))
        assertNull(model.api)
        assertNotNull(model.signInNotice)
    }
}
