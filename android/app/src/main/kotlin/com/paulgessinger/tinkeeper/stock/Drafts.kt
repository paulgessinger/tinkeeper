package com.paulgessinger.tinkeeper.stock

import com.paulgessinger.tinkeeper.api.Minimum
import com.paulgessinger.tinkeeper.api.PackageShape
import com.paulgessinger.tinkeeper.api.Product
import com.paulgessinger.tinkeeper.api.ProductField
import com.paulgessinger.tinkeeper.api.ProductInfo
import com.paulgessinger.tinkeeper.api.ProductUpdate
import com.paulgessinger.tinkeeper.api.Size

/** What a size or a minimum can be typed in. */
enum class AmountUnit(val title: String, val factor: Int, val size: Size.Unit, val minimum: Minimum.Unit) {
    GRAM("g", 1, Size.Unit.GRAM, Minimum.Unit.GRAM),
    KILOGRAM("kg", 1000, Size.Unit.GRAM, Minimum.Unit.GRAM),
    MILLILITRE("ml", 1, Size.Unit.MILLILITRE, Minimum.Unit.MILLILITRE),
    LITRE("l", 1000, Size.Unit.MILLILITRE, Minimum.Unit.MILLILITRE),
}

/** A minimum being edited. */
data class MinimumDraft(
    val count: Int = 1,
    val amount: Double? = null,
    /** Null means a number of items. */
    val unit: AmountUnit? = null,
) {
    /** Null while there is no usable amount. */
    val minimum: Minimum?
        get() {
            if (unit == null) return Minimum(count.toDouble(), Minimum.Unit.ITEMS)
            val value = (amount ?: return null) * unit.factor
            return if (value > 0 && value <= 10_000_000) Minimum(value, unit.minimum) else null
        }

    companion object {
        fun of(minimum: Minimum?): MinimumDraft {
            if (minimum == null) return MinimumDraft()
            val isLarge = minimum.value >= 1000
            val unit = when (minimum.unit) {
                Minimum.Unit.ITEMS -> return MinimumDraft(count = minimum.value.toInt())
                Minimum.Unit.GRAM -> if (isLarge) AmountUnit.KILOGRAM else AmountUnit.GRAM
                Minimum.Unit.MILLILITRE -> if (isLarge) AmountUnit.LITRE else AmountUnit.MILLILITRE
            }
            return MinimumDraft(amount = minimum.value / unit.factor, unit = unit)
        }
    }
}

/** A product being edited, and what has to be sent for it. */
data class ProductDraft(
    private val original: ProductInfo,
    /** The user's own values, which can be reset. */
    val editedFields: List<ProductField>,
    val name: String,
    val brand: String,
    val amount: Double?,
    val unit: AmountUnit,
    val shape: PackageShape?,
    /** Fields to go back to what was looked up. Later changes to them do not count. */
    val resets: Set<ProductField> = emptySet(),
) {
    val size: Size?
        get() = amount?.takeIf { it > 0 }?.let { Size(it * unit.factor, unit.size) }

    /** Only what was changed, so that everything else keeps following its source. */
    val update: ProductUpdate
        get() {
            val clear = mutableListOf<ProductField>()
            val reset = mutableListOf<ProductField>()
            fun <T : Any> changed(field: ProductField, old: T?, new: T?): T? = when {
                field in resets -> null.also { reset += field }
                new == null -> null.also { if (old != null) clear += field }
                else -> new.takeIf { it != old }
            }
            val edits = ProductInfo(
                name = changed(ProductField.NAME, original.name, name.trim().ifEmpty { null }),
                brand = changed(ProductField.BRAND, original.brand, brand.trim().ifEmpty { null }),
                size = changed(ProductField.SIZE, original.size, size),
                shape = changed(ProductField.SHAPE, original.shape, shape),
            )
            return ProductUpdate(edits = edits, clear = clear, reset = reset)
        }

    val isChanged: Boolean get() = update != ProductUpdate()

    fun toggleReset(field: ProductField): ProductDraft =
        copy(resets = if (field in resets) resets - field else resets + field)

    companion object {
        private val editableFields =
            listOf(ProductField.NAME, ProductField.BRAND, ProductField.SIZE, ProductField.SHAPE)

        fun of(product: Product): ProductDraft {
            val info = product.info
            val isLarge = (info.size?.value ?: 0.0) >= 1000
            val unit = when (info.size?.unit) {
                Size.Unit.MILLILITRE -> if (isLarge) AmountUnit.LITRE else AmountUnit.MILLILITRE
                Size.Unit.GRAM, null -> if (isLarge) AmountUnit.KILOGRAM else AmountUnit.GRAM
            }
            return ProductDraft(
                original = info,
                editedFields = editableFields.filter { it in product.editedFields },
                name = info.name.orEmpty(),
                brand = info.brand.orEmpty(),
                amount = info.size?.let { it.value / unit.factor },
                unit = unit,
                shape = info.shape,
            )
        }
    }
}
