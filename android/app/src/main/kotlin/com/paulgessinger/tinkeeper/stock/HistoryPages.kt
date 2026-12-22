package com.paulgessinger.tinkeeper.stock

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.StockEvent
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.design.DateStyle
import com.paulgessinger.tinkeeper.design.day
import com.paulgessinger.tinkeeper.design.text
import java.time.LocalDate
import java.time.ZoneId
import java.util.UUID

/** The events loaded so far, newest first. */
class HistoryPages(private val api: TinkeeperApi, private val model: AppModel) {
    var events by mutableStateOf<List<StockEvent>>(emptyList())
        private set
    var next by mutableStateOf<UUID?>(null)
        private set
    var isLoaded by mutableStateOf(false)
        private set
    var problem by mutableStateOf<String?>(null)
        private set
    var moreProblem by mutableStateOf<String?>(null)
        private set
    private var latest = 0

    /** As far back as before, because older events may have been undone since. */
    suspend fun reload() {
        latest += 1
        val current = latest
        val count = events.size
        try {
            var page = api.history()
            val loaded = page.events.toMutableList()
            while (loaded.size < count) {
                page = api.history(before = page.nextBefore ?: break)
                loaded += page.events
            }
            if (current != latest) return
            events = loaded
            next = page.nextBefore
            isLoaded = true
            problem = null
            moreProblem = null
        } catch (error: ApiException) {
            val message = model.report(error)
            if (current == latest) problem = message
        }
    }

    suspend fun loadMore() {
        val before = next ?: return
        val current = latest
        moreProblem = null
        try {
            val page = api.history(before)
            if (current != latest || next != before) return
            events = events + page.events
            next = page.nextBefore
        } catch (error: ApiException) {
            val message = model.report(error)
            if (current == latest) moreProblem = message
        }
    }
}

data class HistoryDay(val day: LocalDate, val events: List<StockEvent>) {
    fun title(today: LocalDate = LocalDate.now()): String = when {
        day == today -> "Today"
        day == today.minusDays(1) -> "Yesterday"
        day.year == today.year -> day.text(DateStyle.WEEKDAY)
        else -> day.text(DateStyle.WEEKDAY_YEAR)
    }

    companion object {
        /** Keeps the order of the events, newest first. */
        fun of(events: List<StockEvent>, zone: ZoneId = ZoneId.systemDefault()): List<HistoryDay> =
            events.groupBy { it.createdAt.day(zone) }.map { (day, events) -> HistoryDay(day, events) }
    }
}
