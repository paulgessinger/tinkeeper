//! Several phones that change the same household, without a connection most of the time. Answers
//! get lost, and phones do not know what others did. Afterwards everybody has to have the same.

use std::collections::{BTreeMap, BTreeSet};

use chrono::{DateTime, TimeDelta};
use fastrand::Rng;
use serde_json::{Value, json};
use tinkeeper_rules::apply::{Answer, Sender};
use tinkeeper_rules::command::Command;
use tinkeeper_rules::household::Household;
use tinkeeper_rules::rows::{Event, Lot, LotRef, Row, Time, User};
use uuid::Uuid;

const BARCODES: [&str; 5] =
    ["3017620422003", "4000000000013", "4000000000020", "4000000000037", "4000000000044"];

fn new_id(rng: &mut Rng) -> Uuid {
    uuid::Builder::from_random_bytes(rng.u128(..).to_be_bytes()).into_uuid()
}

fn time(seconds: i64) -> Time {
    DateTime::from_timestamp(1_800_000_000, 0).unwrap() + TimeDelta::seconds(seconds)
}

/// The table and the id of a row.
fn key(row: &Row) -> String {
    let row = json!(row);
    let id = if row["table"] == "record" { &row["row"]["code"] } else { &row["row"]["id"] };
    format!("{} {} {id}", row["table"], row["row"]["thing"])
}

#[derive(Default)]
struct Server {
    home: Household,
    /// What a database would have, if it only stores the rows of the answers.
    stored: Household,
    /// The number of the household when a row last changed
    changed: BTreeMap<String, i64>,
}

impl Server {
    /// With only that part of the history that `needed` asks for, as a database loads it.
    fn lean(&self, command: &Command) -> Household {
        let mut lean = self.home.clone();
        lean.forget_history();
        let ids = lean.needed(command).ids;
        for id in &ids {
            if let Some(answered) = self.home.answered.get(id) {
                lean.answered.insert(*id, answered.clone());
            }
        }
        self.load_events(&mut lean, |event| ids.contains(&event.id));
        let needed = lean.needed(command);
        assert_eq!(needed.ids, ids);
        self.load_events(&mut lean, |event| {
            Some(event.product_id) == needed.transfers_of
                && event.kind.is_transfer()
                && event.change > command.seen.unwrap_or(0)
        });
        lean
    }

    /// Also those that undid them
    fn load_events(&self, lean: &mut Household, is_wanted: impl Fn(&Event) -> bool) {
        let events = &self.home.events;
        for event in events.values() {
            let undone = event.undoes.and_then(|id| events.get(&id));
            if is_wanted(event) || undone.is_some_and(&is_wanted) {
                lean.load(Row::Event(event.clone()));
            }
        }
    }

    /// One request: commands up, answers and all rows that changed since `seen` down.
    fn sync(
        &mut self,
        seen: i64,
        commands: &[Command],
        sender: &Sender,
    ) -> (Vec<Answer>, Vec<Row>) {
        let mut answers = Vec::new();
        for command in commands {
            let command = Command::read(&command.write()).unwrap();
            let before = self.home.change;
            let mut lean = self.lean(&command);
            let answer = self.home.answer(&command, sender);
            assert_eq!(lean.answer(&command, sender), answer, "`needed` lacks something");
            assert_eq!(self.home.change, before + i64::from(!answer.rows.is_empty()));
            for row in &answer.rows {
                self.changed.insert(key(row), self.home.change);
                self.stored.load(row.clone());
            }
            answers.push(answer);
        }
        let is_new = |row: &Row| self.changed.get(&key(row)).is_none_or(|change| *change > seen);
        (answers, self.home.rows().filter(is_new).collect())
    }
}

struct Phone {
    user_id: Uuid,
    device_id: Uuid,
    confirmed: Household,
    shown: Household,
    queue: Vec<Command>,
}

impl Phone {
    fn sender(&self, now: Time) -> Sender {
        Sender { user_id: self.user_id, device_id: Some(self.device_id), now }
    }

    /// Whether it was possible, from what this phone knows.
    fn make(&mut self, rng: &mut Rng, now: Time) -> bool {
        let Some(content) = some_change(rng, &self.shown) else { return false };
        let seen = Some(self.confirmed.change);
        let command = json!({
            "id": new_id(rng), "made_at": now, "seen": seen, "content": content
        });
        let command = Command::read(&command.to_string()).unwrap();
        if self.shown.apply(std::slice::from_ref(&command), &self.sender(now)).is_err() {
            return false;
        }
        self.queue.push(command);
        // What it shows now is what it would show after starting again.
        let (again, _) = self.confirmed.replay(&self.queue, self.user_id, self.device_id);
        assert!(again == self.shown, "{:#?}", self.queue.last());
        true
    }

    fn sync(&mut self, rng: &mut Rng, server: &mut Server, now: Time, outcome: &mut Outcome) {
        let count = rng.usize(0..=self.queue.len());
        let sender = self.sender(now);
        let (answers, rows) = server.sync(self.confirmed.change, &self.queue[..count], &sender);
        if outcome.is_lossy && rng.u8(..4) == 0 {
            return; // The answer is lost, and the phone sends the same again later.
        }
        for (answer, command) in answers.iter().zip(&self.queue) {
            outcome.count(answer, command);
        }
        self.queue.drain(..count);
        for row in rows {
            self.confirmed.load(row);
        }
        self.confirmed.change = server.home.change;
        self.shown = self.confirmed.replay(&self.queue, self.user_id, self.device_id).0;
    }
}

#[derive(Default)]
struct Outcome {
    is_lossy: bool,
    seen: BTreeMap<String, usize>,
}

impl Outcome {
    fn count(&mut self, answer: &Answer, command: &Command) {
        let kind = json!(command.content)["type"].as_str().unwrap().to_owned();
        let what = match &answer.refusal {
            Some(refusal) => format!("{kind}: {:?}", refusal.code),
            None if answer.is_repeated => "repeated".into(),
            None if answer.rows.is_empty() => format!("{kind}: nothing to do"),
            None => "done".into(),
        };
        *self.seen.entry(what).or_default() += 1;
        for row in &answer.rows {
            match row {
                Row::Gone(gone) if gone.became.is_some() => {
                    *self.seen.entry("became another".into()).or_default() += 1;
                }
                Row::Event(event) if event.short > 0 => {
                    *self.seen.entry("short".into()).or_default() += 1;
                }
                _ => {}
            }
        }
    }
}

fn some<T: Copy>(rng: &mut Rng, from: &[T]) -> Option<T> {
    rng.choice(from.iter().copied())
}

/// Few names, barcodes and items, so that the phones often mean the same.
fn some_change(rng: &mut Rng, home: &Household) -> Option<Value> {
    let locations: Vec<_> = home.locations.keys().copied().collect();
    let parents: Vec<_> =
        home.parents.values().filter(|p| p.deleted_at.is_none()).map(|p| p.id).collect();
    let products: Vec<_> =
        home.products.values().filter(|p| p.deleted_at.is_none()).map(|p| p.id).collect();
    let lots: Vec<&Lot> = home.lots.values().filter(|lot| lot.count > 0).collect();
    let waiting: Vec<_> =
        home.inbox.values().filter(|item| item.is_waiting()).map(|item| item.id).collect();
    let events: Vec<_> = home.events.keys().copied().collect();
    let name = *rng.choice(&["Pasta", "PASTA", "Rice", "Milk", "Eggs", "Beans"]).unwrap();
    let place = *rng.choice(&["Pantry", "Cellar", "Freezer", "Attic"]).unwrap();
    let code = *rng.choice(&BARCODES).unwrap();
    let date = *rng.choice(&[None, None, Some("2027-05-01"), Some("2027-06-01")]).unwrap();
    let weight = *rng.choice(&[None, None, None, Some(480), Some(500)]).unwrap();
    let lot = some(rng, &lots);
    let lot_ref: Option<LotRef> = lot.map(Lot::of);
    let count = lot.map_or(1, |lot| rng.i64(1..=lot.count));

    Some(match rng.u8(..60) {
        _ if locations.is_empty() => {
            json!({"type": "create_location", "location_id": new_id(rng), "name": place})
        }
        0..14 => json!({
            "type": "add", "product_id": some(rng, &products)?,
            "location_id": some(rng, &locations)?, "expires_on": date, "weight": weight,
            "count": rng.i64(1..4),
        }),
        14..22 => json!({"type": "use", "lot": lot_ref?, "count": count}),
        22..24 => json!({"type": "discard", "lot": lot_ref?, "count": count}),
        24..28 => json!({
            "type": "move", "lot": lot_ref?, "count": count,
            "location_id": some(rng, &locations)?,
        }),
        28..30 => json!({
            "type": "set_expiry", "lot": lot_ref?, "count": count, "expires_on": date
        }),
        30 => json!({"type": "set_weight", "lot": lot_ref?, "count": count, "weight": weight}),
        31 => {
            json!({"type": "correct", "lot": lot_ref?, "delta": rng.i64(-count..=2)})
        }
        32..37 => json!({"type": "undo", "event_id": some(rng, &events)?}),
        37..39 => json!({
            "type": "add_to_inbox", "item_id": new_id(rng), "code": code, "scans": 2,
            "location_id": some(rng, &locations),
        }),
        39..42 => {
            let item = &home.inbox[&some(rng, &waiting)?];
            json!({
                "type": "resolve_inbox", "item_id": item.id, "product_id": home.owner(&item.code)?,
                "location_id": some(rng, &locations)?,
            })
        }
        42 => json!({"type": "discard_inbox", "item_id": some(rng, &waiting)?}),
        43 => json!({"type": "create_location", "location_id": new_id(rng), "name": place}),
        44 => match rng.bool() {
            true => json!({
                "type": "rename_location", "location_id": some(rng, &locations)?, "name": place
            }),
            false => json!({"type": "delete_location", "location_id": some(rng, &locations)?}),
        },
        45..48 => json!({
            "type": "create_parent", "parent_id": new_id(rng), "name": name,
            "default_location_id": some(rng, &locations)?,
            "minimum": rng.bool().then(|| json!({"value": 2, "unit": "items"})),
        }),
        48..50 => json!({
            "type": "edit_parent", "parent_id": some(rng, &parents)?,
            "name": rng.bool().then_some(name), "asks_for_weight": rng.bool(),
            "default_location_id": rng.bool().then(|| some(rng, &locations)),
            "no_minimum": rng.bool(),
        }),
        50 => json!({"type": "delete_parent", "parent_id": some(rng, &parents)?}),
        51 => json!({
            "type": "merge_parent", "parent_id": some(rng, &parents)?,
            "into_id": some(rng, &parents)?,
        }),
        52..55 => json!({
            "type": "create_product", "product_id": new_id(rng), "parent_id": some(rng, &parents)?,
            "barcode": rng.bool().then(|| json!({"code": code, "items_per_scan": 6})),
            "edits": {"brand": rng.bool().then_some("Mutti"), "shape": "tin"},
        }),
        55..57 => json!({
            "type": "edit_product", "product_id": some(rng, &products)?,
            "parent_id": rng.bool().then(|| some(rng, &parents)),
            "edits": {
                "shape": rng.bool().then_some("box"),
                "look": rng.bool().then(|| json!({"drawing": "tin", "palette": "navy"})),
            },
            "clear": if rng.bool() { json!(["brand"]) } else { json!([]) },
        }),
        57 => json!({"type": "delete_product", "product_id": some(rng, &products)?}),
        58 => json!({
            "type": "set_barcode", "product_id": some(rng, &products)?, "code": code,
            "items_per_scan": rng.i64(1..3),
        }),
        _ => json!({
            "type": "remove_barcode", "product_id": some(rng, &products)?, "code": code
        }),
    })
}

/// What has to be true for every household, whatever happened.
fn check(home: &Household) {
    let mut sums: BTreeMap<Uuid, i64> = BTreeMap::new();
    for event in home.events.values() {
        assert!(home.products.contains_key(&event.product_id));
        assert!(event.undoes.is_none_or(|id| home.events.contains_key(&id)));
        for change in &event.changes {
            *sums.entry(change.lot_id).or_default() += change.delta;
        }
    }
    for lot in home.lots.values() {
        assert!(lot.count >= 0);
        assert_eq!(lot.count, sums.remove(&lot.id).unwrap_or(0), "{lot:?}");
        assert_eq!(lot.id, lot.of().id());
        assert!(home.locations.contains_key(&lot.location_id));
        let is_deleted = home.products[&lot.product_id].deleted_at.is_some();
        assert!(!is_deleted || lot.count == 0);
    }
    assert!(sums.is_empty());

    let undone: Vec<_> = home.events.values().filter_map(|event| event.undoes).collect();
    assert_eq!(undone.len(), undone.iter().collect::<BTreeSet<_>>().len());

    let live = || home.parents.values().filter(|parent| parent.deleted_at.is_none());
    let names: BTreeSet<_> = live().map(|parent| parent.name.to_lowercase()).collect();
    assert_eq!(names.len(), live().count());
    for parent in home.parents.values() {
        assert_eq!(parent.default_location_id.is_none(), parent.deleted_at.is_some());
        assert!(parent.default_location_id.is_none_or(|id| home.locations.contains_key(&id)));
    }
    let places: BTreeSet<_> = home.locations.values().map(|l| l.name.to_lowercase()).collect();
    assert_eq!(places.len(), home.locations.len());

    let mut codes = BTreeSet::new();
    for product in home.products.values() {
        let parent = &home.parents[&product.parent_id];
        assert!(parent.deleted_at.is_none() || product.deleted_at.is_some());
        assert!(product.barcodes.iter().all(|barcode| codes.insert(&barcode.code)));
    }
    for item in home.inbox.values() {
        assert!(item.event_id.is_none_or(|id| home.events.contains_key(&id)));
        assert!(item.location_id.is_none_or(|id| home.locations.contains_key(&id)));
    }
    for gone in home.gone.values().filter(|gone| gone.became.is_some()) {
        let now = home.current(gone.thing, gone.id);
        assert!(home.rows().any(|row| json!(row)["row"]["id"] == json!(now)));
    }
}

#[test]
fn everybody_ends_up_with_the_same() {
    let rounds = std::env::var("ROUNDS").map_or(300, |rounds| rounds.parse().unwrap());
    let mut outcome = Outcome::default();
    for seed in 0..rounds {
        let mut rng = Rng::with_seed(seed);
        let mut server = Server::default();
        let mut phones = Vec::new();
        for number in 0..rng.usize(2..5) {
            // Two of the phones belong to the same person.
            let user = User { id: Uuid::from_u128(1 + number as u128 / 2), name: "Anna".into() };
            server.home.load(Row::User(user.clone()));
            server.stored.load(Row::User(user.clone()));
            phones.push(Phone {
                user_id: user.id,
                device_id: new_id(&mut rng),
                confirmed: Household::default(),
                shown: Household::default(),
                queue: Vec::new(),
            });
        }
        outcome.is_lossy = true;
        let sync_chance = *rng.choice(&[0.03, 0.1, 0.5]).unwrap();
        for second in 0..400 {
            let phone = rng.choice(phones.iter_mut()).unwrap();
            // Some clocks are ahead or behind.
            let made_at = time(second + (phone.device_id.as_u128() % 7) as i64 * 60 - 180);
            if rng.f64() < sync_chance {
                phone.sync(&mut rng, &mut server, time(second), &mut outcome);
                check(&server.home);
            } else {
                phone.make(&mut rng, made_at);
            }
            check(&phone.shown);
        }

        outcome.is_lossy = false;
        while phones.iter().any(|phone| !phone.queue.is_empty()) {
            for phone in &mut phones {
                phone.sync(&mut rng, &mut server, time(500), &mut outcome);
            }
        }
        check(&server.home);
        let rows: Vec<_> = server.home.rows().collect();
        assert!(server.stored.rows().eq(rows.iter().cloned()), "seed {seed}: answers lack rows");
        for phone in &mut phones {
            phone.sync(&mut rng, &mut server, time(501), &mut outcome);
            assert!(phone.confirmed.rows().eq(rows.iter().cloned()), "seed {seed}");
            assert!(phone.shown == phone.confirmed, "seed {seed}");
        }
    }

    // Otherwise the test would not be about what it is meant for.
    for (what, count) in &outcome.seen {
        println!("{count:7} {what}");
    }
    for what in ["done", "repeated", "became another", "short", "undo: nothing to do"] {
        assert!(outcome.seen.contains_key(what), "never happened: {what}");
    }
    assert!(outcome.seen.keys().any(|what| what.ends_with("NotEnoughStock")));
}
