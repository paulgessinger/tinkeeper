//! All rows of one household in memory, and what is known about its commands.

use std::collections::{BTreeMap, BTreeSet};

use serde::Serialize;
use uuid::Uuid;

use crate::command::{Command, Content};
use crate::refusal::Refusal;
use crate::rows::{
    Event, Gone, InboxItem, Location, Lot, Parent, Product, Record, Row, Thing, User,
};

/// On the server this can be kept from one request to the next, as long as `change` is the number
/// in the database.
///
/// Everything has to be loaded except the history and the commands. Of those, `apply` needs the
/// commands with the ids that are sent, the events that are to be undone, and those that undid
/// them. What `answer` needs is more, see `needed`.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Household {
    /// Goes up with every transaction that changes something.
    pub change: i64,
    pub users: BTreeMap<Uuid, User>,
    pub locations: BTreeMap<Uuid, Location>,
    pub parents: BTreeMap<Uuid, Parent>,
    pub products: BTreeMap<Uuid, Product>,
    pub lots: BTreeMap<Uuid, Lot>,
    pub events: BTreeMap<Uuid, Event>,
    pub inbox: BTreeMap<Uuid, InboxItem>,
    pub gone: BTreeMap<(Thing, Uuid), Gone>,
    pub records: BTreeMap<String, Record>,
    /// By the id of the command
    pub answered: BTreeMap<Uuid, Answered>,
}

/// What came out of a command, to answer the same when it is sent again.
#[derive(Clone, Debug, PartialEq)]
pub struct Answered {
    pub content: Content,
    pub refusal: Option<Refusal>,
}

/// What `answer` needs to know of the history and the commands, for one command.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Needed {
    /// Commands and events with these ids, and the events that undid them
    pub ids: BTreeSet<Uuid>,
    /// All events of this product after `seen` for which `Event::is_transfer` is true, also what
    /// was undone, and those that undid them
    pub transfers_of: Option<Uuid>,
}

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Key {
    User(Uuid),
    Location(Uuid),
    Parent(Uuid),
    Product(Uuid),
    Lot(Uuid),
    Event(Uuid),
    Inbox(Uuid),
    Gone(Thing, Uuid),
    Record(String),
}

impl Row {
    fn key(&self) -> Key {
        match self {
            Self::User(row) => Key::User(row.id),
            Self::Location(row) => Key::Location(row.id),
            Self::Parent(row) => Key::Parent(row.id),
            Self::Product(row) => Key::Product(row.id),
            Self::Lot(row) => Key::Lot(row.id),
            Self::Event(row) => Key::Event(row.id),
            Self::Inbox(row) => Key::Inbox(row.id),
            Self::Gone(row) => Key::Gone(row.thing, row.id),
            Self::Record(row) => Key::Record(row.code.clone()),
        }
    }
}

impl Household {
    /// Takes over a row from the database or the server.
    pub fn load(&mut self, row: Row) {
        if let Row::Gone(gone) = &row {
            self.remove(&gone_key(gone));
        }
        self.insert(row);
    }

    /// All rows, in an order in which each only refers to those before it.
    pub fn rows(&self) -> impl Iterator<Item = Row> {
        let users = self.users.values().cloned().map(Row::User);
        users
            .chain(self.locations.values().cloned().map(Row::Location))
            .chain(self.parents.values().cloned().map(Row::Parent))
            .chain(self.records.values().cloned().map(Row::Record))
            .chain(self.products.values().cloned().map(Row::Product))
            .chain(self.lots.values().cloned().map(Row::Lot))
            .chain(self.events.values().cloned().map(Row::Event))
            .chain(self.inbox.values().cloned().map(Row::Inbox))
            .chain(self.gone.values().cloned().map(Row::Gone))
    }

    /// Without what does not have to be loaded: the history and the commands.
    pub fn forget_history(&mut self) {
        self.events.clear();
        self.answered.clear();
    }

    /// Ask again once the events with the `ids` are loaded: only they tell which product an undo
    /// is about.
    pub fn needed(&self, command: &Command) -> Needed {
        let mut ids = BTreeSet::from([command.id]);
        let product_id = match &command.content {
            Content::Use(take) | Content::Discard(take) => Some(take.lot.product_id),
            Content::Move(change) => Some(change.lot.product_id),
            Content::SetExpiry(change) => Some(change.lot.product_id),
            Content::SetWeight(change) => Some(change.lot.product_id),
            Content::SetLeft(change) => Some(change.lot.product_id),
            Content::Undo(undo) => {
                ids.insert(undo.event_id);
                self.events.get(&undo.event_id).map(|event| event.product_id)
            }
            Content::ResolveInbox(resolve) => {
                ids.extend(self.inbox.get(&resolve.item_id).and_then(|item| item.event_id));
                None
            }
            _ => None,
        };
        Needed { ids, transfers_of: product_id.map(|id| self.current(Thing::Product, id)) }
    }

    /// What this id stands for by now.
    pub fn current(&self, thing: Thing, id: Uuid) -> Uuid {
        let mut id = id;
        // Never a circle, because only something that is there can become something else.
        while let Some(Gone { became: Some(other), .. }) = self.gone.get(&(thing, id)) {
            id = *other;
        }
        id
    }

    pub(crate) fn is_gone(&self, thing: Thing, id: Uuid) -> bool {
        self.gone.contains_key(&(thing, id))
    }

    fn get(&self, key: &Key) -> Option<Row> {
        match key {
            Key::User(id) => self.users.get(id).cloned().map(Row::User),
            Key::Location(id) => self.locations.get(id).cloned().map(Row::Location),
            Key::Parent(id) => self.parents.get(id).cloned().map(Row::Parent),
            Key::Product(id) => self.products.get(id).cloned().map(Row::Product),
            Key::Lot(id) => self.lots.get(id).cloned().map(Row::Lot),
            Key::Event(id) => self.events.get(id).cloned().map(Row::Event),
            Key::Inbox(id) => self.inbox.get(id).cloned().map(Row::Inbox),
            Key::Gone(thing, id) => self.gone.get(&(*thing, *id)).cloned().map(Row::Gone),
            Key::Record(code) => self.records.get(code).cloned().map(Row::Record),
        }
    }

    fn insert(&mut self, row: Row) -> Option<Row> {
        match row {
            Row::User(row) => self.users.insert(row.id, row).map(Row::User),
            Row::Location(row) => self.locations.insert(row.id, row).map(Row::Location),
            Row::Parent(row) => self.parents.insert(row.id, row).map(Row::Parent),
            Row::Product(row) => self.products.insert(row.id, row).map(Row::Product),
            Row::Lot(row) => self.lots.insert(row.id, row).map(Row::Lot),
            Row::Event(row) => self.events.insert(row.id, row).map(Row::Event),
            Row::Inbox(row) => self.inbox.insert(row.id, row).map(Row::Inbox),
            Row::Gone(row) => self.gone.insert((row.thing, row.id), row).map(Row::Gone),
            Row::Record(row) => self.records.insert(row.code.clone(), row).map(Row::Record),
        }
    }

    fn remove(&mut self, key: &Key) -> Option<Row> {
        match key {
            Key::User(id) => self.users.remove(id).map(Row::User),
            Key::Location(id) => self.locations.remove(id).map(Row::Location),
            Key::Parent(id) => self.parents.remove(id).map(Row::Parent),
            Key::Product(id) => self.products.remove(id).map(Row::Product),
            Key::Lot(id) => self.lots.remove(id).map(Row::Lot),
            Key::Event(id) => self.events.remove(id).map(Row::Event),
            Key::Inbox(id) => self.inbox.remove(id).map(Row::Inbox),
            Key::Gone(thing, id) => self.gone.remove(&(*thing, *id)).map(Row::Gone),
            Key::Record(code) => self.records.remove(code).map(Row::Record),
        }
    }
}

fn gone_key(gone: &Gone) -> Key {
    match gone.thing {
        Thing::Location => Key::Location(gone.id),
        Thing::Parent => Key::Parent(gone.id),
        Thing::Product => Key::Product(gone.id),
    }
}

/// Changes a household, and can take all of it back.
pub(crate) struct Changing<'a> {
    pub household: &'a mut Household,
    /// What was there before, once for each row
    before: BTreeMap<Key, Option<Row>>,
}

impl<'a> Changing<'a> {
    pub fn new(household: &'a mut Household) -> Self {
        Self { household, before: BTreeMap::new() }
    }

    pub fn put(&mut self, row: Row) {
        if let Row::Gone(gone) = &row {
            let key = gone_key(gone);
            let before = self.household.remove(&key);
            self.before.entry(key).or_insert(before);
        }
        let key = row.key();
        let before = self.household.insert(row);
        self.before.entry(key).or_insert(before);
    }

    pub fn has_changed(&self) -> bool {
        self.before.iter().any(|(key, before)| self.household.get(key) != *before)
    }

    /// The rows that are different now. What was removed has a row in `gone`.
    pub fn finish(self) -> Vec<Row> {
        let Self { household, before } = self;
        before
            .into_iter()
            .filter_map(|(key, before)| {
                let now = household.get(&key);
                if now == before { None } else { now }
            })
            .collect()
    }

    pub fn take_back(self) {
        for (key, before) in self.before {
            match before {
                Some(row) => {
                    self.household.insert(row);
                }
                None => {
                    self.household.remove(&key);
                }
            }
        }
    }
}
