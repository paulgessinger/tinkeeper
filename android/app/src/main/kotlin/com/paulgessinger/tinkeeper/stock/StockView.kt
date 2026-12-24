package com.paulgessinger.tinkeeper.stock

import android.content.Context
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextField
import androidx.compose.material3.TextFieldDefaults
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.minimumInteractiveComponentSize
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.core.content.edit
import com.paulgessinger.tinkeeper.R
import com.paulgessinger.tinkeeper.api.ApiException
import com.paulgessinger.tinkeeper.api.ExpiringLot
import com.paulgessinger.tinkeeper.api.ParentDetail
import com.paulgessinger.tinkeeper.api.ParentSummary
import com.paulgessinger.tinkeeper.api.Stock
import com.paulgessinger.tinkeeper.api.TinkeeperApi
import com.paulgessinger.tinkeeper.app.AppModel
import com.paulgessinger.tinkeeper.app.PageLoader
import com.paulgessinger.tinkeeper.design.DateStyle
import com.paulgessinger.tinkeeper.design.IconAction
import com.paulgessinger.tinkeeper.design.LoadingFailed
import com.paulgessinger.tinkeeper.design.NothingFound
import com.paulgessinger.tinkeeper.design.PackageArt
import com.paulgessinger.tinkeeper.design.PackageDrawing
import com.paulgessinger.tinkeeper.design.PageState
import com.paulgessinger.tinkeeper.design.PageTitle
import com.paulgessinger.tinkeeper.design.Placeholder
import com.paulgessinger.tinkeeper.design.RefreshProblem
import com.paulgessinger.tinkeeper.design.Refreshable
import com.paulgessinger.tinkeeper.design.ShelfBoard
import com.paulgessinger.tinkeeper.design.Skeleton
import com.paulgessinger.tinkeeper.design.SkeletonBlock
import com.paulgessinger.tinkeeper.design.SkeletonFade
import com.paulgessinger.tinkeeper.design.Theme
import com.paulgessinger.tinkeeper.design.containsLoosely
import com.paulgessinger.tinkeeper.design.plainTopBarColors
import com.paulgessinger.tinkeeper.design.text
import java.util.UUID
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

/** What Home remembers while another page is open. */
class StockPage(private val api: TinkeeperApi, private val model: AppModel) {
    val stock = PageLoader<Stock>(model)
    val found = PageLoader<List<ParentSummary>>(model)
    var filter by mutableStateOf<StockList.Filter>(StockList.Filter.All)
    var query by mutableStateOf("")
    var isSearching by mutableStateOf(false)

    /** Which list was last on the screen. */
    var shown: Pair<Boolean, StockList.Order>? = null

    val trimmedQuery: String get() = query.trim()

    suspend fun load() {
        stock.load { api.stock() }
        stock.value?.let { filter = StockList.valid(filter, it) }
    }

    suspend fun search() {
        val query = trimmedQuery
        if (query.isEmpty()) return found.clear()
        delay(250)
        found.load { api.parents(query) }
    }

    fun endSearch() {
        isSearching = false
        query = ""
    }

    /** What is already here answers at once, the server adds what is not in stock. */
    fun results(stock: Stock, order: StockList.Order): List<ParentSummary> {
        val parents = found.value ?: stock.parents.filter { it.name.containsLoosely(trimmedQuery) }
        return StockList.sorted(parents, order)
    }
}

/** A swipe that needs an answer first. */
private sealed interface Question {
    data class TakeOut(val detail: ParentDetail) : Question
    data class PutIn(val detail: ParentDetail) : Question
}

/** Home: everything there is, standing on shelves. */
@Composable
fun StockView(
    api: TinkeeperApi,
    model: AppModel,
    changes: StockChanges,
    page: StockPage,
    onOpen: (id: UUID, name: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val settings = LocalContext.current.let { remember(it) { it.getSharedPreferences("app", Context.MODE_PRIVATE) } }
    var order by remember {
        val saved = settings.getString("stockOrder", null)
        mutableStateOf(StockList.Order.entries.find { it.name == saved } ?: StockList.Order.NAME)
    }
    var question by remember { mutableStateOf<Question?>(null) }
    var isAsking by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()

    LaunchedEffect(model.stockRevision) { page.load() }
    LaunchedEffect(page.trimmedQuery, model.stockRevision) { page.search() }

    /** The list does not know the lots. */
    fun withDetail(parent: ParentSummary, act: (ParentDetail) -> Unit) {
        if (isAsking || changes.isSending) return
        isAsking = true
        scope.launch {
            try {
                act(api.parent(parent.id))
            } catch (error: ApiException) {
                model.report(error)?.let(changes::fail)
            } finally {
                isAsking = false
            }
        }
    }

    /** One item. Asks which if there is a choice, as everywhere. */
    fun takeOut(parent: ParentSummary) = withDetail(parent) { detail ->
        val lot = LotChoice.only(detail.products)
        if (lot != null) {
            changes.use(lot.id)
        } else if (detail.products.any { it.lots.isNotEmpty() }) {
            question = Question.TakeOut(detail)
        } else {
            changes.fail("There is none left.")
            model.stockChanged()
        }
    }

    fun putIn(parent: ParentSummary) = withDetail(parent) { detail ->
        if (detail.products.isEmpty()) {
            changes.fail("“${parent.name}” has no products yet. Scan one to add it.")
        } else {
            question = Question.PutIn(detail)
        }
    }

    Column(modifier.fillMaxSize().background(Theme.colors.background)) {
        if (page.isSearching) {
            SearchBar(page)
        } else {
            HomeBar(
                order,
                onOrder = {
                    order = it
                    settings.edit { putString("stockOrder", it.name) }
                },
                onSearch = { page.isSearching = true },
            )
        }
        Refreshable(page::load, Modifier.weight(1f)) {
            val state = when {
                page.stock.value != null -> PageState.READY
                page.stock.problem != null -> PageState.FAILED
                else -> PageState.LOADING
            }
            SkeletonFade(state) { shown ->
                when (shown) {
                    PageState.LOADING -> Skeleton { StockShapes() }
                    PageState.FAILED -> LoadingFailed(page.stock.problem.orEmpty(), retry = page::load)
                    PageState.READY ->
                        page.stock.value?.let { StockContent(it, page, order, onOpen, ::putIn, ::takeOut) }
                }
            }
        }
    }

    val locations = page.stock.value?.locations.orEmpty()
    when (val current = question) {
        null -> {}
        is Question.TakeOut ->
            LotChooserSheet(current.detail.products, locations, { question = null }) { changes.use(it.id) }
        is Question.PutIn ->
            AddStockSheet(current.detail, locations, model, changes, { question = null })
    }
}

/** Grey shapes in the places of the filters and the shelves. */
@Composable
private fun StockShapes() {
    Column(Modifier.fillMaxSize()) {
        Row(
            Modifier.padding(start = 20.dp, top = 16.dp, bottom = 8.dp),
            horizontalArrangement = Arrangement.spacedBy(7.dp),
        ) {
            for (width in listOf(44, 64, 72, 60)) SkeletonBlock(width, 32)
        }
        repeat(8) { index ->
            Row(
                Modifier.padding(start = 20.dp, end = 20.dp).height(63.dp),
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.Bottom,
            ) {
                Column(
                    Modifier.weight(1f).padding(bottom = 12.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    SkeletonBlock(listOf(120, 90, 140, 100)[index % 4], 16)
                    SkeletonBlock(60, 14)
                }
                repeat(listOf(3, 5, 2, 4)[index % 4]) { SkeletonBlock(15, 36) }
                SkeletonBlock(24, 28, Modifier.padding(start = 10.dp, bottom = 4.dp))
            }
            ShelfBoard(Modifier.padding(start = 20.dp))
        }
    }
}

@Composable
private fun StockContent(
    stock: Stock,
    page: StockPage,
    order: StockList.Order,
    onOpen: (id: UUID, name: String) -> Unit,
    onPutIn: (ParentSummary) -> Unit,
    onTakeOut: (ParentSummary) -> Unit,
) {
    val isHome = page.trimmedQuery.isEmpty()
    val parents = if (isHome) StockList.parents(stock, page.filter, order) else page.results(stock, order)
    val list = rememberLazyListState()
    LaunchedEffect(isHome, order) {
        // Another list starts at its top, but coming back from a product does not move it.
        val shown = isHome to order
        if (page.shown != null && page.shown != shown) list.scrollToItem(0)
        page.shown = shown
    }
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val width = maxWidth.value
        LazyColumn(Modifier.fillMaxSize(), list, contentPadding = PaddingValues(bottom = 24.dp)) {
            page.stock.problem?.let { problem ->
                item("problem") { RefreshProblem(problem, retry = page::load) }
            }
            if (isHome) {
                if (stock.useSoon.isNotEmpty()) {
                    item("soon") { UseSoonShelf(stock.useSoon, onOpen, Modifier.animateItem()) }
                }
                if (stock.inboxCount > 0) {
                    item("inbox") { InboxNote(stock.inboxCount, Modifier.animateItem()) }
                }
                if (parents.isNotEmpty() || page.filter != StockList.Filter.All) {
                    item("filters") { Filters(stock, page, Modifier.animateItem()) }
                }
            } else {
                page.found.problem?.let { problem ->
                    item("search problem") { RefreshProblem(problem, retry = page::search) }
                }
            }
            // One list for both, so that a row found by searching moves up instead of being replaced.
            items(parents, key = { "${it.id}" }) { parent ->
                StockRow(
                    parent,
                    stock.locations,
                    width,
                    onOpen = { onOpen(parent.id, parent.name) },
                    onPutIn = { onPutIn(parent) },
                    onTakeOut = { onTakeOut(parent) },
                    Modifier.animateItem(),
                )
            }
        }
    }
    if (!isHome) {
        // Nothing is said until the server has answered.
        if (page.found.value != null && parents.isEmpty()) NothingFound(page.trimmedQuery)
    } else if (parents.isEmpty() && page.filter == StockList.Filter.All && stock.useSoon.isEmpty()) {
        Placeholder(
            R.drawable.ic_shelves,
            "Nothing at home yet",
            "Scan something to put it on the shelf.",
        )
    }
}

// The bars

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun HomeBar(order: StockList.Order, onOrder: (StockList.Order) -> Unit, onSearch: () -> Unit) {
    var isSorting by remember { mutableStateOf(false) }
    TopAppBar(
        { PageTitle("At home") },
        actions = {
            Box {
                IconAction(R.drawable.ic_sort, "Sort", { isSorting = true })
                DropdownMenu(isSorting, { isSorting = false }) {
                    for (choice in StockList.Order.entries) {
                        DropdownMenuItem(
                            { Text(choice.title) },
                            {
                                onOrder(choice)
                                isSorting = false
                            },
                            Modifier.semantics { selected = choice == order },
                            trailingIcon = {
                                if (choice == order) Icon(painterResource(R.drawable.ic_check), null)
                            },
                        )
                    }
                }
            }
            IconAction(R.drawable.ic_search, "Search", onSearch)
        },
        colors = plainTopBarColors(),
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun SearchBar(page: StockPage) {
    val focus = remember { FocusRequester() }
    val keyboard = LocalSoftwareKeyboardController.current
    // Not when coming back from a result.
    LaunchedEffect(Unit) { if (page.query.isEmpty()) focus.requestFocus() }
    BackHandler { page.endSearch() }
    TopAppBar(
        {
            TextField(
                page.query,
                { page.query = it },
                Modifier.fillMaxWidth().focusRequester(focus),
                textStyle = MaterialTheme.typography.bodyLarge,
                placeholder = { Text("Search all products") },
                trailingIcon = {
                    if (page.query.isNotEmpty()) {
                        IconAction(
                            R.drawable.ic_close,
                            "Clear",
                            {
                                page.query = ""
                                focus.requestFocus()
                            },
                        )
                    }
                },
                keyboardOptions =
                    KeyboardOptions(KeyboardCapitalization.None, autoCorrectEnabled = false, imeAction = ImeAction.Search),
                keyboardActions = KeyboardActions { keyboard?.hide() },
                singleLine = true,
                colors = TextFieldDefaults.colors(
                    focusedContainerColor = Color.Transparent,
                    unfocusedContainerColor = Color.Transparent,
                    focusedIndicatorColor = Color.Transparent,
                    unfocusedIndicatorColor = Color.Transparent,
                ),
            )
        },
        navigationIcon = { IconAction(R.drawable.ic_arrow_back, "Close search", page::endSearch) },
        colors = plainTopBarColors(),
    )
}

// Above the shelves

@Composable
private fun InboxNote(count: Int, modifier: Modifier = Modifier) {
    Row(
        modifier
            .fillMaxWidth()
            .padding(start = 20.dp, end = 20.dp, top = 16.dp)
            .background(Theme.colors.fill, RoundedCornerShape(16.dp))
            .heightIn(min = 48.dp)
            .padding(horizontal = 16.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.spacedBy(12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(painterResource(R.drawable.ic_inbox), null, tint = Theme.colors.tint)
        Text(
            if (count == 1) "1 scanned item waits to be sorted" else "$count scanned items wait to be sorted",
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.Medium,
        )
    }
}

@Composable
private fun Filters(stock: Stock, page: StockPage, modifier: Modifier = Modifier) {
    Row(
        modifier.horizontalScroll(rememberScrollState()).padding(start = 20.dp, end = 20.dp, top = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(7.dp),
    ) {
        Chip("All", StockList.Filter.All, page)
        val low = StockList.lowCount(stock)
        if (low > 0) Chip("Low $low", StockList.Filter.Low, page)
        for (location in StockList.locations(stock)) Chip(location.name, StockList.Filter.At(location.id), page)
    }
}

@Composable
private fun Chip(title: String, filter: StockList.Filter, page: StockPage) {
    val isOn = page.filter == filter
    Text(
        title,
        Modifier
            .minimumInteractiveComponentSize()
            .clip(CircleShape)
            .background(if (isOn) Theme.colors.ink else Theme.colors.fill)
            .selectable(isOn, role = Role.RadioButton) { page.filter = filter }
            .padding(horizontal = 13.dp, vertical = 7.dp),
        color = if (isOn) Theme.colors.background else Theme.colors.ink,
        style = MaterialTheme.typography.labelLarge,
    )
}

/** What to use first, with its date hanging from the shelf. */
@Composable
private fun UseSoonShelf(
    lots: List<ExpiringLot>,
    onOpen: (id: UUID, name: String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val standHeight = 48.dp
    Column(modifier.padding(top = 4.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(
            "Use soon",
            Modifier.padding(horizontal = 20.dp).semantics { heading() },
            color = Theme.colors.secondary,
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.SemiBold,
        )
        Box {
            ShelfBoard(Modifier.padding(top = standHeight))
            Row(Modifier.horizontalScroll(rememberScrollState()).padding(start = 20.dp)) {
                for (lot in lots) {
                    val label = StockText.label(lot)
                    Column(
                        Modifier
                            .width(123.dp * LocalDensity.current.fontScale)
                            .clickable { onOpen(lot.parent.id, lot.parent.name) }
                            .semantics { contentDescription = label },
                    ) {
                        SoonItem(lot, standHeight)
                    }
                }
            }
        }
    }
}

@Composable
private fun SoonItem(lot: ExpiringLot, standHeight: Dp) {
    Column(Modifier.clearAndSetSemantics {}) {
        val art = PackageArt.of(lot.shape, lot.look, lot.productId)
        Box(Modifier.height(standHeight), contentAlignment = Alignment.BottomStart) {
            PackageDrawing(art, scale = art.scale(width = 55f, height = 42f))
        }
        Text(
            lot.expiresOn.text(DateStyle.WEEKDAY),
            Modifier
                .padding(top = 3.dp)
                .background(Theme.tag, RoundedCornerShape(bottomStart = 5.dp, bottomEnd = 5.dp))
                .padding(horizontal = 8.dp, vertical = 2.dp),
            color = Theme.onTag,
            style = MaterialTheme.typography.labelMedium,
            fontWeight = FontWeight.SemiBold,
            maxLines = 1,
        )
        Text(
            lot.parent.name,
            Modifier.padding(top = 4.dp, end = 10.dp),
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.SemiBold,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis,
        )
    }
}
