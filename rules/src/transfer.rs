//! A whole household as one file, for other programs and to put it into an empty household again.
//! `api/export.md` describes the format.
//!
//! Locations go by their names, and what is in stock is with its product, so that the file can be
//! read without knowing anything else. Everything in it gets a new id when it is put back: the
//! household can have had the same things before, and those that were deleted keep their ids.

use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize, Serializer};
use serde_json::Value;
use uuid::Uuid;

use crate::apply::{
    checked_barcode, checked_bought, checked_count, checked_date, checked_edits, checked_minimum,
    checked_name, checked_part, checked_weight,
};
use crate::command::{Bought, sensible};
use crate::connect::{EDITABLE, checked};
use crate::household::Household;
use crate::refusal::Refusal;
use crate::rows::{
    self, Barcode, Date, Event, EventType, InboxItem, Location, Lot, LotChange, LotRef, Minimum,
    Part, Price, ProductField, ProductInfo, Row, Size, Time, Unit, User,
};
use crate::{barcodes, looks, names};

const FORMAT: &str = "tinkeeper-household";
/// Goes up when a file has something in it that an older server would leave out or get wrong.
const VERSION: u32 = 2;

const MOST_OF_A_LOT: i64 = 1_000_000_000;
const MOST_CENTS: i64 = 10_000_000;

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct File {
    pub format: String,
    pub version: u32,
    /// Its name
    #[serde(default)]
    pub household: String,
    #[serde(default)]
    pub exported_at: Option<Time>,
    #[serde(default)]
    pub locations: Vec<Place>,
    #[serde(default)]
    pub parent_products: Vec<Parent>,
    /// Scans that wait to be sorted out, and what became of the others
    #[serde(default)]
    pub inbox: Vec<Scan>,
    /// Everybody who is in the history
    #[serde(default)]
    pub people: Vec<User>,
    #[serde(default)]
    pub receipts: Vec<Receipt>,
    #[serde(default)]
    pub receipt_links: Vec<ReceiptLink>,
    /// Oldest first. The last field, so that it can be written in parts.
    #[serde(default)]
    pub history: Vec<Change>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Place {
    pub name: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Parent {
    pub id: Uuid,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_location: Option<String>,
    #[serde(default)]
    pub asks_for_expiry: bool,
    #[serde(default)]
    pub asks_for_weight: bool,
    #[serde(default)]
    pub asks_for_amount: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum: Option<Minimum>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deleted_at: Option<Time>,
    #[serde(default)]
    pub products: Vec<Product>,
}

/// The first fields are what the app shows, from local edits and Open Food Facts together.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Product {
    pub id: Uuid,
    /// Without one it goes by the name of its parent product.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub brand: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size: Option<Size>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub shape: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub categories: Option<Vec<String>>,
    #[serde(default)]
    pub barcodes: Vec<Barcode>,
    #[serde(default)]
    pub stock: Vec<Stock>,
    /// What of the above somebody has entered. Without it, all of it.
    #[serde(default, serialize_with = "without_nulls")]
    pub edits: Option<ProductInfo>,
    /// What was made empty on purpose
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub cleared: BTreeSet<ProductField>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at: Option<Time>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deleted_at: Option<Time>,
}

/// Identical items
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stock {
    pub count: i64,
    #[serde(flatten)]
    pub of: Which,
}

/// Together with the product, what tells items apart
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Which {
    pub location: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_on: Option<Date>,
    /// Of one item
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grams: Option<i64>,
    /// What is still in one item. None if nothing was taken out of it
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub left: Option<Part>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Scan {
    pub id: Uuid,
    pub code: String,
    pub scans: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub location: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_on: Option<Date>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub person_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at: Option<Time>,
    /// The change that put it in
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub discarded_at: Option<Time>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Change {
    pub id: Uuid,
    #[serde(rename = "type")]
    pub kind: EventType,
    pub made_at: Time,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub arrived_at: Option<Time>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub person_id: Option<Uuid>,
    pub product_id: Uuid,
    #[serde(default)]
    pub changes: Vec<Delta>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub undoes: Option<Uuid>,
    /// What was taken out of one item, or put back into it
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub amount: Option<Part>,
    /// How many items were gone already
    #[serde(default, skip_serializing_if = "is_zero")]
    pub short: i64,
    /// Of one item
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub price: Option<Price>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receipt_line_id: Option<Uuid>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Delta {
    pub delta: i64,
    #[serde(flatten)]
    pub of: Which,
}

/// All amounts are in cents.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Receipt {
    pub id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chain: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub date: Option<Date>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub time: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub number: Option<String>,
    pub currency: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub total: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub person_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at: Option<Time>,
    #[serde(default)]
    pub lines: Vec<ReceiptLine>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReceiptLine {
    pub id: Uuid,
    pub kind: LineKind,
    pub text: String,
    pub amount: i64,
    pub count: i64,
    #[serde(default)]
    pub count_from_deposit: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub unit_price: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub grams: Option<i64>,
    #[serde(default)]
    pub deposit: i64,
    #[serde(default)]
    pub discount: i64,
    #[serde(default)]
    pub not_food: bool,
    /// The change that put it in
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub event_id: Option<Uuid>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LineKind {
    Item,
    Deposit,
    Bag,
}

/// Which product a line of a receipt stands for the next time
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReceiptLink {
    /// Chain and text, as the server compares them
    pub key: String,
    pub product_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<Time>,
}

/// What the rules do not know about
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct About {
    pub household: String,
    pub exported_at: Option<Time>,
    pub receipts: Vec<Receipt>,
    pub receipt_links: Vec<ReceiptLink>,
}

/// What to store. All ids are new.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
pub struct Imported {
    /// The same file was put in with the same `seed` before, and there is nothing to store.
    pub is_repeated: bool,
    /// The number of the household afterwards. Each event has its own, for the order of those made
    /// at the same time.
    pub change: i64,
    /// Only new ones. Each one only refers to those before it.
    pub rows: Vec<Row>,
    pub receipts: Vec<Receipt>,
    pub receipt_links: Vec<ReceiptLink>,
}

fn is_zero(number: &i64) -> bool {
    *number == 0
}

fn without_nulls<S: Serializer>(edits: &Option<ProductInfo>, to: S) -> Result<S::Ok, S::Error> {
    let mut value = serde_json::to_value(edits).map_err(serde::ser::Error::custom)?;
    if let Value::Object(fields) = &mut value {
        fields.retain(|_, value| !value.is_null());
    }
    value.serialize(to)
}

// Out

/// What comes after the history
pub const END: &str = "\n  ]\n}\n";

impl Household {
    /// The whole file. Needs the whole history.
    pub fn export(&self, about: About) -> String {
        let events: Vec<_> = self.events.values().cloned().collect();
        [self.export_start(about), self.export_history(events, true), END.into()].concat()
    }

    /// Everything before the history, which does not have to be there. `export_history` and `END`
    /// have to follow.
    pub fn export_start(&self, about: About) -> String {
        let file = serde_json::to_string_pretty(&self.file(about)).expect("this can be written");
        let start = file.strip_suffix("]\n}").expect("the empty history is at the end");
        start.to_owned()
    }

    /// The next part of the history, with a line for each change. The parts have to be in order.
    pub fn export_history(&self, mut events: Vec<Event>, is_first: bool) -> String {
        events.sort_by_key(|event| (event.made_at, event.change, event.id));
        let mut part = String::new();
        for (index, event) in events.into_iter().enumerate() {
            let change = serde_json::to_string(&self.export_event(&event));
            part.push_str(if is_first && index == 0 { "\n    " } else { ",\n    " });
            part.push_str(&change.expect("this can be written"));
        }
        part
    }

    /// Without the history
    fn file(&self, about: About) -> File {
        let mut parents: Vec<_> = self.parents.values().collect();
        parents.sort_by_key(|it| (it.deleted_at.is_some(), names::fold(&it.name), it.id));
        let mut products_of: BTreeMap<Uuid, Vec<&rows::Product>> = BTreeMap::new();
        for product in self.products.values() {
            products_of.entry(product.parent_id).or_default().push(product);
        }
        let mut lots_of: BTreeMap<Uuid, Vec<&Lot>> = BTreeMap::new();
        for lot in self.lots.values().filter(|lot| lot.count > 0) {
            lots_of.entry(lot.product_id).or_default().push(lot);
        }
        let mut inbox: Vec<_> = self.inbox.values().collect();
        inbox.sort_by_key(|item| (item.created_at, item.id));
        let mut locations: Vec<_> = self.locations.values().collect();
        locations.sort_by_key(|it| (names::fold(&it.name), it.id));

        File {
            format: FORMAT.into(),
            version: VERSION,
            household: about.household,
            exported_at: about.exported_at,
            locations: locations.iter().map(|it| Place { name: it.name.clone() }).collect(),
            parent_products: parents
                .into_iter()
                .map(|parent| Parent {
                    id: parent.id,
                    name: parent.name.clone(),
                    default_location: parent.default_location_id.map(|id| self.place_name(id)),
                    asks_for_expiry: parent.asks_for_expiry,
                    asks_for_weight: parent.asks_for_weight,
                    asks_for_amount: parent.asks_for_amount,
                    minimum: parent.minimum,
                    deleted_at: parent.deleted_at,
                    products: self.export_products(
                        products_of.remove(&parent.id).unwrap_or_default(),
                        &mut lots_of,
                    ),
                })
                .collect(),
            inbox: inbox.into_iter().map(|item| self.export_scan(item)).collect(),
            people: self.users.values().filter(|user| !user.name.is_empty()).cloned().collect(),
            receipts: about.receipts,
            receipt_links: about.receipt_links,
            history: Vec::new(),
        }
    }

    fn export_products(
        &self,
        mut products: Vec<&rows::Product>,
        lots_of: &mut BTreeMap<Uuid, Vec<&Lot>>,
    ) -> Vec<Product> {
        products.sort_by_key(|it| (it.deleted_at.is_some(), it.created_at, it.id));
        let export = |product: &rows::Product| {
            let info = self.info(product);
            let mut lots = lots_of.remove(&product.id).unwrap_or_default();
            lots.sort_by_key(|lot| (lot.expires_on.is_none(), lot.expires_on, lot.id));
            Product {
                id: product.id,
                name: info.name,
                brand: info.brand,
                size: info.size,
                shape: info.shape,
                categories: info.categories,
                barcodes: product.barcodes.clone(),
                stock: lots
                    .into_iter()
                    .map(|lot| Stock { count: lot.count, of: self.which(lot) })
                    .collect(),
                edits: Some(product.edits.clone()),
                cleared: product.cleared.clone(),
                created_at: Some(product.created_at),
                deleted_at: product.deleted_at,
            }
        };
        products.into_iter().map(export).collect()
    }

    fn export_scan(&self, item: &InboxItem) -> Scan {
        Scan {
            id: item.id,
            code: item.code.clone(),
            scans: item.scans,
            location: item.location_id.map(|id| self.place_name(id)),
            expires_on: item.expires_on,
            person_id: self.person_id(item.user_id),
            created_at: Some(item.created_at),
            event_id: item.event_id,
            discarded_at: item.discarded_at,
        }
    }

    fn export_event(&self, event: &Event) -> Change {
        let delta = |change: &LotChange| {
            let lot = self.lots.get(&change.lot_id)?;
            Some(Delta { delta: change.delta, of: self.which(lot) })
        };
        let mut changes: Vec<_> = event.changes.iter().filter_map(delta).collect();
        // First where something was taken from
        changes.sort_by_key(|change| change.delta > 0);
        Change {
            id: event.id,
            kind: event.kind,
            made_at: event.made_at,
            arrived_at: Some(event.arrived_at),
            person_id: self.person_id(event.user_id),
            product_id: event.product_id,
            changes,
            undoes: event.undoes,
            amount: event.amount,
            short: event.short,
            price: event.price.clone(),
            receipt_line_id: event.receipt_line_id,
        }
    }

    fn which(&self, lot: &Lot) -> Which {
        let location = self.place_name(lot.location_id);
        Which { location, expires_on: lot.expires_on, grams: lot.weight, left: lot.left }
    }

    fn person_id(&self, id: Uuid) -> Option<Uuid> {
        self.users.get(&id).filter(|user| !user.name.is_empty()).map(|_| id)
    }

    fn place_name(&self, id: Uuid) -> String {
        self.locations.get(&id).map(|location| location.name.clone()).unwrap_or_default()
    }
}

// In

impl File {
    pub fn read(text: &str) -> Result<Self, Refusal> {
        // Everything else can be different in a file of a newer version.
        #[derive(Deserialize)]
        struct Start {
            format: Option<String>,
            version: Option<u32>,
        }
        let no_file = || Refusal::invalid("This is not a file that Tinkeeper has exported");
        let start: Start = serde_json::from_str(text).map_err(|_| no_file())?;
        if start.format.as_deref() != Some(FORMAT) {
            return Err(no_file());
        }
        if start.version.is_none_or(|version| version > VERSION) {
            return Err(newer());
        }
        serde_json::from_str(text)
            .map_err(|error| Refusal::invalid(format!("The file cannot be read: {error}")))
    }

    /// Barcodes whose records should be there before the file is put in.
    pub fn codes(&self) -> BTreeSet<String> {
        let products = self.parent_products.iter().flat_map(|parent| &parent.products);
        let barcodes = products.flat_map(|product| &product.barcodes).map(|it| &it.code);
        let waiting = self.inbox.iter().map(|scan| &scan.code);
        barcodes.chain(waiting).filter_map(|code| barcodes::checked(code).ok()).collect()
    }
}

fn newer() -> Refusal {
    Refusal::invalid("The file is from a newer version of Tinkeeper. Update Tinkeeper first")
}

/// With what the message is about
fn about<T>(what: &str, done: Result<T, Refusal>) -> Result<T, Refusal> {
    done.map_err(|refusal| Refusal::invalid(format!("“{what}”: {}", refusal.message)))
}

fn twice(what: &str) -> Refusal {
    Refusal::invalid(format!("The file has the same {what} twice"))
}

fn missing(what: &str) -> Refusal {
    Refusal::invalid(format!("The file refers to a {what} that is not in it"))
}

/// Ids of the file that were used, to find those that are there twice
#[derive(Default)]
struct Once(BTreeSet<Uuid>);

impl Once {
    fn check(&mut self, id: Uuid, what: &str) -> Result<(), Refusal> {
        if self.0.insert(id) { Ok(()) } else { Err(twice(what)) }
    }

    fn require(&self, id: Uuid, what: &str) -> Result<(), Refusal> {
        if self.0.contains(&id) { Ok(()) } else { Err(missing(what)) }
    }
}

struct Import<'a> {
    home: &'a Household,
    seed: Uuid,
    user_id: Uuid,
    now: Time,
    /// Ids here, by the `names::key` of the name
    places: BTreeMap<String, Uuid>,
    people: BTreeMap<Uuid, Uuid>,
    products: Once,
    kinds: BTreeMap<Uuid, EventType>,
    /// Receipt lines
    lines: Once,
    /// How many there are by the stock in the file, and by its history
    lots: BTreeMap<LotRef, (i64, i64)>,
    rows: Vec<Row>,
}

/// Puts a file into a household that has nothing in it. All of it, or none if anything is wrong.
///
/// All new ids are made from `seed` and those in the file. `home` needs the records of `codes`.
pub fn import(
    file: &File,
    home: &Household,
    seed: Uuid,
    user_id: Uuid,
    now: Time,
) -> Result<Imported, Refusal> {
    let mut it = Import {
        home,
        seed,
        user_id,
        now,
        places: BTreeMap::new(),
        people: BTreeMap::new(),
        products: Once::default(),
        kinds: BTreeMap::new(),
        lines: Once::default(),
        lots: BTreeMap::new(),
        rows: Vec::new(),
    };
    let is_here = |id: Uuid| {
        home.parents.contains_key(&id)
            || home.inbox.contains_key(&id)
            || home.users.contains_key(&id)
    };
    let parents = file.parent_products.iter().map(|parent| parent.id);
    let others = file.inbox.iter().map(|scan| scan.id).chain(file.people.iter().map(|it| it.id));
    if parents.chain(others).any(|id| is_here(it.id(id))) {
        return Ok(Imported { is_repeated: true, change: home.change, ..Imported::default() });
    }
    if !home.is_empty() {
        let message = "There is something in this household already. \
                       A file can only be put into an empty one";
        return Err(Refusal::invalid(message));
    }
    it.people(&file.people)?;
    it.locations(&file.locations)?;
    it.parents(&file.parent_products)?;
    let mut receipts = it.receipts(&file.receipts)?;
    let events = it.history(&file.history)?;
    it.settle(&mut receipts)?;
    let lots = it.lots()?;
    let inbox = it.inbox(&file.inbox)?;
    let receipt_links = it.receipt_links(&file.receipt_links)?;
    let change = home.change + (events.len() as i64).max(1);
    let mut rows = it.rows;
    rows.extend(lots.into_iter().map(Row::Lot));
    // An undo refers to another event, which can be further down.
    let (undos, others): (Vec<_>, Vec<_>) = events.into_iter().partition(|it| it.undoes.is_some());
    rows.extend(others.into_iter().chain(undos).map(Row::Event));
    rows.extend(inbox.into_iter().map(Row::Inbox));
    Ok(Imported { is_repeated: false, change, rows, receipts, receipt_links })
}

impl Import<'_> {
    fn id(&self, id: Uuid) -> Uuid {
        Uuid::new_v5(&self.seed, id.as_bytes())
    }

    fn time(&self, time: Option<Time>) -> Time {
        time.map_or(self.now, |time| sensible(time, self.now))
    }

    /// Whoever is in the household, now or before, stays the same person. All others only get a
    /// name for the history.
    fn people(&mut self, people: &[User]) -> Result<(), Refusal> {
        let mut once = Once::default();
        let mut count = BTreeMap::new();
        for person in people {
            *count.entry(names::key(&person.name)).or_insert(0) += 1;
        }
        for person in people {
            once.check(person.id, "person")?;
            let name = about(&person.name, checked_name(&person.name))?;
            let key = names::key(&person.name);
            let mut same_name =
                self.home.users.values().filter(|user| names::key(&user.name) == key);
            let id = if self.home.users.contains_key(&person.id) {
                person.id
            } else if let (1, Some(user), None) = (count[&key], same_name.next(), same_name.next())
            {
                user.id
            } else {
                let id = self.id(person.id);
                self.rows.push(Row::User(User { id, name }));
                id
            };
            self.people.insert(person.id, id);
        }
        Ok(())
    }

    fn person(&self, id: Option<Uuid>) -> Result<Uuid, Refusal> {
        let Some(id) = id else { return Ok(self.user_id) };
        self.people.get(&id).copied().ok_or_else(|| missing("person"))
    }

    /// Those with the same name stay. A new household has some.
    fn locations(&mut self, places: &[Place]) -> Result<(), Refusal> {
        let known = self.home.locations.values().map(|it| (names::key(&it.name), it.id));
        let known: BTreeMap<_, _> = known.collect();
        for place in places {
            let name = about(&place.name, checked_name(&place.name))?;
            let key = names::key(&name);
            let id = known.get(&key).copied().unwrap_or_else(|| {
                let id = Uuid::new_v5(&self.seed, format!("location/{key}").as_bytes());
                self.rows.push(Row::Location(Location { id, name: name.clone() }));
                id
            });
            if self.places.insert(key, id).is_some() {
                return Err(twice(&format!("location “{name}”")));
            }
        }
        Ok(())
    }

    fn place(&self, name: &str) -> Result<Uuid, Refusal> {
        let key = names::clean(name).map(|name| names::key(&name));
        let id = key.and_then(|key| self.places.get(&key));
        id.copied().ok_or_else(|| missing(&format!("location “{name}”")))
    }

    fn lot(&self, product_id: Uuid, of: &Which) -> Result<LotRef, Refusal> {
        Ok(LotRef {
            product_id: self.id(product_id),
            location_id: self.place(&of.location)?,
            expires_on: checked_date(of.expires_on)?,
            weight: checked_weight(of.grams)?,
            left: checked_part(of.left)?,
        })
    }

    fn parents(&mut self, parents: &[Parent]) -> Result<(), Refusal> {
        let (mut once, mut taken) = (Once::default(), BTreeSet::new());
        let mut codes = BTreeSet::new();
        for parent in parents {
            once.check(parent.id, "parent product")?;
            let is_live = parent.deleted_at.is_none();
            let row = about(&parent.name, self.parent(parent))?;
            if is_live && !taken.insert(names::key(&row.name)) {
                return Err(twice(&format!("parent product “{}”", row.name)));
            }
            self.rows.push(Row::Parent(row));
            for product in &parent.products {
                self.products.check(product.id, "product")?;
                let name = product.name.as_ref().unwrap_or(&parent.name);
                let row = about(name, self.product(product, parent))?;
                for barcode in &row.barcodes {
                    if !codes.insert(barcode.code.clone()) {
                        return Err(twice(&format!("barcode {}", barcode.code)));
                    }
                }
                self.rows.push(Row::Product(row));
            }
        }
        Ok(())
    }

    fn parent(&self, parent: &Parent) -> Result<rows::Parent, Refusal> {
        if parent.minimum.is_some_and(|minimum| minimum.unit == Unit::Other) {
            return Err(newer());
        }
        let is_live = parent.deleted_at.is_none();
        let place = parent.default_location.as_deref().filter(|_| is_live);
        if is_live && place.is_none() {
            return Err(Refusal::invalid("It needs a default location"));
        }
        Ok(rows::Parent {
            id: self.id(parent.id),
            name: checked_name(&parent.name)?,
            default_location_id: place.map(|name| self.place(name)).transpose()?,
            asks_for_expiry: parent.asks_for_expiry,
            asks_for_weight: parent.asks_for_weight,
            asks_for_amount: parent.asks_for_amount,
            minimum: checked_minimum(parent.minimum)?,
            deleted_at: parent.deleted_at.map(|time| self.time(Some(time))),
        })
    }

    fn product(&mut self, product: &Product, parent: &Parent) -> Result<rows::Product, Refusal> {
        let is_deleted = product.deleted_at.is_some();
        if parent.deleted_at.is_some() && !is_deleted {
            return Err(Refusal::invalid("Its parent product was deleted, but not the product"));
        }
        if is_deleted && !(product.stock.is_empty() && product.barcodes.is_empty()) {
            let message = "It was deleted, so it cannot have barcodes or be in stock";
            return Err(Refusal::invalid(message));
        }
        for stock in &product.stock {
            if !(1..=MOST_OF_A_LOT).contains(&stock.count) {
                return Err(Refusal::invalid("The number of items is wrong"));
            }
            let lot = self.lot(product.id, &stock.of)?;
            self.lots.entry(lot).or_default().0 += stock.count;
        }
        let shown = ProductInfo {
            name: product.name.clone(),
            brand: product.brand.clone(),
            size: product.size,
            categories: product.categories.clone(),
            shape: product.shape.clone(),
            ..ProductInfo::default()
        };
        let edits = product.edits.as_ref().unwrap_or(&shown);
        let size = edits.size.map(|size| size.unit);
        if matches!(size, Some(Unit::Other | Unit::Items))
            || edits.shape.as_deref().is_some_and(|shape| !looks::is_shape(shape))
        {
            return Err(Refusal::invalid("Its size or its shape is not known here"));
        }
        let mut barcodes: Vec<Barcode> = Vec::new();
        for barcode in &product.barcodes {
            barcodes.push(checked_barcode(barcode)?);
        }
        let mut row = rows::Product {
            id: self.id(product.id),
            parent_id: self.id(parent.id),
            created_at: self.time(product.created_at),
            deleted_at: product.deleted_at.map(|time| self.time(Some(time))),
            barcodes,
            edits: checked_edits(edits)?,
            cleared: product.cleared.clone(),
        };
        row.cleared.retain(|field| !row.edits.has(*field));
        // What this server does not know about the barcode would be lost.
        let known = self.home.info(&row);
        let mut lost = ProductInfo::default();
        for field in EDITABLE {
            if shown.has(field) && !known.has(field) && !row.cleared.contains(&field) {
                lost.copy(field, &shown);
            }
        }
        if lost.size.is_some_and(|size| matches!(size.unit, Unit::Other | Unit::Items)) {
            lost.size = None;
        }
        lost.shape = lost.shape.filter(|shape| looks::is_shape(shape));
        let lost = checked(lost);
        for field in EDITABLE.into_iter().filter(|field| lost.has(*field)) {
            row.edits.copy(field, &lost);
        }
        Ok(row)
    }

    /// The rows of the events, in the order of the file. The stock does not have to agree with
    /// them, see `lots`.
    fn history(&mut self, history: &[Change]) -> Result<Vec<Event>, Refusal> {
        let kinds = history.iter().map(|change| (change.id, change.kind));
        self.kinds = kinds.collect();
        if self.kinds.len() != history.len() {
            return Err(twice("change of the history"));
        }
        let products: BTreeMap<_, _> = history.iter().map(|it| (it.id, it.product_id)).collect();
        let mut undone = Once::default();
        let mut events = Vec::new();
        for change in history {
            self.products.require(change.product_id, "product")?;
            if change.kind == EventType::Other {
                return Err(newer());
            }
            if (change.kind == EventType::Undo) != change.undoes.is_some() {
                return Err(Refusal::invalid("Only an undo undoes something"));
            }
            if let Some(id) = change.undoes {
                undone.check(id, "undo")?;
                let is_right = products.get(&id) == Some(&change.product_id)
                    && self.kinds[&id] != EventType::Undo;
                if !is_right {
                    return Err(missing("change of the history"));
                }
            }
            let can_be_part = |kind| matches!(kind, EventType::Use | EventType::Discard);
            let of = change.undoes.map_or(change.kind, |id| self.kinds[&id]);
            if change.short < 0 || change.amount.is_some() && !can_be_part(of) {
                return Err(Refusal::invalid("A number in the history is wrong"));
            }
            checked_bought(&Bought { price: change.price.clone(), receipt_line_id: None })?;
            let is_there = |id: &Uuid| change.kind == EventType::Add && self.lines.0.contains(id);
            let receipt_line_id = change.receipt_line_id.filter(is_there);
            let arrived_at = self.time(change.arrived_at.or(Some(change.made_at)));
            let mut event = Event {
                id: self.id(change.id),
                kind: change.kind,
                product_id: self.id(change.product_id),
                user_id: self.person(change.person_id)?,
                device_id: None,
                undoes: change.undoes.map(|id| self.id(id)),
                changes: Vec::new(),
                amount: checked_part(change.amount)?,
                short: change.short,
                price: change.price.clone(),
                receipt_line_id: receipt_line_id.map(|id| self.id(id)),
                made_at: sensible(change.made_at, arrived_at),
                arrived_at,
                change: self.home.change + 1 + events.len() as i64,
            };
            let mut sums = BTreeMap::new();
            for delta in &change.changes {
                if delta.delta == 0 || delta.delta.unsigned_abs() > MOST_OF_A_LOT as u64 {
                    return Err(Refusal::invalid("A number in the history is wrong"));
                }
                let lot = self.lot(change.product_id, &delta.of)?;
                *sums.entry(lot).or_insert(0) += delta.delta;
            }
            for (lot, delta) in sums.into_iter().filter(|(_, delta)| *delta != 0) {
                self.lots.entry(lot).or_default().1 += delta;
                event.changes.push(LotChange { lot_id: lot.id(), delta });
            }
            events.push(event);
        }
        self.explain_stock(&mut events);
        Ok(events)
    }

    /// The count of a lot is always the sum of its changes. A file from somewhere else can have
    /// stock without a history, or somebody has corrected a number in it.
    fn explain_stock(&self, events: &mut Vec<Event>) {
        for (lot, (stock, sum)) in self.lots.iter().filter(|(_, (stock, sum))| stock != sum) {
            let kind = if *sum == 0 { EventType::Add } else { EventType::Correct };
            let lot_id = lot.id();
            events.push(Event {
                id: Uuid::new_v5(&self.seed, format!("stock/{lot_id}").as_bytes()),
                kind,
                product_id: lot.product_id,
                user_id: self.user_id,
                device_id: None,
                undoes: None,
                changes: vec![LotChange { lot_id, delta: stock - sum }],
                amount: None,
                short: 0,
                price: None,
                receipt_line_id: None,
                made_at: self.now,
                arrived_at: self.now,
                change: self.home.change + 1 + events.len() as i64,
            });
        }
    }

    fn lots(&self) -> Result<Vec<Lot>, Refusal> {
        let lot = |(lot, (count, _)): (&LotRef, &(i64, i64))| {
            let LotRef { product_id, location_id, expires_on, weight, left } = *lot;
            if *count > MOST_OF_A_LOT {
                return Err(Refusal::invalid("The number of items is wrong"));
            }
            let (id, count) = (lot.id(), *count);
            Ok(Lot { id, product_id, location_id, expires_on, weight, left, count })
        };
        self.lots.iter().map(lot).collect()
    }

    /// For something that an "add" of the file has put in
    fn put_in_by(&self, id: Uuid, once: &mut Once) -> Result<Uuid, Refusal> {
        once.check(id, "change of the history")?;
        if self.kinds.get(&id) != Some(&EventType::Add) {
            return Err(missing("change of the history"));
        }
        Ok(self.id(id))
    }

    fn inbox(&self, scans: &[Scan]) -> Result<Vec<InboxItem>, Refusal> {
        let (mut once, mut put_in) = (Once::default(), Once::default());
        let mut items = Vec::new();
        for scan in scans {
            once.check(scan.id, "scan")?;
            let event_id = scan.event_id.map(|id| self.put_in_by(id, &mut put_in)).transpose()?;
            let place = scan.location.as_deref().map(|name| self.place(name)).transpose()?;
            items.push(InboxItem {
                id: self.id(scan.id),
                code: about(&scan.code, barcodes::checked(&scan.code))?,
                scans: about(&scan.code, checked_count(scan.scans))?,
                location_id: place,
                expires_on: checked_date(scan.expires_on)?,
                user_id: self.person(scan.person_id)?,
                created_at: self.time(scan.created_at),
                event_id,
                discarded_at: scan.discarded_at.map(|time| self.time(Some(time))),
            });
        }
        Ok(items)
    }

    // Receipts

    /// Before the history, which refers to their lines. `settle` does the opposite direction.
    fn receipts(&mut self, receipts: &[Receipt]) -> Result<Vec<Receipt>, Refusal> {
        let mut once = Once::default();
        let mut done = Vec::new();
        for receipt in receipts {
            once.check(receipt.id, "receipt")?;
            let mut new = receipt.clone();
            new.id = self.id(receipt.id);
            new.person_id = Some(self.person(receipt.person_id)?);
            new.created_at = Some(self.time(receipt.created_at));
            new.date = checked_date(receipt.date)?;
            for (text, longest) in [(&new.chain, 200), (&new.number, 40), (&new.time, 5)] {
                check_text(text.as_deref().unwrap_or_default(), longest)?;
            }
            let price = Price { value: 0.0, currency: receipt.currency.clone() };
            checked_bought(&Bought { price: Some(price), receipt_line_id: None })?;
            check_cents([receipt.total])?;
            for line in &mut new.lines {
                self.lines.check(line.id, "line of a receipt")?;
                check_text(&line.text, 200)?;
                checked_count(line.count)?;
                checked_weight(line.grams)?;
                let amounts = [line.amount, line.deposit, line.discount].map(Some);
                check_cents(amounts.into_iter().chain([line.unit_price]))?;
                line.id = self.id(line.id);
            }
            done.push(new);
        }
        Ok(done)
    }

    /// The lines that were put in
    fn settle(&self, receipts: &mut [Receipt]) -> Result<(), Refusal> {
        let mut put_in = Once::default();
        for line in receipts.iter_mut().flat_map(|receipt| &mut receipt.lines) {
            if let Some(id) = line.event_id {
                if line.not_food || line.kind != LineKind::Item {
                    let message = "A line of a receipt was put in, but is not food";
                    return Err(Refusal::invalid(message));
                }
                line.event_id = Some(self.put_in_by(id, &mut put_in)?);
            }
        }
        Ok(())
    }

    fn receipt_links(&self, links: &[ReceiptLink]) -> Result<Vec<ReceiptLink>, Refusal> {
        let mut keys = BTreeSet::new();
        let mut done = Vec::new();
        for link in links {
            self.products.require(link.product_id, "product")?;
            check_text(&link.key, 1000)?;
            if !keys.insert(&link.key) {
                return Err(twice("line of a shop"));
            }
            done.push(ReceiptLink {
                key: link.key.clone(),
                product_id: self.id(link.product_id),
                updated_at: Some(self.time(link.updated_at)),
            });
        }
        Ok(done)
    }
}

fn check_text(text: &str, longest: usize) -> Result<(), Refusal> {
    if text.chars().count() <= longest && !text.contains('\0') {
        return Ok(());
    }
    Err(Refusal::invalid("A text of a receipt is too long"))
}

fn check_cents(amounts: impl IntoIterator<Item = Option<i64>>) -> Result<(), Refusal> {
    let is_right = |cents: i64| (-MOST_CENTS..=MOST_CENTS).contains(&cents);
    if amounts.into_iter().flatten().all(is_right) {
        return Ok(());
    }
    Err(Refusal::invalid("An amount of a receipt is wrong"))
}
