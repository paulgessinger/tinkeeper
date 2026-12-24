package com.paulgessinger.tinkeeper.stock

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.paulgessinger.tinkeeper.api.PackageShape
import com.paulgessinger.tinkeeper.api.Product
import com.paulgessinger.tinkeeper.api.ProductField
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.design.AmountInput
import com.paulgessinger.tinkeeper.design.FormSection
import com.paulgessinger.tinkeeper.design.FormSheet
import com.paulgessinger.tinkeeper.design.LocalFormEnabled
import com.paulgessinger.tinkeeper.design.PackageArt
import com.paulgessinger.tinkeeper.design.PackageDrawing
import com.paulgessinger.tinkeeper.design.Picker
import com.paulgessinger.tinkeeper.design.SwitchRow
import com.paulgessinger.tinkeeper.design.TextInput
import com.paulgessinger.tinkeeper.design.Theme
import java.util.UUID

@Composable
fun ProductEditor(api: TinkeeperApi, model: AppModel, product: Product, onClose: () -> Unit) {
    var draft by remember { mutableStateOf(ProductDraft.of(product)) }
    FormSheet(
        "Edit product",
        "Save",
        canSave = draft.isChanged,
        onClose = onClose,
        save = { save(model) { api.updateProduct(product.id, draft.update) } },
    ) {
        FormSection(hint = "Without a name it is shown as “${product.parent.name}”.") {
            TextInput(
                "Name",
                draft.name,
                { draft = draft.copy(name = it) },
                placeholder = product.parent.name,
                enabled = ProductField.NAME !in draft.resets,
            )
        }
        TextInput(
            "Brand",
            draft.brand,
            { draft = draft.copy(brand = it) },
            placeholder = "None",
            enabled = ProductField.BRAND !in draft.resets,
        )
        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
            val isEnabled = ProductField.SIZE !in draft.resets
            AmountInput(
                "Size",
                draft.amount,
                { draft = draft.copy(amount = it) },
                Modifier.weight(1f),
                placeholder = "Unknown",
                enabled = isEnabled,
            )
            Picker(
                "Unit",
                AmountUnit.entries,
                draft.unit,
                title = { it.title },
                onChange = { draft = draft.copy(unit = it) },
                Modifier.width(120.dp),
                enabled = isEnabled,
            )
        }
        FormSection("Shape") {
            ShapeGrid(product.id, draft.shape, isEnabled = ProductField.SHAPE !in draft.resets) {
                draft = draft.copy(shape = it)
            }
        }
        if (draft.editedFields.isNotEmpty()) {
            FormSection(
                "Go back to the product database",
                "These were changed by hand. What is switched on is replaced by what the database says, " +
                    "or left empty if it says nothing.",
            ) {
                for (field in draft.editedFields) {
                    SwitchRow(title(field.name), field in draft.resets) { draft = draft.toggleReset(field) }
                }
            }
        }
    }
}

@Composable
private fun ShapeGrid(productId: UUID, selected: PackageShape?, isEnabled: Boolean, onChange: (PackageShape) -> Unit) {
    BoxWithConstraints(Modifier.selectableGroup()) {
        val columns = ((maxWidth + 4.dp) / 78.dp).toInt().coerceAtLeast(1)
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            for (shapes in PackageShape.entries.chunked(columns)) {
                Row(horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    for (shape in shapes) {
                        ShapeChoice(shape, productId, shape == selected, isEnabled, Modifier.weight(1f)) {
                            onChange(shape)
                        }
                    }
                    repeat(columns - shapes.size) { Box(Modifier.weight(1f)) }
                }
            }
        }
    }
}

@Composable
private fun ShapeChoice(
    shape: PackageShape,
    productId: UUID,
    isOn: Boolean,
    isEnabled: Boolean,
    modifier: Modifier,
    onChoose: () -> Unit,
) {
    val art = PackageArt.of(shape, productId)
    val corners = RoundedCornerShape(12.dp)
    Column(
        modifier
            .clip(corners)
            .background(if (isOn) Theme.colors.selection else Color.Transparent)
            .border(2.dp, if (isOn) Theme.colors.tint else Color.Transparent, corners)
            .selectable(isOn, isEnabled && LocalFormEnabled.current, Role.RadioButton, onClick = onChoose)
            .padding(vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(Modifier.height(42.dp).fillMaxWidth(), contentAlignment = Alignment.BottomCenter) {
            PackageDrawing(art, scale = art.scale(width = 50f, height = 42f, limit = 1.3f))
        }
        Text(
            title(shape),
            style = MaterialTheme.typography.labelSmall,
            fontWeight = if (isOn) FontWeight.SemiBold else null,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

private fun title(shape: PackageShape): String = when (shape) {
    PackageShape.SODAGLASS -> "Glass soda"
    PackageShape.FLATTIN -> "Flat tin"
    PackageShape.FILMTRAY -> "Wrapped tray"
    PackageShape.SPOUT -> "Spout pouch"
    PackageShape.ZIPBAG -> "Freezer bag"
    PackageShape.WHEEL -> "Cheese wheel"
    PackageShape.PARCEL -> "Deli wrap"
    PackageShape.VACUUM -> "Vacuum pack"
    PackageShape.BAGINBOX -> "Bag-in-box"
    PackageShape.SIXPACK -> "Six-pack"
    PackageShape.DASHER -> "Sauce bottle"
    PackageShape.MILL -> "Grinder"
    PackageShape.CLIPJAR -> "Clip jar"
    PackageShape.VEG -> "Vegetable"
    PackageShape.HERBPOT -> "Herb pot"
    PackageShape.POPSICLE -> "Ice bar"
    else -> title(shape.name)
}

/** "TIN" becomes "Tin". */
private fun title(name: String) = name.lowercase().replaceFirstChar(Char::uppercase)
