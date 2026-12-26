//! Changes that somebody made. `api/commands.md` describes the format.
//!
//! A phone can keep commands for years before it connects to a server. So a server has to
//! understand every command that any version of an app has ever written: types and fields are
//! added here, but never removed or given another meaning.

use std::fmt;

use serde::{Deserialize, Serialize};
use serde_json::Value;
use uuid::Uuid;

use crate::looks;
use crate::rows::{
    Barcode, Date, LotRef, Minimum, Part, Price, ProductField, ProductInfo, Time, Unit,
};

/// The start of 2000. A clock that says so is wrong anyway.
const EARLIEST: Time = Time::from_timestamp(946_684_800, 0).unwrap();

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Command {
    pub id: Uuid,
    pub made_at: Time,
    /// The number of the household that the phone knew then. None if it never had a server.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub seen: Option<i64>,
    pub content: Content,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Content {
    Add(Add),
    Use(Take),
    Discard(Take),
    Move(Move),
    SetExpiry(SetExpiry),
    SetWeight(SetWeight),
    SetLeft(SetLeft),
    Correct(Correct),
    Undo(Undo),
    AddToInbox(AddToInbox),
    ResolveInbox(ResolveInbox),
    DiscardInbox(DiscardInbox),
    CreateLocation(NamedLocation),
    RenameLocation(NamedLocation),
    DeleteLocation(DeleteLocation),
    CreateParent(CreateParent),
    EditParent(EditParent),
    DeleteParent(DeleteParent),
    MergeParent(MergeParent),
    CreateProduct(CreateProduct),
    EditProduct(EditProduct),
    DeleteProduct(DeleteProduct),
    SetBarcode(SetBarcode),
    RemoveBarcode(RemoveBarcode),
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Add {
    #[serde(flatten)]
    pub lot: LotRef,
    pub count: i64,
    #[serde(flatten)]
    pub bought: Bought,
}

/// Belongs to the event and not to the lot, where purchases at several prices can end up.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Bought {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub price: Option<Price>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub receipt_line_id: Option<Uuid>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Take {
    pub lot: LotRef,
    pub count: i64,
    /// Only this much of one item. Says the difference, never what is left then.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub amount: Option<Part>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Move {
    pub lot: LotRef,
    pub count: i64,
    pub location_id: Uuid,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SetExpiry {
    pub lot: LotRef,
    pub count: i64,
    /// Without it, they have no date.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_on: Option<Date>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SetWeight {
    pub lot: LotRef,
    pub count: i64,
    /// Without it, they are not weighed.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub weight: Option<i64>,
}

/// Somebody has looked at how much is in it. Taking something out is a `Take` instead.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SetLeft {
    pub lot: LotRef,
    pub count: i64,
    /// Without it, they are full.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub left: Option<Part>,
}

/// Counted differently than expected. Says the difference, never the new count.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Correct {
    pub lot: LotRef,
    pub delta: i64,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Undo {
    pub event_id: Uuid,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct AddToInbox {
    pub item_id: Uuid,
    pub code: String,
    pub scans: i64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub location_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_on: Option<Date>,
}

/// Adds `scans` x `items_per_scan` items of a product that has this barcode.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct ResolveInbox {
    pub item_id: Uuid,
    /// What the barcode stood for then, as somebody can change that meanwhile. If it is missing,
    /// what it stands for now.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub items_per_scan: Option<i64>,
    #[serde(flatten)]
    pub lot: LotRef,
    #[serde(flatten)]
    pub bought: Bought,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DiscardInbox {
    pub item_id: Uuid,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct NamedLocation {
    pub location_id: Uuid,
    pub name: String,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DeleteLocation {
    pub location_id: Uuid,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CreateParent {
    pub parent_id: Uuid,
    pub name: String,
    pub default_location_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum: Option<Minimum>,
    #[serde(default)]
    pub asks_for_expiry: bool,
    #[serde(default)]
    pub asks_for_weight: bool,
    #[serde(default)]
    pub asks_for_amount: bool,
}

/// Only what was changed. What is left out stays as it is.
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct EditParent {
    pub parent_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_location_id: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minimum: Option<Minimum>,
    /// Removes it. A `minimum` of null would be the same as leaving it out.
    #[serde(default)]
    pub no_minimum: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asks_for_expiry: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asks_for_weight: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asks_for_amount: Option<bool>,
}

/// With its products, or not at all.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DeleteParent {
    pub parent_id: Uuid,
    /// How many products somebody was told about. With another number it stays.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub product_count: Option<i64>,
}

/// Moves all products to another parent product and removes this one.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct MergeParent {
    pub parent_id: Uuid,
    pub into_id: Uuid,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CreateProduct {
    pub product_id: Uuid,
    pub parent_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub barcode: Option<Barcode>,
    /// Only what somebody typed or changed, not what was looked up
    #[serde(default)]
    pub edits: ProductInfo,
}

/// Only what was changed. What is left out stays as it is.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct EditProduct {
    pub product_id: Uuid,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_id: Option<Uuid>,
    #[serde(default)]
    pub edits: ProductInfo,
    /// Fields to make empty on purpose, whatever the source says
    #[serde(default)]
    pub clear: Vec<ProductField>,
    /// Fields whose local edit is removed
    #[serde(default)]
    pub reset: Vec<ProductField>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct DeleteProduct {
    pub product_id: Uuid,
}

/// Adds the barcode, or changes `items_per_scan` if the product has it already.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct SetBarcode {
    pub product_id: Uuid,
    #[serde(flatten)]
    pub barcode: Barcode,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct RemoveBarcode {
    pub product_id: Uuid,
    pub code: String,
}

/// The command is from a newer app. It must be kept, together with all that follow, until the
/// server was updated. This says nothing about whether the change is possible.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NotUnderstood(pub String);

impl fmt::Display for NotUnderstood {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "Not understood: {}", self.0)
    }
}

impl std::error::Error for NotUnderstood {}

impl Command {
    /// Also refuses to understand a command if any part of it is not known, because leaving that
    /// out would do something else than what somebody wanted.
    pub fn read(text: &str) -> Result<Self, NotUnderstood> {
        let wrong = |error: serde_json::Error| NotUnderstood(error.to_string());
        let sent: Value = serde_json::from_str(text).map_err(wrong)?;
        let command = Self::deserialize(&sent).map_err(wrong)?;
        let known = serde_json::to_value(&command).map_err(wrong)?;
        if let Some(field) = unknown_field(&sent, &known) {
            return Err(NotUnderstood(format!("unknown field `{field}`")));
        }
        command.content.check_words()?;
        Ok(command)
    }

    /// When it was made, for the history. A clock that is ahead would put a change at its top for
    /// days, so it is never later than the arrival.
    ///
    /// Also only what every database and language can store: whole microseconds, no leap seconds,
    /// and no years that nobody has seen.
    pub fn made_before(&self, arrived: Time) -> Time {
        sensible(self.made_at, arrived)
    }

    pub fn write(&self) -> String {
        serde_json::to_string(self).expect("all of it can be written as JSON")
    }
}

/// See `Command::made_before`.
pub(crate) fn sensible(time: Time, latest: Time) -> Time {
    let whole = Time::from_timestamp_micros(time.timestamp_micros());
    whole.unwrap_or(latest).max(EARLIEST).min(latest)
}

/// The first one that was sent, and that is not in what was understood. Null is the same as
/// leaving something out, because not every encoder keeps the difference.
fn unknown_field<'a>(sent: &'a Value, known: &Value) -> Option<&'a str> {
    match (sent, known) {
        (Value::Object(sent), Value::Object(known)) => {
            sent.iter().filter(|(_, value)| !value.is_null()).find_map(|(name, value)| {
                known.get(name).map_or(Some(name.as_str()), |known| unknown_field(value, known))
            })
        }
        (Value::Array(sent), Value::Array(known)) => {
            sent.iter().zip(known).find_map(|(sent, known)| unknown_field(sent, known))
        }
        _ => None,
    }
}

impl Content {
    fn parts(&self) -> [Option<Part>; 2] {
        match self {
            Self::Add(add) => [add.lot.left, None],
            Self::Use(take) | Self::Discard(take) => [take.lot.left, take.amount],
            Self::Move(change) => [change.lot.left, None],
            Self::SetExpiry(change) => [change.lot.left, None],
            Self::SetWeight(change) => [change.lot.left, None],
            Self::SetLeft(change) => [change.lot.left, change.left],
            Self::Correct(correct) => [correct.lot.left, None],
            Self::ResolveInbox(resolve) => [resolve.lot.left, None],
            _ => [None, None],
        }
    }

    /// Units and shapes that only a newer version knows.
    fn check_words(&self) -> Result<(), NotUnderstood> {
        let (edits, minimum) = match self {
            Self::CreateParent(new) => (None, new.minimum),
            Self::EditParent(edit) => (None, edit.minimum),
            Self::CreateProduct(new) => (Some(&new.edits), None),
            Self::EditProduct(edit) => (Some(&edit.edits), None),
            _ => (None, None),
        };
        let size = edits.and_then(|edits| edits.size);
        if [size, minimum].into_iter().flatten().any(|amount| amount.unit == Unit::Other)
            || size.is_some_and(|size| size.unit == Unit::Items)
        {
            return Err(NotUnderstood("unknown unit".into()));
        }
        let is_unknown = |part: &Part| matches!(part.unit, Unit::Items | Unit::Other);
        if self.parts().into_iter().flatten().any(|part| is_unknown(&part)) {
            return Err(NotUnderstood("unknown unit".into()));
        }
        match edits.and_then(|edits| edits.shape.as_deref()) {
            Some(shape) if !looks::is_shape(shape) => {
                Err(NotUnderstood(format!("unknown shape `{shape}`")))
            }
            _ => Ok(()),
        }
    }
}
