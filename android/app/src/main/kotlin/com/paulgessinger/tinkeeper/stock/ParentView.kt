package com.paulgessinger.tinkeeper.stock

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.layout.Layout
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Constraints
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.paulgessinger.tinkeeper.R
import com.paulgessinger.tinkeeper.api.EventRequest
import com.paulgessinger.tinkeeper.api.Location
import com.paulgessinger.tinkeeper.api.Lot
import com.paulgessinger.tinkeeper.api.Minimum
import com.paulgessinger.tinkeeper.api.PackageShape
import com.paulgessinger.tinkeeper.api.ParentDetail
import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.api.Product
import com.paulgessinger.tinkeeper.api.StockEvent
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.app.PageLoader
import com.paulgessinger.tinkeeper.design.DateStyle
import com.paulgessinger.tinkeeper.design.IconAction
import com.paulgessinger.tinkeeper.design.LoadingFailed
import com.paulgessinger.tinkeeper.design.PackageArt
import com.paulgessinger.tinkeeper.design.PackageDrawing
import com.paulgessinger.tinkeeper.design.RefreshProblem
import com.paulgessinger.tinkeeper.design.Refreshable
import com.paulgessinger.tinkeeper.design.RollingCount
import com.paulgessinger.tinkeeper.design.ShelfBoard
import com.paulgessinger.tinkeeper.design.ShelfLine
import com.paulgessinger.tinkeeper.design.ShelfLineView
import com.paulgessinger.tinkeeper.design.Theme
import com.paulgessinger.tinkeeper.design.day
import com.paulgessinger.tinkeeper.design.isTextLarge
import com.paulgessinger.tinkeeper.design.plainTopBarColors
import com.paulgessinger.tinkeeper.design.text
import java.time.LocalDate
import java.util.UUID
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlinx.coroutines.delay

private sealed interface Editor {
    data class Parent(val parent: ParentSummary) : Editor
    data class Edit(val product: Product) : Editor
    data class Add(val detail: ParentDetail) : Editor
    data class Choose(val products: List<Product>) : Editor
    data class Correct(val lot: Lot, val name: String) : Editor
    data class Move(val lot: Lot, val name: String) : Editor
    data class Merge(val parent: ParentSummary) : Editor
}

/**
 * Everything about one parent product: its products, their lots, and changes to them.
 *
 * @param title Shown until the page has loaded.
 * @param onMerged This parent product is gone, its products are in another one.
 */
@Composable
fun ParentView(
    api: TinkeeperApi,
    model: AppModel,
    changes: StockChanges,
    id: UUID,
    title: String,
    locations: List<Location>,
    onBack: () -> Unit,
    onMerged: (ParentSummary) -> Unit,
) {
    val page = remember { PageLoader<ParentDetail>(model) }
    var editor by remember { mutableStateOf<Editor?>(null) }
    val load: suspend () -> Unit = { page.load { api.parent(id) } }
    LaunchedEffect(model.stockRevision) { load() }

    val detail = page.value
    val isLoading = detail == null && page.problem == null
    var showsSkeleton by remember { mutableStateOf(false) }
    LaunchedEffect(Unit) {
        // Most answers come before that, and nothing should flash.
        delay(200)
        showsSkeleton = true
    }
    val scroll = rememberScrollState()
    Column(Modifier.fillMaxSize().background(Theme.colors.background)) {
        val isScrolled by remember { derivedStateOf { scroll.value > 120 } }
        val isTitleShown = isScrolled || (detail == null && !isLoading)
        Bar(detail, detail?.parent?.name ?: title, isTitleShown, onBack) { editor = it }
        Refreshable(load, Modifier.weight(1f)) {
            val problem = page.problem
            if (detail != null) {
                Column(Modifier.fillMaxSize().verticalScroll(scroll).padding(bottom = 24.dp)) {
                    if (problem != null) RefreshProblem(problem, retry = load)
                    Content(detail, locations, changes) { editor = it }
                }
            } else if (problem != null) {
                LoadingFailed(problem, retry = load)
            } else {
                ParentSkeleton(title, showsSkeleton)
            }
        }
        ChangeConfirmation(changes)
        if (detail != null || isLoading) {
            Actions(
                detail,
                Modifier.navigationBarsPadding().alpha(if (isLoading && showsSkeleton) 0.5f else 1f),
                onTakeOut = {
                    if (detail != null) {
                        val only = LotChoice.only(detail.products)
                        if (only != null) changes.use(only.id) else editor = Editor.Choose(detail.products)
                    }
                },
                onPutIn = { if (detail != null) editor = Editor.Add(detail) },
            )
        }
    }

    val close = { editor = null }
    when (val current = editor) {
        null -> {}
        is Editor.Parent -> ParentEditor(api, model, current.parent, locations, close)
        is Editor.Edit -> ProductEditor(api, model, current.product, close)
        is Editor.Add -> AddStockSheet(current.detail, locations, model, changes, close)
        is Editor.Choose -> LotChooserSheet(current.products, locations, close) { changes.use(it.id) }
        is Editor.Correct -> CorrectCountSheet(current.lot, current.name, model, changes, close)
        is Editor.Move -> MoveSheet(current.lot, current.name, locations, model, changes, close)
        is Editor.Merge -> MergeSheet(api, model, current.parent, close) { merged ->
            close()
            onMerged(merged)
        }
    }
}

// The bars

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Bar(
    detail: ParentDetail?,
    title: String,
    isTitleShown: Boolean,
    onBack: () -> Unit,
    onEdit: (Editor) -> Unit,
) {
    var isOpen by remember { mutableStateOf(false) }
    TopAppBar(
        title = {
            AnimatedVisibility(isTitleShown, enter = fadeIn(), exit = fadeOut()) {
                Text(title, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        },
        navigationIcon = { IconAction(R.drawable.ic_arrow_back, "Back", onBack) },
        actions = {
            if (detail != null) {
                Box {
                    IconAction(R.drawable.ic_more_vert, "More", { isOpen = true })
                    DropdownMenu(isOpen, { isOpen = false }) {
                        fun choose(editor: Editor): () -> Unit = {
                            isOpen = false
                            onEdit(editor)
                        }
                        DropdownMenuItem(
                            { Text("Edit ${detail.parent.name}") },
                            choose(Editor.Parent(detail.parent)),
                            leadingIcon = { Icon(painterResource(R.drawable.ic_edit), null) },
                        )
                        DropdownMenuItem(
                            { Text("Merge into another…") },
                            choose(Editor.Merge(detail.parent)),
                            leadingIcon = { Icon(painterResource(R.drawable.ic_merge), null) },
                        )
                        if (detail.products.isNotEmpty()) {
                            HorizontalDivider()
                            Text(
                                "Edit product",
                                Modifier.padding(horizontal = 12.dp, vertical = 8.dp),
                                color = Theme.colors.secondary,
                                style = MaterialTheme.typography.labelLarge,
                            )
                        }
                        for (product in detail.products) {
                            DropdownMenuItem({ Text(StockText.name(product)) }, choose(Editor.Edit(product)))
                        }
                    }
                }
            }
        },
        colors = plainTopBarColors(),
    )
}

/** There from the start, as they would pop in otherwise. Until the content has come they do nothing. */
@Composable
private fun Actions(detail: ParentDetail?, modifier: Modifier, onTakeOut: () -> Unit, onPutIn: () -> Unit) {
    val lots = LotChoice.all(detail?.products.orEmpty())
    Row(
        modifier.fillMaxWidth().padding(horizontal = 20.dp, vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Button(onTakeOut, Modifier.weight(1f).heightIn(min = 60.dp), enabled = detail == null || lots.isNotEmpty()) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Text("Take out", style = MaterialTheme.typography.titleMedium)
                Text(
                    if (detail == null) " " else takeOutHint(lots),
                    style = MaterialTheme.typography.labelMedium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        FilledTonalIconButton(onPutIn, Modifier.size(60.dp), enabled = detail?.products?.isEmpty() != true) {
            Icon(painterResource(R.drawable.ic_add), "Put one more in")
        }
    }
}

/** The page before its content has come: the name, and grey shapes where the rest will be. */
@Composable
private fun ParentSkeleton(name: String, isShown: Boolean) {
    val pulse = rememberInfiniteTransition(label = "skeleton")
    val strength by pulse.animateFloat(
        1f,
        0.55f,
        infiniteRepeatable(tween(800), RepeatMode.Reverse),
        label = "strength",
    )
    Column(
        Modifier
            .fillMaxSize()
            .padding(horizontal = 20.dp)
            .clearAndSetSemantics { contentDescription = "Loading $name" },
    ) {
        Text(name, style = Theme.wide(32.sp))
        if (isShown) {
            Column(Modifier.graphicsLayer { alpha = strength }) {
                Block(210, 14, Modifier.padding(top = 8.dp))
                Block(90, 14, Modifier.padding(top = 8.dp))
                Row(
                    Modifier.padding(top = 24.dp, bottom = 4.dp),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.Bottom,
                ) {
                    Block(52, 46, Modifier.padding(end = 16.dp))
                    repeat(3) { Block(34, 52) }
                }
                Box(Modifier.fillMaxWidth().height(3.dp).background(Theme.colors.fill))
                repeat(2) {
                    Row(
                        Modifier.padding(top = 32.dp),
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                        verticalAlignment = Alignment.Bottom,
                    ) {
                        Block(30, 44)
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Block(180, 16)
                            Block(50, 14)
                        }
                    }
                    Block(150, 14, Modifier.padding(start = 42.dp, top = 24.dp))
                }
            }
        }
    }
}

@Composable
private fun Block(width: Int, height: Int, modifier: Modifier = Modifier) {
    Box(modifier.size(width.dp, height.dp).background(Theme.colors.fill, RoundedCornerShape(5.dp)))
}

private fun takeOutHint(lots: List<LotChoice>): String {
    val first = lots.firstOrNull() ?: return "None at home"
    if (lots.size > 1) return "Choose which one"
    val date = first.lot.expiresOn ?: return StockText.name(first.product)
    return "Expires ${date.text(DateStyle.DAY)}"
}

// The page

@Composable
private fun Content(
    detail: ParentDetail,
    locations: List<Location>,
    changes: StockChanges,
    onEdit: (Editor) -> Unit,
) {
    Column(Modifier.padding(horizontal = 20.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(detail.parent.name, Modifier.semantics { heading() }, style = Theme.wide(32.sp))
        Text(
            StockText.parentLabel(detail.products),
            color = Theme.colors.secondary,
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.SemiBold,
        )
        val total = StockText.totalSize(detail.products)
        if (total != null && detail.parent.count > 1) {
            Text(
                "${StockText.size(total)} in total",
                color = Theme.colors.secondary,
                style = MaterialTheme.typography.bodyMedium,
            )
        }
    }
    Shelf(detail.parent, Modifier.padding(top = 18.dp))
    StockText.uncounted(detail.parent)?.let {
        Text(
            it,
            Modifier.padding(start = 20.dp, end = 20.dp, top = 12.dp),
            color = Theme.colors.attention,
            style = MaterialTheme.typography.bodyMedium,
        )
    }
    // Those at home first.
    for (product in detail.products.sortedBy { it.count == 0 }) {
        ProductSection(product, locations, changes, onEdit)
    }
    if (detail.products.isEmpty()) {
        Text(
            "There are no products yet. Scan one to add it here.",
            Modifier.padding(20.dp),
            color = Theme.colors.secondary,
        )
    }
    detail.lastEvent?.let { LastChange(it, Modifier.padding(top = 26.dp)) }
}

@Composable
private fun Shelf(parent: ParentSummary, modifier: Modifier = Modifier) {
    // Under large text the number needs the shelf for itself.
    val isStacked = isTextLarge
    val minimum = parent.minimum?.let(StockText::minimum)
    val label = "${parent.count} at home" + if (minimum == null) "" else ", keep at least $minimum"
    BoxWithConstraints(modifier.padding(start = 20.dp).clearAndSetSemantics { contentDescription = label }) {
        val digits = "${parent.count}".length
        val countWidth = if (isStacked) 0f else max(70f, digits * 46 * LocalDensity.current.fontScale + 8)
        val start = if (isStacked) 0f else countWidth + 4
        val width = max(0f, maxWidth.value - 20 - start)
        val line = remember(parent, width) { ShelfLine(parent, width, scale = 1.85f, smallest = 1f) }
        val mark = parent.minimum
            ?.takeIf { it.unit == Minimum.Unit.ITEMS }
            ?.let { line.end(it.value.toInt()) }
            ?.let { it + start }
        val count = @Composable { countModifier: Modifier ->
            RollingCount(parent.count, Theme.wide(60.sp).copy(lineHeight = 60.sp), countModifier)
        }
        Column {
            if (isStacked) {
                count(Modifier)
                ShelfLineView(line, labelLeads = false)
            } else {
                Row(
                    Modifier.heightIn(min = 64.dp),
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                    verticalAlignment = Alignment.Bottom,
                ) {
                    count(Modifier.widthIn(min = countWidth.dp))
                    ShelfLineView(line, labelLeads = false)
                }
            }
            ShelfBoard()
            MinimumMark(minimum, mark.takeIf { !isStacked }, isStacked, Modifier.padding(end = 20.dp))
        }
    }
}

/**
 * "at home" and "Keep at least 4" under the shelf, with a tick below the fourth package.
 *
 * @param mark In dp from the start of the shelf. Null if the package is not drawn.
 */
@Composable
private fun MinimumMark(minimum: String?, mark: Float?, isStacked: Boolean, modifier: Modifier = Modifier) {
    val home = @Composable {
        Text("at home", color = Theme.colors.secondary, style = MaterialTheme.typography.bodyMedium)
    }
    val keep = @Composable {
        if (minimum != null) {
            Text(
                "Keep at least $minimum",
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.SemiBold,
            )
        }
    }
    if (isStacked) {
        Column(modifier.padding(top = 7.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            home()
            keep()
        }
        return
    }
    val tick = @Composable {
        if (minimum != null && mark != null) Spacer(Modifier.size(2.dp, 12.dp).background(Theme.colors.ink))
    }
    // The text stands before the tick if there is room, otherwise after it.
    Layout(listOf(home, keep, tick), modifier.fillMaxWidth()) { (homes, keeps, ticks), constraints ->
        val loose = Constraints(maxWidth = constraints.maxWidth)
        val homeText = homes.first().measure(loose)
        val keepText = keeps.firstOrNull()?.measure(loose)
        val tickLine = ticks.firstOrNull()?.measure(loose)
        val top = 7.dp.roundToPx()
        val width = constraints.maxWidth
        layout(width, top + max(homeText.height, keepText?.height ?: 0)) {
            homeText.place(0, top)
            if (keepText == null) return@layout
            val end = width - keepText.width
            var x = end
            if (tickLine != null && mark != null) {
                val markX = mark.dp.toPx().roundToInt()
                tickLine.place(markX - tickLine.width, 0)
                x = markX - 8.dp.roundToPx() - keepText.width
                val first = homeText.width + 12.dp.roundToPx()
                if (x < first) x = min(max(markX + 8.dp.roundToPx(), first), end)
            }
            keepText.place(x, top)
        }
    }
}

@Composable
private fun ProductSection(
    product: Product,
    locations: List<Location>,
    changes: StockChanges,
    onEdit: (Editor) -> Unit,
) {
    val art = PackageArt.of(product.info.shape ?: PackageShape.OTHER, product.id)
    val color = if (product.count == 0) Theme.colors.secondary else Theme.colors.ink
    Column(Modifier.padding(top = 12.dp)) {
        Row(
            Modifier
                .fillMaxWidth()
                .clickable(onClickLabel = "Edit the product") { onEdit(Editor.Edit(product)) }
                .heightIn(min = 48.dp)
                .padding(start = 20.dp, end = 20.dp, top = 8.dp, bottom = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(12.dp),
            verticalAlignment = Alignment.Bottom,
        ) {
            Box(Modifier.widthIn(min = 30.dp), contentAlignment = Alignment.BottomCenter) {
                PackageDrawing(art, scale = art.scale(width = 44f, height = 44f, limit = 1.6f))
            }
            Column(Modifier.weight(1f)) {
                Text(
                    StockText.name(product),
                    color = color,
                    style = MaterialTheme.typography.bodyLarge,
                    fontWeight = FontWeight.SemiBold,
                )
                product.info.size?.let {
                    Text(StockText.size(it), color = Theme.colors.secondary, style = MaterialTheme.typography.bodyMedium)
                }
            }
            RollingCount(product.count, Theme.wide(21.sp), color = color)
        }
        Column(Modifier.padding(start = if (isTextLarge) 20.dp else 62.dp, end = 20.dp)) {
            for (choice in LotChoice.all(listOf(product))) {
                val lot = choice.lot
                LotRow(
                    lot,
                    place = StockText.names(listOf(lot.locationId), locations).firstOrNull().orEmpty(),
                    changes,
                    onMove = { onEdit(Editor.Move(lot, StockText.name(product))) },
                    onCorrect = { onEdit(Editor.Correct(lot, StockText.name(product))) },
                )
            }
        }
    }
}

@Composable
private fun LotRow(lot: Lot, place: String, changes: StockChanges, onMove: () -> Unit, onCorrect: () -> Unit) {
    var isOpen by remember { mutableStateOf(false) }
    val label = listOfNotNull("${lot.count}", place, lot.expiresOn?.let { "use by ${it.text(DateStyle.DAY_LONG)}" })
        .joinToString()
    fun discard(count: Int) = changes.perform(EventRequest.Discard(UUID.randomUUID(), lot.id, count))

    HorizontalDivider()
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalAlignment = Alignment.CenterVertically) {
        Box(Modifier.weight(1f)) {
            Row(
                Modifier
                    .fillMaxWidth()
                    .clickable(onClickLabel = "Move, discard or correct the count") { isOpen = true }
                    .semantics { contentDescription = label }
                    .heightIn(min = 48.dp)
                    .padding(vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                LotDetails(lot, place, Modifier.weight(1f).clearAndSetSemantics {})
                Icon(
                    painterResource(R.drawable.ic_more_horiz),
                    null,
                    Modifier.size(20.dp),
                    tint = Theme.colors.secondary,
                )
            }
            DropdownMenu(isOpen, { isOpen = false }) {
                @Composable
                fun Item(title: String, icon: Int, act: () -> Unit) = DropdownMenuItem(
                    { Text(title) },
                    {
                        isOpen = false
                        act()
                    },
                    leadingIcon = { Icon(painterResource(icon), null) },
                    enabled = !changes.isSending,
                )
                Item("Move…", R.drawable.ic_arrow_forward, onMove)
                Item("Discard one", R.drawable.ic_delete) { discard(1) }
                if (lot.count > 1) Item("Discard all ${lot.count}", R.drawable.ic_delete) { discard(lot.count) }
                Item("Correct count…", R.drawable.ic_tag, onCorrect)
            }
        }
        // Not disabled while sending, as it would flash. A second tap does nothing then.
        FilledTonalButton(
            { if (!changes.isSending) changes.use(lot.id) },
            Modifier.widthIn(min = 56.dp).semantics { contentDescription = "Use one, $label" },
            contentPadding = PaddingValues(horizontal = 16.dp),
        ) { Text("Use") }
    }
}

@Composable
private fun LotDetails(lot: Lot, place: String, modifier: Modifier) {
    val style = MaterialTheme.typography.bodyLarge
    FlowRow(
        modifier,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        itemVerticalAlignment = Alignment.CenterVertically,
    ) {
        RollingCount(lot.count, style.copy(fontWeight = FontWeight.SemiBold), Modifier.widthIn(min = 18.dp))
        Text(place, Modifier.widthIn(min = 60.dp), color = Theme.colors.secondary, style = style)
        lot.expiresOn?.let { date ->
            val isExpired = date < LocalDate.now()
            Text(
                "by ${date.text(DateStyle.DAY)}",
                color = if (isExpired) Theme.colors.attention else Theme.colors.ink,
                style = style,
            )
        }
    }
}

@Composable
private fun LastChange(event: StockEvent, modifier: Modifier = Modifier) {
    Column(
        modifier.fillMaxWidth().padding(horizontal = 20.dp).semantics(mergeDescendants = true) {},
        verticalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Text(
            "Last change",
            color = Theme.colors.secondary,
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.SemiBold,
        )
        FlowRow(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
            Text(StockText.sentence(event), Modifier.padding(end = 12.dp))
            Text(
                "${event.userName}, ${event.createdAt.day().text(DateStyle.WEEKDAY)}",
                color = Theme.colors.secondary,
                style = MaterialTheme.typography.bodyMedium,
            )
        }
    }
}
