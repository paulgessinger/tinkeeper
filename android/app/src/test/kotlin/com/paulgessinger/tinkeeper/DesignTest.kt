package com.paulgessinger.tinkeeper

import com.paulgessinger.tinkeeper.api.Package
import com.paulgessinger.tinkeeper.api.PackageLook
import com.paulgessinger.tinkeeper.api.PackageShape
import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.design.PackageArt
import com.paulgessinger.tinkeeper.design.Packages
import com.paulgessinger.tinkeeper.design.ShelfLine
import com.paulgessinger.tinkeeper.design.containsLoosely
import com.paulgessinger.tinkeeper.settings.signInShelves
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class PackageArtTest {
    @Before
    fun setUp() = loadPackages()

    /**
     * The same products as in the iPhone app's tests and in `test_products_look_the_same_as_in_the_app` on the server.
     * A changed value here means that everybody's products change their looks.
     */
    @Test
    fun sameAsOnTheWeb() {
        fun check(id: String, tin: PackageArt, box: PackageArt, multipack: PackageArt) {
            assertEquals(tin, PackageArt.of(PackageShape.TIN, null, UUID.fromString(id)))
            assertEquals(box, PackageArt.of(PackageShape.BOX, null, UUID.fromString(id)))
            assertEquals(multipack, PackageArt.of(PackageShape.MULTIPACK, null, UUID.fromString(id)))
        }
        check(
            "00000000-0000-0000-0000-000000000000",
            PackageArt("tin", "amber"),
            PackageArt("flat-box", "forest"),
            PackageArt("multipack", "multipack-vanilla"),
        )
        check(
            "6f1c2a9e-3b47-4d58-8e21-9a0b7c5d4e3f",
            PackageArt("tin", "amber"),
            PackageArt("tall-box", "ochre"),
            PackageArt("multipack", "multipack-peach"),
        )
        check(
            "c0a8f1d2-77e4-4b1a-9c3d-5e6f708192a3",
            PackageArt("tin", "teal"),
            PackageArt("tall-box", "pasta"),
            PackageArt("multipack", "multipack-strawberry"),
        )
    }

    @Test
    fun chosenLook() {
        val id = UUID.randomUUID()
        val ice = PackageLook("flat-box", "ice")
        assertEquals(PackageArt("flat-box", "ice"), PackageArt.of(PackageShape.BOX, ice, id))
        // Of another shape, or from a newer server
        for (wrong in listOf(ice, PackageLook("tin", "ice"), PackageLook("tin", "neon"))) {
            assertEquals(PackageArt.of(PackageShape.TIN, null, id), PackageArt.of(PackageShape.TIN, wrong, id))
        }
    }

    @Test
    fun everyShapeIsDrawn() {
        val shapes = PackageShape.entries.map { it.key }.toSet() - "box" + "tall-box" + "flat-box"
        assertEquals(shapes, Packages.names)
    }

    @Test
    fun signInPageUsesWhatExists() {
        for (art in signInShelves.flatMap { it.items }) {
            assertTrue("$art", art.palette in art.drawing.palettes)
        }
    }
}

class ShelfLineTest {
    @Before
    fun setUp() = loadPackages()

    private fun tins(count: Int, minimum: Int? = null) = parent(
        "Tins",
        count = count,
        minimum = minimum,
        packages = listOf(Package(UUID.randomUUID(), PackageShape.TIN, count)),
    )

    private fun width(line: ShelfLine): Double =
        line.items.sumOf { (it.art.width + ShelfLine.GAP).toDouble() } - ShelfLine.GAP +
            if (line.hidden > 0) ShelfLine.LABEL_WIDTH else 0f

    private fun missing(parent: ParentSummary) = ShelfLine(parent, width = 144f).items.map { it.isMissing }

    @Test
    fun everythingFits() {
        val line = ShelfLine(tins(7), width = 144f)
        assertEquals(7, line.items.size)
        assertEquals(0, line.hidden)
    }

    @Test
    fun missingItemsAreOutlined() {
        assertEquals(listOf(false, true, true), missing(tins(1, minimum = 3)))
        assertEquals(listOf(true, true), missing(parent("Gone", count = 0, minimum = 2)))
    }

    @Test
    fun manyItemsStayInside() {
        for (count in listOf(8, 40, 10_000)) {
            val line = ShelfLine(tins(count), width = 144f)
            assertTrue(width(line) <= 144)
            assertTrue(line.items.isNotEmpty())
            assertEquals(count, line.items.size + line.hidden)
        }
    }

    @Test
    fun oneOutlineStaysWhenFull() {
        val line = ShelfLine(tins(40, minimum = 60), width = 144f)
        assertTrue(width(line) <= 144)
        assertTrue(line.items.last().isMissing)
        assertEquals(40, line.items.count { !it.isMissing } + line.hidden)
    }

    @Test
    fun manyMissing() {
        val line = ShelfLine(tins(1, minimum = 500), width = 144f)
        assertTrue(width(line) <= 144)
        assertEquals(0, line.hidden)
        assertFalse(line.items.first().isMissing)
    }

    @Test
    fun shrinksBeforeLeavingOut() {
        val line = ShelfLine(tins(10), width = 250f, scale = 1.85f, smallest = 1f)
        assertEquals(10, line.items.size)
        assertTrue(line.scale < 1.85f && line.scale >= 1f)
        assertTrue(width(line) * line.scale <= 250.01)
        assertEquals(1f, ShelfLine(tins(100), width = 250f, scale = 1.85f, smallest = 1f).scale)
    }

    @Test
    fun endOfTheMinimum() {
        val line = ShelfLine(tins(7, minimum = 4), width = 400f)
        assertEquals(4 * 18 + 3 * 3f, line.end(4))
        assertNull(line.end(8))
    }

    @Test
    fun noWidthYet() {
        assertEquals(7, ShelfLine(tins(7), width = 0f).hidden)
    }
}

class SearchTest {
    @Test
    fun ignoresCaseAndMarks() {
        assertTrue("Crème fraîche".containsLoosely("creme F"))
        assertFalse("Crème fraîche".containsLoosely("cream"))
    }
}
