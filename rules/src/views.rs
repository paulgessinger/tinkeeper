//! What the pages show, in the form of the API (`server/src/tinkeeper/models.py`).

use std::collections::BTreeMap;

use chrono::Days;
use serde::Serialize;
use uuid::Uuid;

use crate::household::Household;
use crate::names::{fold, key};
use crate::refusal::Refusal;
use crate::rows::{
    self, Barcode, Date, Event, EventType, Location, Look, Lot, Minimum, Part, ProductField,
    ProductInfo, Size, Time, Unit,
};
use crate::{barcodes, looks};

const USE_SOON: Days = Days::new(14);
/// How many missing items to draw. Nobody can tell more apart.
const MOST_MISSING: f64 = 10_000.0;

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct ParentRef {
    pub id: Uuid,
    pub name: String,
}

/// How many items of one product to draw on the shelf.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Package {
    pub product_id: Uuid,
    pub shape: String,
    pub look: Option<Look>,
    pub count: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ParentSummary {
    pub id: Uuid,
    pub name: String,
    pub count: i64,
    pub product_count: usize,
    pub minimum: Option<Minimum>,
    pub held: Option<f64>,
    pub uncounted: i64,
    /// Items at home that something was taken out of
    pub started: i64,
    pub total: Option<Size>,
    pub is_low: bool,
    pub default_location_id: Option<Uuid>,
    pub asks_for_expiry: bool,
    pub asks_for_weight: bool,
    pub asks_for_amount: bool,
    pub location_ids: Vec<Uuid>,
    pub next_expiry: Option<Date>,
    pub packages: Vec<Package>,
    pub missing: Option<Package>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Product {
    pub id: Uuid,
    pub parent: ParentRef,
    pub info: ProductInfo,
    pub display_name: String,
    pub edited_fields: Vec<ProductField>,
    pub looked_up: Option<ProductInfo>,
    pub barcodes: Vec<Barcode>,
    pub count: i64,
    /// Not empty ones, earliest expiry date first, none last
    pub lots: Vec<Lot>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ParentProducts {
    pub parent: ParentSummary,
    pub products: Vec<Product>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ProductList {
    pub parents: Vec<ParentProducts>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ParentDetail {
    pub parent: ParentSummary,
    pub products: Vec<Product>,
    pub last_event: Option<EventLine>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct ExpiringLot {
    pub lot_id: Uuid,
    pub product_id: Uuid,
    pub parent: ParentRef,
    pub shape: String,
    pub look: Option<Look>,
    pub expires_on: Date,
    pub weight: Option<i64>,
    pub left: Option<Part>,
    pub count: i64,
}

/// Everything Home shows.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Stock {
    pub parents: Vec<ParentSummary>,
    pub use_soon: Vec<ExpiringLot>,
    pub locations: Vec<Location>,
    pub inbox_count: usize,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Moved {
    pub count: i64,
    pub location: String,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Dated {
    pub count: i64,
    pub expires_on: Option<Date>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Weighed {
    pub count: i64,
    pub weight: Option<i64>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct Measured {
    pub count: i64,
    pub left: Option<Part>,
}

/// An event in the history.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct EventLine {
    pub id: Uuid,
    #[serde(rename = "type")]
    pub kind: EventType,
    pub product_id: Uuid,
    pub product_name: String,
    pub parent: ParentRef,
    pub parent_deleted: bool,
    pub delta: i64,
    pub moved: Option<Moved>,
    pub dated: Option<Dated>,
    pub weighed: Option<Weighed>,
    pub measured: Option<Measured>,
    pub weight: Option<i64>,
    pub amount: Option<Part>,
    pub left: Option<Part>,
    pub user_name: String,
    /// When somebody made it, not when it arrived
    pub created_at: Time,
    pub undoes: Option<Uuid>,
    pub undone_by: Option<Uuid>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct EventResult {
    pub event: EventLine,
    pub replayed: bool,
    pub lots: Vec<Lot>,
    pub parent: ParentSummary,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct History {
    pub events: Vec<EventLine>,
    pub next_before: Option<Uuid>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct InboxLine {
    pub id: Uuid,
    pub code: String,
    pub scans: i64,
    pub location_id: Option<Uuid>,
    pub expires_on: Option<Date>,
    pub info: Option<ProductInfo>,
    pub user_name: String,
    pub created_at: Time,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum LookupStatus {
    Known,
    Found,
    NotFound,
    ShopInternal,
    /// There is no record yet. Ask the source, or say that it cannot be asked now.
    Unavailable,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
pub struct BarcodeLookup {
    pub code: String,
    pub status: LookupStatus,
    pub items_per_scan: i64,
    pub product: Option<Product>,
    pub info: Option<ProductInfo>,
    pub suggested_parent: Option<ParentRef>,
}

type LotsOf<'a> = BTreeMap<Uuid, Vec<&'a Lot>>;

impl Household {
    pub fn stock(&self, today: Date) -> Stock {
        let mut shelves = self.shelves(|_| true);
        shelves.retain(|shelf| shelf.parent.count > 0 || shelf.parent.minimum.is_some());
        let last_day = today + USE_SOON;
        let mut use_soon = Vec::new();
        for product in shelves.iter().flat_map(|shelf| &shelf.products) {
            for lot in &product.lots {
                let Some(expires_on) = lot.expires_on.filter(|date| *date <= last_day) else {
                    continue;
                };
                let Package { shape, look, .. } = package(product, lot.count);
                use_soon.push(ExpiringLot {
                    lot_id: lot.id,
                    product_id: product.id,
                    parent: product.parent.clone(),
                    shape,
                    look,
                    expires_on,
                    weight: lot.weight,
                    left: lot.left,
                    count: lot.count,
                });
            }
        }
        // Sorting keeps the order of the parents for lots with the same date.
        use_soon.sort_by_key(|lot| lot.expires_on);
        let mut locations: Vec<_> = self.locations.values().cloned().collect();
        locations.sort_by_cached_key(|location| (fold(&location.name), location.id));
        Stock {
            parents: shelves.into_iter().map(|shelf| shelf.parent).collect(),
            use_soon,
            locations,
            inbox_count: self.inbox.values().filter(|item| item.is_waiting()).count(),
        }
    }

    /// Also what Home hides.
    pub fn list_products(&self) -> ProductList {
        ProductList { parents: self.shelves(|_| true) }
    }

    /// By their name, or the name or brand of their products, also without stock. An empty query
    /// returns all of them.
    pub fn search_parents(&self, query: &str) -> Vec<ParentSummary> {
        let wanted = fold(query.trim());
        let has_it = |product: &Product| {
            let brand = product.info.brand.as_deref().unwrap_or_default();
            fold(&format!("{brand} {}", product.display_name)).contains(&wanted)
        };
        self.shelves(|_| true)
            .into_iter()
            .filter(|shelf| {
                fold(&shelf.parent.name).contains(&wanted) || shelf.products.iter().any(has_it)
            })
            .map(|shelf| shelf.parent)
            .collect()
    }

    pub fn parent_detail(&self, id: Uuid) -> Result<ParentDetail, Refusal> {
        let ParentProducts { parent, products } = self.shelf(id)?;
        let here = |event: &&Event| products.iter().any(|product| product.id == event.product_id);
        let last = self.visible_events().filter(here).max_by_key(|event| place(event));
        let last_event = last.map(|event| self.event_line(event));
        Ok(ParentDetail { parent, products, last_event })
    }

    /// A product that was not deleted.
    pub fn product(&self, id: Uuid) -> Option<Product> {
        self.live_product(id).and_then(|_| self.product_or_deleted(id))
    }

    /// Only the history shows those that were deleted.
    pub fn product_or_deleted(&self, id: Uuid) -> Option<Product> {
        let product = self.products.get(&id)?;
        Some(self.product_view(product, &self.lots_of(|lot| lot.product_id == id)))
    }

    /// One line of the history.
    pub fn event(&self, id: Uuid) -> Option<EventLine> {
        self.events.get(&id).map(|event| self.event_line(event))
    }

    /// Newest first, by the time somebody made the change. Late ones that had nothing left to
    /// change are left out.
    pub fn history(&self, before: Option<Uuid>, limit: usize) -> Result<History, Refusal> {
        let before = match before {
            Some(id) => {
                let event = self.events.get(&id).ok_or_else(|| Refusal::not_found("change"))?;
                Some(place(event))
            }
            None => None,
        };
        let is_before = |event: &&Event| before.is_none_or(|before| place(event) < before);
        let mut found: Vec<_> = self.visible_events().filter(is_before).collect();
        found.sort_by_key(|event| std::cmp::Reverse(place(event)));
        let has_more = found.len() > limit;
        found.truncate(limit);
        Ok(History {
            next_before: found.last().filter(|_| has_more).map(|event| event.id),
            events: found.into_iter().map(|event| self.event_line(event)).collect(),
        })
    }

    /// None if the command did nothing, or was something else than a change of the stock.
    pub fn event_result(&self, id: Uuid, replayed: bool) -> Option<EventResult> {
        let event = self.events.get(&id)?;
        let line = self.event_line(event);
        let lots = event.changes.iter().filter_map(|change| self.lots.get(&change.lot_id));
        let lots: Vec<_> = lots.cloned().collect();
        let parent = self.shelf(line.parent.id).map(|shelf| shelf.parent).unwrap_or_else(|_| {
            // Sent again after its parent product was deleted. It was stored, so that is no error.
            ParentSummary {
                id: line.parent.id,
                name: line.parent.name.clone(),
                count: 0,
                product_count: 0,
                minimum: None,
                held: None,
                uncounted: 0,
                started: 0,
                total: None,
                is_low: false,
                default_location_id: lots.first().map(|lot| lot.location_id),
                asks_for_expiry: false,
                asks_for_weight: false,
                asks_for_amount: false,
                location_ids: Vec::new(),
                next_expiry: None,
                packages: Vec::new(),
                missing: None,
            }
        });
        Some(EventResult { event: line, replayed, lots, parent })
    }

    /// Oldest first.
    pub fn list_inbox(&self) -> Vec<InboxLine> {
        let mut waiting: Vec<_> = self.inbox.values().filter(|item| item.is_waiting()).collect();
        waiting.sort_by_key(|item| (item.created_at, item.id));
        waiting.into_iter().map(|item| self.inbox_line(item)).collect()
    }

    /// Also if it was sorted out or discarded by now.
    pub fn inbox_item(&self, id: Uuid) -> Option<InboxLine> {
        self.inbox.get(&id).map(|item| self.inbox_line(item))
    }

    fn inbox_line(&self, item: &rows::InboxItem) -> InboxLine {
        InboxLine {
            id: item.id,
            code: item.code.clone(),
            scans: item.scans,
            location_id: item.location_id,
            expires_on: item.expires_on,
            info: self.records.get(&item.code).and_then(|record| record.info.clone()),
            user_name: self.user_name(item.user_id),
            created_at: item.created_at,
        }
    }

    /// Only from what is known here.
    pub fn look_up(&self, code: &str) -> Result<BarcodeLookup, Refusal> {
        let code = barcodes::normalise(code)?;
        let mut answer = BarcodeLookup {
            status: LookupStatus::Unavailable,
            items_per_scan: 1,
            product: None,
            info: None,
            suggested_parent: None,
            code,
        };
        if barcodes::is_shop_internal(&answer.code) {
            answer.status = LookupStatus::ShopInternal;
            // Only a line of a receipt comes with a record of one, to add the product without the barcode.
            let info = self.records.get(&answer.code).and_then(|record| record.info.as_ref());
            answer.suggested_parent = info.and_then(|info| self.suggest_parent(info));
        } else if let Some(product) = self.owner(&answer.code).and_then(|id| self.product(id)) {
            answer.status = LookupStatus::Known;
            let mut known = product.barcodes.iter().filter(|barcode| barcode.code == answer.code);
            answer.items_per_scan = known.next().map_or(1, |barcode| barcode.items_per_scan);
            answer.product = Some(product);
        } else if let Some(record) = self.records.get(&answer.code) {
            let info = record.info.as_ref().filter(|info| **info != ProductInfo::default());
            answer.suggested_parent = info.and_then(|info| self.suggest_parent(info));
            answer.info = info.cloned();
            answer.status =
                if info.is_some() { LookupStatus::Found } else { LookupStatus::NotFound };
        }
        Ok(answer)
    }

    /// Only a clear match, because a wrong suggestion is easily accepted.
    fn suggest_parent(&self, info: &ProductInfo) -> Option<ParentRef> {
        let live = |parent: &&rows::Parent| parent.deleted_at.is_none();
        let reference =
            |parent: &rows::Parent| ParentRef { id: parent.id, name: parent.name.clone() };
        let categories = info.categories.as_deref().unwrap_or_default();
        // The product's name first, then the most specific category.
        for name in info.name.iter().chain(categories.iter().rev()) {
            let same = |parent: &&rows::Parent| key(&parent.name) == key(name);
            if let Some(parent) = self.parents.values().filter(live).find(same) {
                return Some(reference(parent));
            }
        }
        // The last category alone says too little: spaghetti and penne can both end with
        // "Dry durum wheat pasta". Short lists end with something as wide as "Beverages".
        if categories.len() < 3 {
            return None;
        }
        let mut alike = self
            .products
            .values()
            .filter(|product| product.deleted_at.is_none())
            .filter(|product| {
                let theirs = self.info(product).categories.unwrap_or_default();
                last_two(&theirs) == last_two(categories)
            })
            .map(|product| product.parent_id);
        let first = alike.next()?;
        if alike.any(|other| other != first) {
            return None;
        }
        self.parents.get(&first).map(reference)
    }

    fn shelf(&self, id: Uuid) -> Result<ParentProducts, Refusal> {
        let shelf = self.shelves(|parent| parent.id == id).pop();
        shelf.ok_or_else(|| Refusal::not_found("parent product"))
    }

    /// Parents by name, each with all its products.
    fn shelves(&self, is_wanted: impl Fn(&rows::Parent) -> bool) -> Vec<ParentProducts> {
        let live = self.parents.values().filter(|parent| parent.deleted_at.is_none());
        let mut parents: Vec<_> = live.filter(|parent| is_wanted(parent)).collect();
        parents.sort_by_cached_key(|parent| (fold(&parent.name), parent.id));

        let lots_of = self.lots_of(|_| true);
        let mut children: Vec<_> = self
            .products
            .values()
            .filter(|p| p.deleted_at.is_none() && parents.iter().any(|q| q.id == p.parent_id))
            .collect();
        children.sort_by_key(|product| (product.created_at, product.id));
        let mut products_of: BTreeMap<Uuid, Vec<Product>> = BTreeMap::new();
        for product in children {
            let view = self.product_view(product, &lots_of);
            products_of.entry(product.parent_id).or_default().push(view);
        }
        parents
            .into_iter()
            .map(|parent| {
                let products = products_of.remove(&parent.id).unwrap_or_default();
                ParentProducts { parent: summary(parent, &products), products }
            })
            .collect()
    }

    fn lots_of(&self, is_wanted: impl Fn(&Lot) -> bool) -> LotsOf<'_> {
        let mut lots_of = LotsOf::new();
        for lot in self.lots.values().filter(|lot| lot.count > 0 && is_wanted(lot)) {
            lots_of.entry(lot.product_id).or_default().push(lot);
        }
        for lots in lots_of.values_mut() {
            // Of those with the same date, what was started is to be used first.
            lots.sort_by_key(|lot| {
                (lot.expires_on.is_none(), lot.expires_on, lot.left.is_none(), lot.left, lot.id)
            });
        }
        lots_of
    }

    fn product_view(&self, product: &rows::Product, lots_of: &LotsOf<'_>) -> Product {
        let lots: Vec<Lot> =
            lots_of.get(&product.id).into_iter().flatten().map(|lot| (*lot).clone()).collect();
        let is_edited =
            |field: &ProductField| product.edits.has(*field) || product.cleared.contains(field);
        let info = self.info(product);
        let parent = self.parent_ref(product.parent_id);
        Product {
            id: product.id,
            display_name: info.name.clone().unwrap_or_else(|| parent.name.clone()),
            parent,
            info,
            edited_fields: ProductField::ALL.into_iter().filter(is_edited).collect(),
            looked_up: self.looked_up(product).cloned(),
            barcodes: product.barcodes.clone(),
            count: lots.iter().map(|lot| lot.count).sum(),
            lots,
        }
    }

    fn parent_ref(&self, id: Uuid) -> ParentRef {
        let name = self.parents.get(&id).map(|parent| parent.name.clone()).unwrap_or_default();
        ParentRef { id, name }
    }

    fn user_name(&self, id: Uuid) -> String {
        self.users.get(&id).map(|user| user.name.clone()).unwrap_or_default()
    }

    fn visible_events(&self) -> impl Iterator<Item = &Event> {
        self.events.values().filter(|event| !event.changes.is_empty())
    }

    fn event_line(&self, event: &Event) -> EventLine {
        let undone = event.undoes.and_then(|id| self.events.get(&id));
        let kind = undone.map_or(event.kind, |undone| undone.kind);
        // Two lots change if items get another location, date or weight. The positive change says
        // what they have now. So it does if a part was taken out of an item, unless that was the
        // rest of it. All other events are about one lot, unless items were moved meanwhile.
        let has_two = kind.is_transfer()
            || event.amount.is_some() && event.changes.iter().any(|change| change.delta > 0);
        let shown = event.changes.iter().filter(|change| !has_two || change.delta > 0);
        let count = shown.clone().map(|change| change.delta).sum();
        let lot = shown.clone().find_map(|change| self.lots.get(&change.lot_id));
        let of = |wanted: EventType| lot.filter(|_| kind == wanted);
        let product = self.products.get(&event.product_id);
        let parent = product.map(|product| product.parent_id).unwrap_or_default();
        EventLine {
            id: event.id,
            kind: event.kind,
            product_id: event.product_id,
            product_name: product.map(|product| self.full_name(product)).unwrap_or_default(),
            parent: self.parent_ref(parent),
            parent_deleted: self.parents.get(&parent).is_none_or(|p| p.deleted_at.is_some()),
            delta: event.changes.iter().map(|change| change.delta).sum(),
            moved: of(EventType::Move).map(|lot| {
                let place = self.locations.get(&lot.location_id);
                Moved { count, location: place.map(|p| p.name.clone()).unwrap_or_default() }
            }),
            dated: of(EventType::SetExpiry).map(|lot| Dated { count, expires_on: lot.expires_on }),
            weighed: of(EventType::SetWeight).map(|lot| Weighed { count, weight: lot.weight }),
            measured: of(EventType::SetLeft).map(|lot| Measured { count, left: lot.left }),
            weight: lot.filter(|_| !kind.is_transfer()).and_then(|lot| lot.weight),
            amount: event.amount,
            left: lot
                .filter(|_| !kind.is_transfer() && (has_two || event.amount.is_none()))
                .and_then(|lot| lot.left),
            user_name: self.user_name(event.user_id),
            created_at: event.made_at,
            undoes: event.undoes,
            undone_by: self.events.values().find(|e| e.undoes == Some(event.id)).map(|e| e.id),
        }
    }

    /// With the brand in front, unless the name starts with it already.
    fn full_name(&self, product: &rows::Product) -> String {
        let name = self.display_name(product);
        match self.info(product).brand {
            Some(brand) if !key(&name).starts_with(&key(&brand)) => format!("{brand} {name}"),
            _ => name,
        }
    }
}

fn last_two(categories: &[String]) -> &[String] {
    &categories[categories.len().saturating_sub(2)..]
}

/// Where an event is in the history. Of those made at the same time, the last to arrive is newer.
fn place(event: &Event) -> (Time, i64, Uuid) {
    (event.made_at, event.change, event.id)
}

fn summary(parent: &rows::Parent, products: &[Product]) -> ParentSummary {
    let children: Vec<_> = products.iter().filter(|product| product.count > 0).collect();
    let held_lots = || children.iter().flat_map(|product| &product.lots);
    let (mut held, mut uncounted, mut missing) = (None, 0, None);
    if let Some(minimum) = parent.minimum {
        let mut amount = 0.0;
        for product in &children {
            for lot in &product.lots {
                match amount_of(product, Some(lot), minimum.unit) {
                    Some(one) => amount += lot.count as f64 * one,
                    None => uncounted += lot.count,
                }
            }
        }
        held = Some(amount);
        // Sizes are not always exact in binary, such as three times 0.1 g.
        let lacking = minimum.value - amount;
        if lacking > 1e-6 {
            let all: Vec<_> = products.iter().collect();
            let candidates = if children.is_empty() { &all } else { &children };
            missing = Some(missing_package(candidates, parent.id, minimum.unit, lacking));
        }
    }
    let mut location_ids: Vec<_> = held_lots().map(|lot| lot.location_id).collect();
    location_ids.sort_unstable();
    location_ids.dedup();
    ParentSummary {
        id: parent.id,
        name: parent.name.clone(),
        count: children.iter().map(|product| product.count).sum(),
        product_count: products.len(),
        minimum: parent.minimum,
        held,
        uncounted,
        started: held_lots().filter(|lot| lot.left.is_some()).map(|lot| lot.count).sum(),
        total: total(&children),
        is_low: missing.is_some(),
        default_location_id: parent.default_location_id,
        asks_for_expiry: parent.asks_for_expiry,
        asks_for_weight: parent.asks_for_weight,
        asks_for_amount: parent.asks_for_amount,
        location_ids,
        next_expiry: held_lots().filter_map(|lot| lot.expires_on).min(),
        packages: children.iter().map(|product| package(product, product.count)).collect(),
        missing,
    }
}

/// What one item counts towards a minimum. None if it cannot be counted.
fn amount_of(product: &Product, lot: Option<&Lot>, unit: Unit) -> Option<f64> {
    if unit == Unit::Items {
        return Some(1.0);
    }
    if let Some(left) = lot.and_then(|lot| lot.left) {
        return (left.unit == unit).then_some(left.value as f64);
    }
    full_amount(product, lot, unit)
}

/// The same for one that nothing was taken out of.
fn full_amount(product: &Product, lot: Option<&Lot>, unit: Unit) -> Option<f64> {
    if unit == Unit::Items {
        return Some(1.0);
    }
    if let (Unit::Gram, Some(weight)) = (unit, lot.and_then(|lot| lot.weight)) {
        return Some(weight as f64);
    }
    product.info.size.filter(|size| size.unit == unit).map(|size| size.value)
}

/// The average of the items at home that count, because their weights can differ. As they were
/// bought: whoever buys more gets full ones.
fn usual_amount(product: &Product, unit: Unit) -> Option<f64> {
    let (mut sum, mut count) = (0.0, 0);
    for lot in &product.lots {
        if let Some(amount) = full_amount(product, Some(lot), unit) {
            sum += lot.count as f64 * amount;
            count += lot.count;
        }
    }
    if count == 0 { full_amount(product, None, unit) } else { Some(sum / count as f64) }
}

/// Only if it is known for every item, in the same unit.
fn total(stocked: &[&Product]) -> Option<Size> {
    let mut total: Option<Size> = None;
    for product in stocked {
        for lot in &product.lots {
            let weight = lot.weight.map(|weight| Size { value: weight as f64, unit: Unit::Gram });
            let size = lot.left.map(Size::from).or(weight).or(product.info.size)?;
            let sum = total.get_or_insert(Size { value: 0.0, unit: size.unit });
            if sum.unit != size.unit {
                return None;
            }
            sum.value += lot.count as f64 * size.value;
        }
    }
    // Sizes have no upper limit, so their sum can be too large for a number.
    total.filter(|total| total.value.is_finite())
}

/// As many of the last product as would fill up the minimum.
fn missing_package(candidates: &[&Product], parent_id: Uuid, unit: Unit, lacking: f64) -> Package {
    let model =
        candidates.iter().rev().find_map(|product| Some((product, usual_amount(product, unit)?)));
    if let Some((product, amount)) = model {
        let count = ((lacking / amount).min(MOST_MISSING) - 1e-6).ceil().max(1.0);
        return package(product, count as i64);
    }
    let count = if unit == Unit::Items { lacking.ceil() as i64 } else { 1 };
    match candidates.last() {
        Some(last) => package(last, count),
        // Without any product, the parent's id still gives a stable look.
        None => Package { product_id: parent_id, shape: looks::NO_SHAPE.into(), look: None, count },
    }
}

fn package(product: &Product, count: i64) -> Package {
    let shape = product.info.shape.clone().unwrap_or_else(|| looks::NO_SHAPE.into());
    Package { product_id: product.id, shape, look: product.info.look.clone(), count }
}
