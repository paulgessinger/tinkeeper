//! What a household consists of. The same rows are in the database of the server, are sent to the
//! phones, and are stored there as JSON.
//!
//! Reading them is lenient, because the server can be newer than the app: fields that are not
//! known are left out.

use std::collections::BTreeSet;

use chrono::{DateTime, NaiveDate, Utc};
use serde::{Deserialize, Serialize};
use uuid::{Uuid, uuid};

pub type Time = DateTime<Utc>;
pub type Date = NaiveDate;

/// Of a product or a minimum, or what several items hold together.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct Amount {
    pub value: f64,
    pub unit: Unit,
}

pub type Size = Amount;
pub type Minimum = Amount;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum Unit {
    /// Only in a minimum
    #[serde(rename = "items")]
    Items,
    #[serde(rename = "g")]
    Gram,
    #[serde(rename = "ml")]
    Millilitre,
    #[serde(rename = "pieces")]
    Pieces,
    /// From a newer server
    #[serde(other, rename = "other")]
    Other,
}

impl Unit {
    /// As in JSON. The ids of lots are made from it, so it can never change.
    pub fn name(self) -> &'static str {
        match self {
            Self::Items => "items",
            Self::Gram => "g",
            Self::Millilitre => "ml",
            Self::Pieces => "pieces",
            Self::Other => "other",
        }
    }
}

/// A part of one item, such as 2 of the 6 eggs in a box. Always whole, so that taking parts out
/// adds up.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct Part {
    pub value: i64,
    pub unit: Unit,
}

impl Part {
    pub const LARGEST: i64 = 10_000_000;

    /// None if it is too small or too large to take a part of it.
    pub fn of(size: Size) -> Option<Self> {
        let value = size.value.round();
        let is_right = (1.0..=Self::LARGEST as f64).contains(&value);
        is_right.then_some(Self { value: value as i64, unit: size.unit })
    }

    pub fn is_as_much_as(self, other: Self) -> bool {
        self.unit == other.unit && self.value >= other.value
    }
}

impl From<Part> for Amount {
    fn from(part: Part) -> Self {
        Self { value: part.value as f64, unit: part.unit }
    }
}

/// A drawing and its colours, by their names in `brand/packages.json`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Look {
    pub drawing: String,
    pub palette: String,
}

/// What a source knows about a product, or what was edited.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct ProductInfo {
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub brand: Option<String>,
    #[serde(default)]
    pub size: Option<Size>,
    #[serde(default)]
    pub categories: Option<Vec<String>>,
    /// A name, so that an app can keep one that it does not know yet.
    #[serde(default)]
    pub shape: Option<String>,
    #[serde(default)]
    pub look: Option<Look>,
    #[serde(default)]
    pub picture: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProductField {
    Name,
    Brand,
    Size,
    Categories,
    Shape,
    Look,
    Picture,
}

impl ProductField {
    pub const ALL: [Self; 7] = [
        Self::Name,
        Self::Brand,
        Self::Size,
        Self::Categories,
        Self::Shape,
        Self::Look,
        Self::Picture,
    ];
}

impl ProductInfo {
    pub fn has(&self, field: ProductField) -> bool {
        match field {
            ProductField::Name => self.name.is_some(),
            ProductField::Brand => self.brand.is_some(),
            ProductField::Size => self.size.is_some(),
            ProductField::Categories => self.categories.is_some(),
            ProductField::Shape => self.shape.is_some(),
            ProductField::Look => self.look.is_some(),
            ProductField::Picture => self.picture.is_some(),
        }
    }

    /// Takes over one field, also if it is empty there.
    pub fn copy(&mut self, field: ProductField, from: &Self) {
        match field {
            ProductField::Name => self.name.clone_from(&from.name),
            ProductField::Brand => self.brand.clone_from(&from.brand),
            ProductField::Size => self.size = from.size,
            ProductField::Categories => self.categories.clone_from(&from.categories),
            ProductField::Shape => self.shape.clone_from(&from.shape),
            ProductField::Look => self.look.clone_from(&from.look),
            ProductField::Picture => self.picture.clone_from(&from.picture),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct User {
    pub id: Uuid,
    pub name: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Location {
    pub id: Uuid,
    pub name: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Parent {
    pub id: Uuid,
    pub name: String,
    /// Empty once it is deleted, or that location could never be deleted
    pub default_location_id: Option<Uuid>,
    pub asks_for_expiry: bool,
    pub asks_for_weight: bool,
    /// Taking something out asks how much of it, and not only which item.
    #[serde(default)]
    pub asks_for_amount: bool,
    pub minimum: Option<Minimum>,
    pub deleted_at: Option<Time>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Barcode {
    pub code: String,
    pub items_per_scan: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Product {
    pub id: Uuid,
    pub parent_id: Uuid,
    pub created_at: Time,
    /// Always set if its parent product is deleted
    pub deleted_at: Option<Time>,
    /// What the source says about the first one is used.
    pub barcodes: Vec<Barcode>,
    /// Local edits, which win over the source
    pub edits: ProductInfo,
    /// Fields that were made empty on purpose, whatever the source says
    pub cleared: BTreeSet<ProductField>,
}

/// Which items somebody means. Nothing else tells lots apart, so all phones and the server have
/// the same id for the same lot, also without a connection.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct LotRef {
    pub product_id: Uuid,
    pub location_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_on: Option<Date>,
    /// Of one item, in grams. None if it was not weighed
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weight: Option<i64>,
    /// What is still in one item. None if nothing was taken out of it
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub left: Option<Part>,
}

/// Can never change: all ids of lots are made from it.
const LOTS: Uuid = uuid!("5d0a3c1e-7c0b-4f0e-9a53-2b8f1f6f4c77");

impl LotRef {
    pub fn id(&self) -> Uuid {
        let date = self.expires_on.map(|date| date.to_string()).unwrap_or_default();
        let weight = self.weight.unwrap_or(0);
        let mut name = format!("{}/{}/{date}/{weight}", self.product_id, self.location_id);
        if let Some(Part { value, unit }) = self.left {
            name += &format!("/{value}{}", unit.name());
        }
        Uuid::new_v5(&LOTS, name.as_bytes())
    }
}

/// Empty ones stay, because events refer to them.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Lot {
    pub id: Uuid,
    pub product_id: Uuid,
    pub location_id: Uuid,
    pub expires_on: Option<Date>,
    /// As it was bought, also when a part of it is gone
    pub weight: Option<i64>,
    #[serde(default)]
    pub left: Option<Part>,
    pub count: i64,
}

impl Lot {
    pub fn of(&self) -> LotRef {
        LotRef {
            product_id: self.product_id,
            location_id: self.location_id,
            expires_on: self.expires_on,
            weight: self.weight,
            left: self.left,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EventType {
    Add,
    Use,
    Discard,
    Move,
    SetExpiry,
    SetWeight,
    SetLeft,
    Correct,
    Undo,
    /// From a newer server. The lots are right anyway.
    #[serde(other)]
    Other,
}

impl EventType {
    /// Two lots change if items get another location, date or weight, or if somebody says what is
    /// left in them.
    pub fn is_transfer(self) -> bool {
        matches!(self, Self::Move | Self::SetExpiry | Self::SetWeight | Self::SetLeft)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LotChange {
    pub lot_id: Uuid,
    pub delta: i64,
}

/// What one item cost.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Price {
    pub value: f64,
    /// ISO 4217, such as EUR
    pub currency: String,
}

/// Never changes. The count of a lot is always the sum of its changes.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Event {
    /// That of its command
    pub id: Uuid,
    #[serde(rename = "type")]
    pub kind: EventType,
    pub product_id: Uuid,
    pub user_id: Uuid,
    /// The phone that made it
    #[serde(default)]
    pub device_id: Option<Uuid>,
    pub undoes: Option<Uuid>,
    /// Empty if a late change had nothing left to change
    pub changes: Vec<LotChange>,
    /// What was taken out of one item, or put back into it by undoing that. The item is then in
    /// another lot, or gone if nothing is left of it.
    #[serde(default)]
    pub amount: Option<Part>,
    /// How many items were not there any more when it arrived
    #[serde(default)]
    pub short: i64,
    #[serde(default)]
    pub price: Option<Price>,
    #[serde(default)]
    pub receipt_line_id: Option<Uuid>,
    /// By the clock of the phone, but never later than `arrived_at`
    pub made_at: Time,
    pub arrived_at: Time,
    /// The number of the household after it. Tells the order of arrival
    pub change: i64,
}

impl Event {
    /// Whether items are in another lot now, where a late command has to look for them.
    pub fn is_transfer(&self) -> bool {
        self.kind.is_transfer() || self.is_part_taken() || self.puts_back()
    }

    /// Undoes one that has brought items to another lot.
    fn puts_back(&self) -> bool {
        self.kind == EventType::Undo
            && self.changes.iter().any(|change| change.delta < 0)
            && self.changes.iter().any(|change| change.delta > 0)
    }

    /// Only a part of one item was taken out.
    pub fn is_part_taken(&self) -> bool {
        self.amount.is_some() && matches!(self.kind, EventType::Use | EventType::Discard)
    }
}

/// Waiting while both `event_id` and `discarded_at` are empty.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct InboxItem {
    pub id: Uuid,
    pub code: String,
    pub scans: i64,
    pub location_id: Option<Uuid>,
    pub expires_on: Option<Date>,
    pub user_id: Uuid,
    pub created_at: Time,
    pub event_id: Option<Uuid>,
    pub discarded_at: Option<Time>,
}

impl InboxItem {
    pub fn is_waiting(&self) -> bool {
        self.event_id.is_none() && self.discarded_at.is_none()
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Thing {
    Location,
    Parent,
    Product,
}

/// Something whose row was removed, or never stored because it was there under another id.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Gone {
    pub thing: Thing,
    pub id: Uuid,
    /// Nothing for a location that was deleted
    pub became: Option<Uuid>,
}

/// What a source says about a barcode. No command changes it.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Record {
    pub code: String,
    /// None: the source does not know it.
    pub info: Option<ProductInfo>,
}

/// One row that changed, as it is now.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "table", content = "row", rename_all = "snake_case")]
pub enum Row {
    User(User),
    Location(Location),
    Parent(Parent),
    Product(Product),
    Lot(Lot),
    Event(Event),
    Inbox(InboxItem),
    /// Also removes the row of what is gone.
    Gone(Gone),
    Record(Record),
}

#[cfg(test)]
mod tests {
    use super::*;

    /// If this fails, phones and server do not mean the same lots any more.
    #[test]
    fn ids_of_lots_never_change() {
        let lot = LotRef {
            product_id: uuid!("11111111-1111-4111-8111-111111111111"),
            location_id: uuid!("22222222-2222-4222-8222-222222222222"),
            expires_on: None,
            weight: None,
            left: None,
        };
        let dated = LotRef { expires_on: Date::from_ymd_opt(2027, 5, 1), ..lot };
        let weighed = LotRef { weight: Some(480), ..dated };
        let part = |value, unit| Some(Part { value, unit });
        let started = LotRef { left: part(4, Unit::Pieces), ..lot };
        let half = LotRef { left: part(280, Unit::Gram), ..weighed };
        assert_eq!(
            [lot.id(), dated.id(), weighed.id(), started.id(), half.id()].map(|id| id.to_string()),
            [
                "52614e00-23ab-5bcd-b7ce-d89d0a351b34",
                "ed9fa3b8-17f1-56dc-9d6e-fe9f733ea134",
                "d2713e47-a02a-5aae-b513-4b73d620de16",
                "2e52d6e2-e334-5260-a85b-962ef91848ed",
                "7536a6fc-4b59-5ae8-b5a4-d60d0f5f58d0",
            ]
        );
    }

    #[test]
    fn reads_rows_of_a_newer_server() {
        let text = r#"{"table": "product", "row": {
            "id": "11111111-1111-4111-8111-111111111111",
            "parent_id": "22222222-2222-4222-8222-222222222222",
            "created_at": "2026-12-24T10:00:00Z", "deleted_at": null, "barcodes": [],
            "edits": {"shape": "barrel", "size": {"value": 2, "unit": "m"}, "taste": "good"},
            "cleared": [], "colour": "red"}}"#;
        let Row::Product(product) = serde_json::from_str(text).unwrap() else { panic!() };
        assert_eq!(product.edits.shape.as_deref(), Some("barrel"));
        assert_eq!(product.edits.size.unwrap().unit, Unit::Other);
    }
}
