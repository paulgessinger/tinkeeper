package com.paulgessinger.tinkeeper.stock

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.DatePicker
import androidx.compose.material3.DatePickerDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberDatePickerState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.paulgessinger.tinkeeper.R
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.EventRequest
import com.paulgessinger.tinkeeper.api.Location
import com.paulgessinger.tinkeeper.api.Lot
import com.paulgessinger.tinkeeper.api.PackageShape
import com.paulgessinger.tinkeeper.api.ParentDetail
import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.api.ParentUpdate
import com.paulgessinger.tinkeeper.api.Product
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.design.AmountInput
import com.paulgessinger.tinkeeper.design.ChoiceRow
import com.paulgessinger.tinkeeper.design.CountInput
import com.paulgessinger.tinkeeper.design.DateStyle
import com.paulgessinger.tinkeeper.design.FormOutcome
import com.paulgessinger.tinkeeper.design.FormSection
import com.paulgessinger.tinkeeper.design.FormSheet
import com.paulgessinger.tinkeeper.design.LocalFormEnabled
import com.paulgessinger.tinkeeper.design.PackageArt
import com.paulgessinger.tinkeeper.design.PackageDrawing
import com.paulgessinger.tinkeeper.design.Picker
import com.paulgessinger.tinkeeper.design.Sheet
import com.paulgessinger.tinkeeper.design.SwitchRow
import com.paulgessinger.tinkeeper.design.TextInput
import com.paulgessinger.tinkeeper.design.Theme
import com.paulgessinger.tinkeeper.design.text
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneOffset
import java.util.UUID

/**
 * A form for one stock change. It keeps the change, with its id, until it is known what became of it.
 *
 * @param request Null while the form is incomplete.
 */
@Composable
private fun ChangeSheet(
    title: String,
    saveTitle: String,
    request: EventRequest?,
    model: AppModel,
    changes: StockChanges,
    onClose: () -> Unit,
    fields: @Composable ColumnScope.() -> Unit,
) {
    var unsure by remember { mutableStateOf<EventRequest?>(null) }
    FormSheet(
        title,
        saveTitle,
        canSave = (unsure ?: request) != null && !changes.isSending,
        onClose = onClose,
        save = {
            val sent = unsure ?: request
            when (val outcome = if (sent == null) StockChanges.Outcome.Ignored else changes.send(sent)) {
                StockChanges.Outcome.Done -> FormOutcome.Saved
                StockChanges.Outcome.Ignored -> FormOutcome.Ignored
                is StockChanges.Outcome.Refused -> {
                    unsure = null
                    FormOutcome.Failed(outcome.message)
                }
                is StockChanges.Outcome.Unsure -> {
                    unsure = sent
                    FormOutcome.Failed(outcome.message)
                }
            }
        },
        isLocked = unsure != null,
        onCancel = { if (unsure != null) model.stockChanged() },
        fields = fields,
    )
}

/** Puts more of a product on the shelf. */
@Composable
fun AddStockSheet(
    detail: ParentDetail,
    locations: List<Location>,
    model: AppModel,
    changes: StockChanges,
    onClose: () -> Unit,
) {
    val id = remember { UUID.randomUUID() }
    var productId by remember { mutableStateOf(detail.products.singleOrNull()?.id) }
    var count by remember { mutableIntStateOf(1) }
    var locationId by remember { mutableStateOf(detail.parent.defaultLocationId) }
    var hasDate by remember { mutableStateOf(detail.parent.asksForExpiry) }
    var date by remember { mutableStateOf<LocalDate?>(null) }

    val chosen = productId
    val request = if (chosen == null || hasDate && date == null) {
        null
    } else {
        EventRequest.Add(id, chosen, locationId, date.takeIf { hasDate }, count)
    }
    ChangeSheet("Put in", "Put in", request, model, changes, onClose) {
        if (detail.products.size > 1) {
            FormSection("Product") {
                for (product in detail.products) {
                    ChoiceRow(productId == product.id, { productId = product.id }) { ProductLine(product) }
                }
            }
        } else {
            detail.products.firstOrNull()?.let { ProductLine(it) }
        }
        val minimum = detail.parent.minimum
        val product = detail.products.find { it.id == productId }
        val hint = if (product != null && minimum != null && !minimum.counts(product.info.size)) {
            "It will not count towards the minimum of ${StockText.minimum(minimum)}, because its size is not known. " +
                "Add the size to the product first or later."
        } else {
            null
        }
        FormSection(hint = hint) {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                CountInput("Count", count, 1..10_000) { count = it }
                LocationPicker("Location", locations, locationId) { locationId = it }
            }
        }
        if (detail.parent.asksForExpiry) {
            FormSection(
                hint = if (hasDate && date == null) {
                    "Choose the date on the package, or switch this off if there is none."
                } else {
                    null
                },
            ) {
                SwitchRow("Expiry date", hasDate) { hasDate = it }
                AnimatedVisibility(hasDate) { DateButton(date) { date = it } }
            }
        }
    }
}

@Composable
private fun ProductLine(product: Product) {
    Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
        val art = PackageArt.of(product.info.shape ?: PackageShape.OTHER, product.info.look, product.id)
        Box(Modifier.width(36.dp), contentAlignment = Alignment.Center) {
            PackageDrawing(art, scale = art.scale(width = 36f, height = 36f, limit = 1.4f))
        }
        Column {
            Text(StockText.name(product), style = MaterialTheme.typography.bodyLarge)
            product.info.size?.let {
                Text(StockText.size(it), color = Theme.colors.secondary, style = MaterialTheme.typography.bodyMedium)
            }
        }
    }
}

/** No day is selected to begin with, because it could be saved by mistake. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DateButton(date: LocalDate?, onChange: (LocalDate) -> Unit) {
    var isChoosing by remember { mutableStateOf(false) }
    OutlinedButton({ isChoosing = true }, Modifier.fillMaxWidth(), enabled = LocalFormEnabled.current) {
        Icon(painterResource(R.drawable.ic_calendar_month), null, Modifier.padding(end = 8.dp))
        Text(date?.text(DateStyle.DAY) ?: "Choose the date")
    }
    if (!isChoosing) return
    val state = rememberDatePickerState(
        initialSelectedDateMillis = date?.atStartOfDay(ZoneOffset.UTC)?.toInstant()?.toEpochMilli(),
    )
    val selected = state.selectedDateMillis
    DatePickerDialog(
        onDismissRequest = { isChoosing = false },
        confirmButton = {
            TextButton(
                {
                    if (selected != null) onChange(Instant.ofEpochMilli(selected).atZone(ZoneOffset.UTC).toLocalDate())
                    isChoosing = false
                },
                enabled = selected != null,
            ) { Text("Choose") }
        },
        dismissButton = { TextButton({ isChoosing = false }) { Text("Cancel") } },
    ) {
        DatePicker(state)
    }
}

@Composable
private fun LocationPicker(label: String, locations: List<Location>, selected: UUID, onChange: (UUID) -> Unit) {
    Picker(
        label,
        locations.map { it.id },
        selected,
        title = { id -> locations.find { it.id == id }?.name.orEmpty() },
        onChange = onChange,
        Modifier.fillMaxWidth(),
    )
}

/** Sets how many there really are. What is sent is the difference. */
@Composable
fun CorrectCountSheet(lot: Lot, name: String, model: AppModel, changes: StockChanges, onClose: () -> Unit) {
    val id = remember { UUID.randomUUID() }
    var count by remember { mutableIntStateOf(lot.count) }
    val request = if (count == lot.count) null else EventRequest.Correct(id, lot.id, count - lot.count)
    ChangeSheet("Correct count", "Save", request, model, changes, onClose) {
        FormSection(
            name,
            "Tinkeeper has ${lot.count}. Correct the count if that is wrong, not when you use something.",
        ) {
            CountInput("There are", count, 0..10_000) { count = it }
        }
    }
}

/** Puts items somewhere else. All of them, unless told otherwise. */
@Composable
fun MoveSheet(
    lot: Lot,
    name: String,
    locations: List<Location>,
    model: AppModel,
    changes: StockChanges,
    onClose: () -> Unit,
) {
    val places = locations.filter { it.id != lot.locationId }
    val id = remember { UUID.randomUUID() }
    var count by remember { mutableIntStateOf(lot.count) }
    var locationId by remember { mutableStateOf(places.singleOrNull()?.id) }
    val request = locationId?.let { EventRequest.Move(id, lot.id, it, count) }
    ChangeSheet("Move", "Move", request, model, changes, onClose) {
        if (lot.count > 1) {
            FormSection("$name, ${lot.count} here") {
                CountInput("Count", count, 1..lot.count) { count = it }
            }
        }
        FormSection(
            if (lot.count > 1) "To" else "$name to",
            hint = if (places.isEmpty()) "There is no other location yet." else null,
        ) {
            for (place in places) {
                ChoiceRow(locationId == place.id, { locationId = place.id }) {
                    Text(place.name, style = MaterialTheme.typography.bodyLarge)
                }
            }
        }
    }
}

@Composable
fun ParentEditor(
    api: TinkeeperApi,
    model: AppModel,
    parent: ParentSummary,
    locations: List<Location>,
    onClose: () -> Unit,
) {
    var name by remember { mutableStateOf(parent.name) }
    var hasMinimum by remember { mutableStateOf(parent.minimum != null) }
    var minimum by remember { mutableStateOf(MinimumDraft.of(parent.minimum)) }
    var locationId by remember { mutableStateOf(parent.defaultLocationId) }
    var asksForExpiry by remember { mutableStateOf(parent.asksForExpiry) }

    val chosenMinimum = if (hasMinimum) minimum.minimum else null
    FormSheet(
        "Edit",
        "Save",
        canSave = name.isNotBlank() && hasMinimum == (chosenMinimum != null),
        onClose = onClose,
        save = {
            save(model) {
                api.updateParent(parent.id, ParentUpdate(name.trim(), locationId, chosenMinimum, asksForExpiry))
            }
        },
    ) {
        TextInput("Name", name, { name = it })
        FormSection(
            hint = if (hasMinimum && minimum.unit != null) {
                "Home shows what is missing. Only products with a known size count."
            } else {
                "Home shows what is missing."
            },
        ) {
            SwitchRow("Keep a minimum", hasMinimum) { hasMinimum = it }
            AnimatedVisibility(hasMinimum) {
                Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                    val unit = @Composable { modifier: Modifier ->
                        Picker(
                            "Counted in",
                            listOf(null) + AmountUnit.entries,
                            minimum.unit,
                            title = { it?.title ?: "Items" },
                            onChange = { minimum = minimum.copy(unit = it) },
                            modifier,
                        )
                    }
                    if (minimum.unit == null) {
                        CountInput("At least", minimum.count, 1..10_000) { minimum = minimum.copy(count = it) }
                        unit(Modifier.fillMaxWidth())
                    } else {
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                            AmountInput(
                                "At least",
                                minimum.amount,
                                { minimum = minimum.copy(amount = it) },
                                Modifier.weight(1f),
                            )
                            unit(Modifier.weight(1f))
                        }
                    }
                }
            }
        }
        FormSection(hint = "For everything put in from now on. What is there already stays as it is.") {
            LocationPicker("Usually kept in", locations, locationId) { locationId = it }
            SwitchRow("Ask for expiry dates", asksForExpiry) { asksForExpiry = it }
        }
    }
}

/** For forms that change products, where sending the same again does no harm. */
suspend fun save(model: AppModel, send: suspend () -> Unit): FormOutcome = try {
    send()
    model.stockChanged()
    FormOutcome.Saved
} catch (error: ApiException) {
    model.report(error)?.let(FormOutcome::Failed) ?: FormOutcome.Ignored
}

/**
 * Asks which item is meant, for taking out one. Earliest date first. Show it only if there is a choice.
 *
 * @param products With their lots. More than one when asked from a parent product.
 */
@Composable
fun LotChooserSheet(
    products: List<Product>,
    locations: List<Location>,
    onClose: () -> Unit,
    onChoose: (Lot) -> Unit,
) {
    var isDone by remember { mutableStateOf(false) }
    Sheet("Which one?", onClose) { close ->
        LazyColumn(Modifier.fillMaxWidth()) {
            items(LotChoice.all(products), key = { "${it.lot.id}" }) { choice ->
                LotChoiceRow(choice, locations) {
                    if (!isDone) {
                        isDone = true
                        onChoose(choice.lot)
                        close()
                    }
                }
            }
        }
    }
}

@Composable
private fun LotChoiceRow(choice: LotChoice, locations: List<Location>, onChoose: () -> Unit) {
    val info = choice.product.info
    val art = PackageArt.of(info.shape ?: PackageShape.OTHER, info.look, choice.product.id)
    val place = StockText.names(listOf(choice.lot.locationId), locations) + "${choice.lot.count} there"
    Column(Modifier.clickable(onClick = onChoose).padding(horizontal = 20.dp)) {
        Row(
            Modifier.fillMaxWidth().heightIn(min = 48.dp).padding(vertical = 10.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Box(Modifier.width(44.dp), contentAlignment = Alignment.Center) {
                PackageDrawing(art, scale = art.scale(width = 44f, height = 42f))
            }
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    StockText.name(choice.product),
                    style = MaterialTheme.typography.bodyLarge,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    place.joinToString(),
                    color = Theme.colors.secondary,
                    style = MaterialTheme.typography.bodyMedium,
                )
            }
            LotDate(choice)
        }
        HorizontalDivider()
    }
}

@Composable
private fun RowScope.LotDate(choice: LotChoice) {
    val date = choice.lot.expiresOn?.text(DateStyle.DAY)
    Text(
        date ?: "No date",
        if (choice.isFirstToExpire) {
            Modifier.background(Theme.tag, RoundedCornerShape(5.dp)).padding(horizontal = 8.dp, vertical = 3.dp)
        } else {
            Modifier
        },
        color = when {
            choice.isFirstToExpire -> Theme.onTag
            date == null -> Theme.colors.secondary
            else -> Theme.colors.ink
        },
        style = MaterialTheme.typography.bodyMedium,
        fontWeight = if (choice.isFirstToExpire) FontWeight.SemiBold else null,
    )
}
