package com.paulgessinger.tinkeeper.stock

import com.paulgessinger.tinkeeper.api.Lot
import com.paulgessinger.tinkeeper.api.Product

data class LotChoice(
    val product: Product,
    val lot: Lot,
    /** Marked, unless another lot has the same date or there is nothing to compare with. */
    val isFirstToExpire: Boolean = false,
) {
    companion object {
        /** Earliest date first. */
        fun all(products: List<Product>): List<LotChoice> {
            val choices = products
                .flatMap { product -> product.lots.map { LotChoice(product, it) } }
                .sortedWith(compareBy(nullsLast()) { it.lot.expiresOn })
            val first = choices.firstOrNull()?.lot?.expiresOn
            if (choices.size < 2 || first == null || first == choices[1].lot.expiresOn) return choices
            return listOf(choices[0].copy(isFirstToExpire = true)) + choices.drop(1)
        }

        /** The only lot there is, in which case there is nothing to ask. */
        fun only(products: List<Product>): Lot? = products.flatMap { it.lots }.singleOrNull()
    }
}
