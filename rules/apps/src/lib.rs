//! The rules for the apps in Swift and Kotlin. Texts are JSON unless they say something else: rows
//! as in `rows.rs`, commands as in `api/commands.md`, and pages like the answers of the API.
//!
//! A `Household` never changes, so any thread can use it.

use std::collections::{BTreeSet, HashMap};
use std::fmt::Display;
use std::sync::Arc;

use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tinkeeper_rules::apply::Sender;
use tinkeeper_rules::command::{Command, Content};
use tinkeeper_rules::connect;
use tinkeeper_rules::dates;
use tinkeeper_rules::household::{Answered, Household as Rows};
use tinkeeper_rules::merge::{self, Food};
use tinkeeper_rules::openfoodfacts;
use tinkeeper_rules::refusal::Refusal;
use tinkeeper_rules::rows::{Record, Row, Thing};
use tinkeeper_rules::transfer;
use uuid::Uuid;

uniffi::setup_scaffolding!();

uniffi::custom_type!(Uuid, String, {
    remote,
    lower: |id| id.to_string(),
    try_lift: |text| Ok(text.parse()?),
});

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum RulesError {
    /// The rules say no. `index` is that of the command, `code` is an `ErrorCode` of the API.
    #[error("{explanation}")]
    Refused { index: u32, code: String, explanation: String },
    /// Something was not in the right format. That is a mistake in the app.
    #[error("{explanation}")]
    NotUnderstood { explanation: String },
}

type Result<T> = std::result::Result<T, RulesError>;

/// All rows of one household. A change makes another one.
#[derive(uniffi::Object)]
pub struct Household(Rows);

#[derive(uniffi::Record)]
pub struct Applied {
    pub household: Arc<Household>,
    /// For each command, whether it had been done before
    pub repeated: Vec<bool>,
    /// To store, one text for each row
    pub rows: Vec<String>,
}

/// What a phone shows while the server has not answered everything.
#[derive(uniffi::Record)]
pub struct Replayed {
    pub household: Arc<Household>,
    /// What is different from the rows of the server. If one is there several times, the last counts.
    pub rows: Vec<String>,
}

/// Commands for a server that the phone was not connected to before.
#[derive(uniffi::Record)]
pub struct Prepared {
    /// To send after those that were prepared before
    pub commands: Vec<String>,
    /// Without it, they only make what is there now.
    pub has_history: bool,
}

/// How to take what is on a phone to a household on a server that has something in it.
#[derive(uniffi::Record)]
pub struct MergeRequest {
    /// Which location of the server each one here becomes
    pub places: HashMap<Uuid, Uuid>,
    /// `matches` of the last time, so that a new name on the phone changes nothing
    pub matches: HashMap<Uuid, Uuid>,
    /// Whether products that both know are other food, whose counts are added. Otherwise the
    /// household has counted it already.
    pub adds_up: bool,
    /// The ids of all commands that this phone has ever made for a server
    pub own: Vec<Uuid>,
    /// Also names and settings of what came from this phone before
    pub updates: bool,
    /// The ids of the commands are made from it.
    pub seed: Uuid,
    pub now: String,
}

#[derive(uniffi::Record)]
pub struct Merged {
    pub commands: Vec<String>,
    pub matches: HashMap<Uuid, Uuid>,
    /// What comes of it, `Merged` in `merge.rs`
    pub outcome: String,
}

#[derive(uniffi::Record)]
pub struct Imported {
    pub is_repeated: bool,
    pub change: i64,
    pub rows: Vec<String>,
    pub dropped_receipts: u32,
    pub dropped_receipt_links: u32,
    pub clears_history: bool,
}

/// A command that was done before.
#[derive(Deserialize)]
struct Known {
    id: Uuid,
    content: Content,
}

fn wrong(error: impl Display) -> RulesError {
    RulesError::NotUnderstood { explanation: error.to_string() }
}

fn refused(index: usize, refusal: Refusal) -> RulesError {
    let code = serde_json::to_value(refusal.code).expect("a code is a text");
    RulesError::Refused {
        index: index as u32,
        code: code.as_str().unwrap_or_default().to_owned(),
        explanation: refusal.message,
    }
}

fn read<T: DeserializeOwned>(text: &str) -> Result<T> {
    serde_json::from_str(text).map_err(wrong)
}

fn write(value: &impl Serialize) -> String {
    serde_json::to_string(value).expect("everything here can be written as JSON")
}

fn read_commands(texts: &[String]) -> Result<Vec<Command>> {
    texts.iter().map(|text| Command::read(text).map_err(|error| wrong(error.0))).collect()
}

fn load(mut home: Rows, rows: Vec<String>) -> Result<Arc<Household>> {
    for row in rows {
        home.load(read(&row)?);
    }
    Ok(Arc::new(Household(home)))
}

/// The expiry date in the lines of text on a package, from top to bottom. All dates are texts such
/// as `2027-03-12`.
#[uniffi::export]
pub fn printed_date(lines: Vec<String>, today: &str) -> Option<String> {
    dates::find(&lines, today.parse().ok()?).map(|date| date.to_string())
}

/// One that has passed. None if there is also a date that lies ahead.
#[uniffi::export]
pub fn passed_date(lines: Vec<String>, today: &str) -> Option<String> {
    dates::find_passed(&lines, today.parse().ok()?).map(|date| date.to_string())
}

/// What somebody typed, also digits alone, such as `120327`.
#[uniffi::export]
pub fn typed_date(text: &str, today: &str) -> Option<String> {
    dates::typed(text, today.parse().ok()?).map(|date| date.to_string())
}

/// What to ask the API of Open Food Facts for
#[uniffi::export]
pub fn open_food_facts_fields() -> Vec<String> {
    openfoodfacts::FIELDS.iter().map(|&field| field.to_owned()).collect()
}

/// The row for what Open Food Facts says about a barcode, or that it does not know it.
#[uniffi::export]
pub fn open_food_facts_row(code: String, product: Option<String>) -> Result<String> {
    let product: Option<Value> = product.as_deref().map(read).transpose()?;
    let info = product.map(|product| openfoodfacts::product_info(&code, &product));
    Ok(write(&Row::Record(Record { code, info })))
}

/// Only if it is where Open Food Facts keeps its pictures.
#[uniffi::export]
pub fn open_food_facts_picture(product: &str) -> Option<String> {
    let product: Value = read(product).ok()?;
    openfoodfacts::picture_url(&product).map(str::to_owned)
}

/// Barcodes whose records should be there before an exported file is imported.
#[uniffi::export]
pub fn codes_in_file(file: &str) -> Result<Vec<String>> {
    let parsed = transfer::File::read(file).map_err(|refusal| refused(0, refusal))?;
    Ok(parsed.codes().into_iter().collect())
}

/// What comes after the history of an exported file.
#[uniffi::export]
pub fn export_end() -> String {
    transfer::END.into()
}

#[uniffi::export]
impl Household {
    /// `rows` has one text for each row, `change` is the number of the household.
    #[uniffi::constructor]
    pub fn new(rows: Vec<String>, change: i64) -> Result<Arc<Self>> {
        load(Rows { change, ..Rows::default() }, rows)
    }

    pub fn change(&self) -> i64 {
        self.0.change
    }

    /// Also has these rows, such as a part of the history.
    pub fn adding(&self, rows: Vec<String>) -> Result<Arc<Self>> {
        load(self.0.clone(), rows)
    }

    /// The same with what the server has sent. `change` is the number after it.
    pub fn after(&self, rows: Vec<String>, change: i64) -> Result<Arc<Self>> {
        load(Rows { change, ..self.0.clone() }, rows)
    }

    pub fn without_history(&self) -> Arc<Self> {
        let mut home = self.0.clone();
        home.forget_history();
        Arc::new(Self(home))
    }

    /// All commands or none. `known` are those with the same ids that were done before, and `now`
    /// is a time such as `2026-12-24T10:00:00Z`.
    pub fn apply(
        &self,
        commands: Vec<String>,
        known: Vec<String>,
        user_id: Uuid,
        now: &str,
    ) -> Result<Applied> {
        let sender = Sender { user_id, device_id: None, now: now.parse().map_err(wrong)? };
        let mut home = self.0.clone();
        for command in known {
            let Known { id, content } = read(&command)?;
            home.answered.insert(id, Answered { content, refusal: None });
        }
        let commands = read_commands(&commands)?;
        let done = home.apply(&commands, &sender);
        let done = done.map_err(|(index, refusal)| refused(index, refusal))?;
        Ok(Applied {
            household: Arc::new(Self(home)),
            repeated: done.repeated,
            rows: done.rows.iter().map(write).collect(),
        })
    }

    /// Events of the history that `replay` has to know, with those that undid them. Besides these it
    /// needs all that happened since the oldest command was made.
    pub fn needed(&self, commands: Vec<String>) -> Result<Vec<Uuid>> {
        let commands = read_commands(&commands)?;
        let ids: BTreeSet<_> =
            commands.iter().flat_map(|command| self.0.needed(command).ids).collect();
        Ok(ids.into_iter().collect())
    }

    /// The commands that the server has not answered, on top of what it said last. Those that it
    /// will probably refuse do nothing. `device_id` is what the server calls this phone.
    pub fn replay(
        &self,
        commands: Vec<String>,
        user_id: Uuid,
        device_id: Uuid,
    ) -> Result<Replayed> {
        let (shown, answers) = self.0.replay(&read_commands(&commands)?, user_id, device_id);
        let rows = answers.iter().flat_map(|answer| &answer.rows).map(write).collect();
        Ok(Replayed { household: Arc::new(Self(shown)), rows })
    }

    /// Nothing that somebody has entered. The locations are there from the start.
    pub fn is_empty(&self) -> bool {
        self.0.is_empty()
    }

    /// Everything in the exported file before the history. `export_history` and `export_end`
    /// have to follow.
    pub fn export_start(&self, household: String, exported_at: Option<String>) -> Result<String> {
        let about = transfer::About {
            household,
            exported_at: exported_at.as_deref().map(str::parse).transpose().map_err(wrong)?,
            receipts: Vec::new(),
            receipt_links: Vec::new(),
        };
        Ok(self.0.export_start(about))
    }

    /// The next part of the history of an exported file, from stored event rows.
    pub fn export_history(&self, events: Vec<String>, is_first: bool) -> Result<String> {
        let events = events
            .iter()
            .map(|text| match read::<Row>(text)? {
                Row::Event(event) => Ok(event),
                _ => Err(wrong("expected an event row")),
            })
            .collect::<Result<Vec<_>>>()?;
        Ok(self.0.export_history(events, is_first))
    }

    /// Imports an exported file into an empty household. All ids are new.
    pub fn import_file(
        &self,
        file: &str,
        seed: Uuid,
        user_id: Uuid,
        now: &str,
    ) -> Result<Imported> {
        let parsed = transfer::File::read(file).map_err(|refusal| refused(0, refusal))?;
        let now = now.parse().map_err(wrong)?;
        let done = transfer::import(&parsed, &self.0, seed, user_id, now)
            .map_err(|refusal| refused(0, refusal))?;
        let clears_history =
            done.rows.iter().any(|row| !matches!(row, Row::Location(_) | Row::User(_)));
        Ok(Imported {
            is_repeated: done.is_repeated,
            change: done.change,
            rows: done.rows.iter().map(write).collect(),
            dropped_receipts: done.receipts.len().min(u32::MAX as usize) as u32,
            dropped_receipt_links: done.receipt_links.len().min(u32::MAX as usize) as u32,
            clears_history,
        })
    }

    /// Whether the server that this comes from has done some of these commands before.
    pub fn has_any_of(&self, commands: Vec<String>) -> Result<bool> {
        Ok(self.0.has_any_of(&read_commands(&commands)?))
    }

    /// The locations that these commands need on the server: `[{"id", "name", "count", "same"}]`,
    /// where `same` is the one with the same name.
    pub fn places_to_match(&self, queue: Vec<String>, server: Arc<Household>) -> Result<String> {
        Ok(write(&self.0.places_to_match(&read_commands(&queue)?, &server.0)))
    }

    /// Whether the server that this comes from would refuse some of these commands because a
    /// location was deleted meanwhile.
    pub fn lacks_locations_of(&self, commands: Vec<String>) -> Result<bool> {
        Ok(self.0.lacks_locations_of(&read_commands(&commands)?))
    }

    /// Barcodes for the server to look up before it gets the commands.
    pub fn codes_to_look_up(&self, queue: Vec<String>) -> Result<Vec<String>> {
        Ok(connect::codes(&self.0, &read_commands(&queue)?).into_iter().collect())
    }

    /// Products of which `server` does not have as many as this phone, once it has answered
    /// everything: `[{"product_id", "name", "here", "there"}]`. Without those that others have
    /// changed the stock of (`touched`).
    pub fn differences(&self, server: Arc<Household>, touched: Vec<Uuid>) -> String {
        write(&self.0.differences(&server.0, &touched.into_iter().collect()))
    }

    /// Everything that is on this phone, for an empty household on a server, see `connect.rs`.
    /// `queue` are the commands since `done`, which were prepared before, and `places` says which
    /// location of the server each one here becomes. `renaming` gives them other ids, for a server
    /// that has refused all of them before.
    pub fn prepare(
        &self,
        queue: Vec<String>,
        done: Vec<String>,
        server: Arc<Household>,
        places: HashMap<Uuid, Uuid>,
        now: &str,
        renaming: Option<Uuid>,
    ) -> Result<Prepared> {
        let prepared = connect::prepare(
            &self.0,
            &read_commands(&queue)?,
            &read_commands(&done)?,
            &server.0,
            &places.into_iter().collect(),
            now.parse().map_err(wrong)?,
            renaming,
        );
        let commands = prepared.commands.iter().map(Command::write).collect();
        Ok(Prepared { commands, has_history: prepared.has_history })
    }

    /// Like `places_to_match` and `codes_to_look_up`, for what is on this phone now. Its history
    /// stays here.
    pub fn places_in_use(&self, server: Arc<Household>) -> String {
        write(&self.0.places_in_use(&server.0))
    }

    pub fn codes_in_use(&self) -> Vec<String> {
        connect::codes_in_use(&self.0).into_iter().collect()
    }

    /// Whether everything on the server came from this phone, and nobody else has used it. `own`
    /// are the ids of all commands it has ever made for a server. Needs the history of `server`.
    pub fn is_origin_of(&self, server: Arc<Household>, own: Vec<Uuid>) -> bool {
        self.0.is_origin_of(&server.0, &own.into_iter().collect())
    }

    /// What the server lacks of what is on this phone now, see `merge.rs`. Needs the history of
    /// `server`.
    pub fn merge(&self, server: Arc<Household>, request: MergeRequest) -> Result<Merged> {
        let MergeRequest { places, matches, adds_up, own, updates, seed, now } = request;
        let merged = merge::merge(merge::Request {
            phone: &self.0,
            server: &server.0,
            places: &places.into_iter().collect(),
            matches: &matches.into_iter().collect(),
            food: if adds_up { Food::Other } else { Food::Same },
            own: &own.into_iter().collect(),
            updates,
            seed,
            now: now.parse().map_err(wrong)?,
        });
        Ok(Merged {
            commands: merged.commands.iter().map(Command::write).collect(),
            matches: merged.matches.iter().map(|(id, there)| (*id, *there)).collect(),
            outcome: write(&merged),
        })
    }

    pub fn location(&self, id: Uuid) -> Option<String> {
        self.0.locations.get(&id).map(write)
    }

    /// Also if it is empty by now.
    pub fn lot(&self, id: Uuid) -> Option<String> {
        self.0.lots.get(&id).map(write)
    }

    /// What the parent product was merged into, or itself.
    pub fn current_parent(&self, id: Uuid) -> Uuid {
        self.0.current(Thing::Parent, id)
    }

    /// `today` is a date such as `2026-12-24`.
    pub fn stock(&self, today: &str) -> Result<String> {
        Ok(write(&self.0.stock(today.parse().map_err(wrong)?)))
    }

    pub fn products(&self) -> String {
        write(&self.0.list_products())
    }

    pub fn parents(&self, query: &str) -> String {
        write(&self.0.search_parents(query))
    }

    pub fn parent(&self, id: Uuid) -> Result<String> {
        self.0.parent_detail(id).map(|parent| write(&parent)).map_err(|no| refused(0, no))
    }

    pub fn product(&self, id: Uuid) -> Option<String> {
        self.0.product(id).as_ref().map(write)
    }

    pub fn inbox(&self) -> String {
        write(&self.0.list_inbox())
    }

    pub fn inbox_item(&self, id: Uuid) -> Option<String> {
        self.0.inbox_item(id).as_ref().map(write)
    }

    pub fn look_up(&self, code: &str) -> Result<String> {
        self.0.look_up(code).map(|found| write(&found)).map_err(|no| refused(0, no))
    }

    /// One of the events that were added or have just been made.
    pub fn event(&self, id: Uuid) -> Option<String> {
        self.0.event(id).as_ref().map(write)
    }

    /// The same with what the app needs after sending it.
    pub fn event_result(&self, id: Uuid, replayed: bool) -> Option<String> {
        self.0.event_result(id, replayed).as_ref().map(write)
    }
}
