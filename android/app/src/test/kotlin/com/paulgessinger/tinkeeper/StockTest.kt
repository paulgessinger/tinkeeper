package com.paulgessinger.tinkeeper

import com.paulgessinger.tinkeeper.api.Location
import com.paulgessinger.tinkeeper.api.Minimum
import com.paulgessinger.tinkeeper.api.ParentDetail
import com.paulgessinger.tinkeeper.api.Product
import com.paulgessinger.tinkeeper.api.ProductField
import com.paulgessinger.tinkeeper.api.ProductInfo
import com.paulgessinger.tinkeeper.api.ProductUpdate
import com.paulgessinger.tinkeeper.api.Size
import com.paulgessinger.tinkeeper.api.Stock
import com.paulgessinger.tinkeeper.api.StockEvent
import com.paulgessinger.tinkeeper.design.AmountText
import com.paulgessinger.tinkeeper.stock.AmountUnit
import com.paulgessinger.tinkeeper.stock.HistoryDay
import com.paulgessinger.tinkeeper.stock.LotChoice
import com.paulgessinger.tinkeeper.stock.MinimumDraft
import com.paulgessinger.tinkeeper.stock.ProductDraft
import com.paulgessinger.tinkeeper.stock.StockList
import com.paulgessinger.tinkeeper.stock.StockText
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private fun products(): List<Product> = Examples.load<ParentDetail>("parent").products

class StockListTest {
    private val pantry = Location(UUID.randomUUID(), "Pantry")
    private val cellar = Location(UUID.randomUUID(), "Cellar")
    private val fridge = Location(UUID.randomUUID(), "Fridge")

    private val stock = Stock(
        parents = listOf(
            parent("Rice", locations = listOf(pantry.id), expiry = "2027-03-01"),
            parent("Apple juice", locations = listOf(cellar.id)),
            parent("Oil", count = 0, minimum = 2, home = pantry.id),
            parent("Forgotten", count = 0),
            parent("Eggs", locations = listOf(pantry.id, cellar.id), expiry = "2027-01-01"),
        ),
        useSoon = emptyList(),
        locations = listOf(cellar, fridge, pantry),
        inboxCount = 0,
    )

    private fun names(filter: StockList.Filter, order: StockList.Order = StockList.Order.NAME) =
        StockList.parents(stock, filter, order).map { it.name }

    @Test
    fun filters() {
        assertEquals(listOf("Oil", "Apple juice", "Eggs", "Rice"), names(StockList.Filter.All))
        assertEquals(listOf("Oil"), names(StockList.Filter.Low))
        assertEquals(listOf("Apple juice", "Eggs"), names(StockList.Filter.At(cellar.id)))
        assertEquals(listOf("Oil", "Eggs", "Rice"), names(StockList.Filter.At(pantry.id)))
    }

    @Test
    fun expiryOrderPutsMissingDatesLast() {
        assertEquals(
            listOf("Eggs", "Rice", "Apple juice", "Oil"),
            names(StockList.Filter.All, StockList.Order.EXPIRY),
        )
    }

    @Test
    fun onlyLocationsInUse() {
        assertEquals(listOf(cellar, pantry), StockList.locations(stock))
    }

    @Test
    fun filterEndsWithItsReason() {
        assertEquals(StockList.Filter.All, StockList.valid(StockList.Filter.At(fridge.id), stock))
        assertEquals(StockList.Filter.At(cellar.id), StockList.valid(StockList.Filter.At(cellar.id), stock))
        val full = stock.copy(parents = stock.parents.filter { !it.isLow })
        assertEquals(StockList.Filter.All, StockList.valid(StockList.Filter.Low, full))
    }
}

class StockTextTest {
    @Test
    fun rowLabel() {
        val stock = Examples.load<Stock>("stock")
        val labels = stock.parents.map { StockText.label(it, stock.locations) }
        assertTrue("$labels", "Canned tomatoes, 7, Pantry and Cellar, 2 products" in labels)
        assertTrue("$labels", "Olive oil, 1, Pantry, low, keep 2" in labels)
    }

    @Test
    fun minimums() {
        assertEquals("4", StockText.minimum(Minimum(4.0, Minimum.Unit.ITEMS)))
        assertEquals("2 kg", StockText.minimum(Minimum(2000.0, Minimum.Unit.GRAM)))
        assertEquals("500 ml", StockText.minimum(Minimum(500.0, Minimum.Unit.MILLILITRE)))
    }

    @Test
    fun moves() {
        val moved = StockEvent.Moved(count = 2, location = "Cellar")
        assertEquals("Moved 2 Jam to Cellar", StockText.sentence(event(StockEvent.Type.MOVE, 0, moved = moved)))
        assertEquals("Moved 2 Jam back to Cellar", StockText.sentence(event(StockEvent.Type.UNDO, 0, moved = moved)))
    }

    @Test
    fun sentences() {
        assertEquals("Used 1 Jam", StockText.sentence(event(StockEvent.Type.USE, -1)))
        assertEquals("Put in 3 Jam", StockText.sentence(event(StockEvent.Type.ADD, 3)))
        assertEquals("Corrected Jam by −2", StockText.sentence(event(StockEvent.Type.CORRECT, -2)))
        assertEquals("Undid a change: +1 Jam", StockText.sentence(event(StockEvent.Type.UNDO, 1)))
    }

    @Test
    fun sizes() {
        assertEquals("400 g", StockText.size(Size(400.0, Size.Unit.GRAM)))
        assertEquals("1 l", StockText.size(Size(1000.0, Size.Unit.MILLILITRE)))

        val products = products()
        assertEquals(Size(2800.0, Size.Unit.GRAM), StockText.totalSize(products))
        val unknown = products[0].copy(info = products[0].info.copy(size = null))
        assertNull(StockText.totalSize(listOf(unknown) + products.drop(1)))
        assertEquals(
            Size(1200.0, Size.Unit.GRAM),
            StockText.totalSize(listOf(unknown.copy(count = 0)) + products.drop(1)),
        )
    }

    @Test
    fun brandIsNotRepeated() {
        val product = products()[0]
        assertEquals("Mutti Peeled tomatoes", StockText.name(product))
        assertEquals("Mutti Polpa", StockText.name(product.copy(displayName = "Mutti Polpa")))
    }
}

class LotChoiceTest {
    @Test
    fun earliestFirst() {
        val products = products()
        val first = products[0]
        val undated = first.copy(lots = listOf(first.lots[0].copy(expiresOn = null)) + first.lots.drop(1))
        val choices = LotChoice.all(listOf(undated) + products.drop(1))
        assertEquals(
            listOf("2027-01-15", "2027-11-30", "2028-08-29", null),
            choices.map { it.lot.expiresOn?.toString() },
        )
        assertEquals(listOf(true, false, false, false), choices.map { it.isFirstToExpire })
    }
}

class HistoryDayTest {
    @Test
    fun groupsByLocalDay() {
        // 23:30 UTC is already the next day in Zurich.
        val events = listOf("2026-12-21T08:00:00Z", "2026-12-20T23:30:00Z", "2026-12-20T18:00:00Z")
            .map { event(StockEvent.Type.USE, -1, at = Instant.parse(it)) }
        val days = HistoryDay.of(events, ZoneId.of("Europe/Zurich"))
        assertEquals(listOf("2026-12-21", "2026-12-20"), days.map { "${it.day}" })
        assertEquals(listOf(2, 1), days.map { it.events.size })
    }

    @Test
    fun titles() {
        val today = LocalDate.now()
        assertEquals("Today", HistoryDay(today, emptyList()).title(today))
        assertEquals("Yesterday", HistoryDay(today.minusDays(1), emptyList()).title(today))
    }

    @Test
    fun whatCanBeUndone() {
        assertTrue(event(StockEvent.Type.USE, -1).canBeUndone)
        assertFalse(event(StockEvent.Type.UNDO, 1).canBeUndone)
        assertFalse(event(StockEvent.Type.USE, -1, undoneBy = UUID.randomUUID()).canBeUndone)
    }
}

class ProductDraftTest {
    private val draft = ProductDraft.of(products()[0])

    @Test
    fun unchanged() {
        assertFalse(draft.isChanged)
    }

    @Test
    fun sendsOnlyChanges() {
        val update =
            draft.copy(name = " Whole tomatoes ", brand = "", amount = 0.8, unit = AmountUnit.KILOGRAM).update
        assertEquals(ProductInfo(name = "Whole tomatoes", size = Size(800.0, Size.Unit.GRAM)), update.edits)
        assertEquals(listOf(ProductField.BRAND), update.clear)
        assertEquals(emptyList<ProductField>(), update.reset)
    }

    @Test
    fun resetWinsOverEdit() {
        val reset = draft.copy(name = "Something else").toggleReset(ProductField.NAME)
        assertEquals(ProductUpdate(reset = listOf(ProductField.NAME)), reset.update)
        assertEquals("Something else", reset.toggleReset(ProductField.NAME).update.edits.name)
    }
}

class MinimumDraftTest {
    @Test
    fun keepsWhatIsThere() {
        for (minimum in listOf(
            Minimum(4.0, Minimum.Unit.ITEMS),
            Minimum(1500.0, Minimum.Unit.GRAM),
            Minimum(750.0, Minimum.Unit.MILLILITRE),
        )) {
            assertEquals(minimum, MinimumDraft.of(minimum).minimum)
        }
    }

    @Test
    fun needsAnAmount() {
        assertEquals(Minimum(1.0, Minimum.Unit.ITEMS), MinimumDraft().minimum)
        val litres = MinimumDraft(unit = AmountUnit.LITRE)
        assertNull(litres.minimum)
        assertEquals(Minimum(3000.0, Minimum.Unit.MILLILITRE), litres.copy(amount = 3.0).minimum)
    }

    @Test
    fun amountsWithCommaOrPoint() {
        assertEquals(2.5, AmountText.parse("2,5"))
        assertEquals(2.5, AmountText.parse(" 2.5"))
        assertNull(AmountText.parse("two"))
        assertNull(AmountText.parse("NaN"))
    }

    @Test
    fun onlyFittingSizesCount() {
        val weight = Minimum(1000.0, Minimum.Unit.GRAM)
        assertTrue(weight.counts(Size(500.0, Size.Unit.GRAM)))
        assertFalse(weight.counts(Size(500.0, Size.Unit.MILLILITRE)))
        assertFalse(weight.counts(null))
        assertTrue(Minimum(2.0, Minimum.Unit.ITEMS).counts(null))
    }
}
