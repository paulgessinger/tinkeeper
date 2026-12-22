package com.paulgessinger.tinkeeper.stock

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.EventRequest
import com.paulgessinger.tinkeeper.api.StockEvent
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.app.AppModel
import java.util.UUID
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

/** Sends stock changes one at a time and remembers the last one for the confirmation. */
class StockChanges(private val api: TinkeeperApi, private val model: AppModel, private val scope: CoroutineScope) {
    sealed interface Outcome {
        data object Done : Outcome

        /** It may have arrived. Send the same request again, with the same id. */
        data class Unsure(val message: String) : Outcome
        data class Refused(val message: String) : Outcome

        /** Signed out, or another change was still being sent. */
        data object Ignored : Outcome
    }

    data class Confirmation(
        val id: UUID,
        val text: String,
        /** Null after an undo, which cannot itself be undone. */
        val undoes: UUID?,
    )

    data class Problem(
        val message: String,
        /** Null if sending it again would not help. */
        val request: EventRequest?,
    )

    var isSending by mutableStateOf(false)
        private set
    var confirmation by mutableStateOf<Confirmation?>(null)
        private set

    /** Of a change made with [perform]. */
    var problem by mutableStateOf<Problem?>(null)
        private set

    /** For pages without their own place for errors. */
    fun perform(request: EventRequest) {
        problem = null
        scope.launch {
            when (val outcome = send(request)) {
                Outcome.Done, Outcome.Ignored -> {}
                is Outcome.Unsure -> problem = Problem(outcome.message, request)
                is Outcome.Refused -> problem = Problem(outcome.message, null)
            }
        }
    }

    /** Something could not even be tried. */
    fun fail(message: String) {
        problem = Problem(message, null)
    }

    fun use(lotId: UUID) = perform(EventRequest.Use(UUID.randomUUID(), lotId, count = 1))

    fun undo(eventId: UUID) = perform(EventRequest.Undo(UUID.randomUUID(), eventId))

    suspend fun send(request: EventRequest): Outcome {
        if (isSending) return Outcome.Ignored
        isSending = true
        try {
            val event = api.send(request).event
            val undoes = event.id.takeIf { event.type != StockEvent.Type.UNDO }
            confirmation = Confirmation(event.id, StockText.sentence(event), undoes)
            model.stockChanged()
            return Outcome.Done
        } catch (error: ApiException) {
            val message = model.report(error) ?: return Outcome.Ignored
            if (error !is ApiException.Rejected) return Outcome.Unsure(message)
            // What is on the screen is out of date, for example after `not_enough_stock`.
            model.stockChanged()
            return Outcome.Refused(message)
        } finally {
            isSending = false
        }
    }

    /** The user has seen the problem. A change that may have arrived is given up, so look at what is there. */
    fun closeProblem() {
        if (problem?.request != null) model.stockChanged()
        problem = null
    }

    fun closeConfirmation(shown: Confirmation) {
        if (confirmation == shown) confirmation = null
    }
}
