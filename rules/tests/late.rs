//! Commands that arrive after others have changed something: what is done without asking, and what
//! is refused, so that the app can list it. The table "Changes that overlap" in
//! `docs/plans/local-mode.md` has the same cases.

use chrono::{DateTime, TimeDelta};
use serde_json::{Value, json};
use tinkeeper_rules::apply::{Answer, Sender};
use tinkeeper_rules::command::Command;
use tinkeeper_rules::household::Household;
use tinkeeper_rules::refusal::Code;
use tinkeeper_rules::rows::{Event, LotRef, Part, ProductField, Row, Thing, Time, Unit, User};
use uuid::Uuid;

const PANTRY: Uuid = Uuid::from_u128(11);
const CELLAR: Uuid = Uuid::from_u128(12);
const FREEZER: Uuid = Uuid::from_u128(13);
const PASTA: Uuid = Uuid::from_u128(21);
const RICE: Uuid = Uuid::from_u128(22);
const PENNE: Uuid = Uuid::from_u128(31);
const BASMATI: Uuid = Uuid::from_u128(32);
const CODE: &str = "3017620422003";

const ANNA: Uuid = Uuid::from_u128(1);
const BEN: Uuid = Uuid::from_u128(2);

struct Server {
    home: Household,
    last: u128,
}

/// Who sends something, and what the phone knew.
#[derive(Clone, Copy)]
struct Phone {
    user_id: Uuid,
    seen: i64,
}

fn time(minutes: i64) -> Time {
    DateTime::from_timestamp(1_800_000_000, 0).unwrap() + TimeDelta::minutes(minutes)
}

impl Server {
    /// Pasta with penne, rice with basmati, and three places. Nothing is at home.
    fn new() -> Self {
        let mut home = Household::default();
        for (id, name) in [(ANNA, "Anna"), (BEN, "Ben")] {
            home.load(Row::User(User { id, name: name.into() }));
        }
        let mut server = Self { home, last: 1000 };
        let anna = server.phone(ANNA);
        for (id, name) in [(PANTRY, "Pantry"), (CELLAR, "Cellar"), (FREEZER, "Freezer")] {
            let new = json!({"type": "create_location", "location_id": id, "name": name});
            server.done(anna, new);
        }
        for (id, name) in [(PASTA, "Pasta"), (RICE, "Rice")] {
            server.done(anna, create_parent(id, name));
        }
        server.done(anna, create_product(PENNE, PASTA, None));
        server.done(anna, create_product(BASMATI, RICE, Some(CODE)));
        server
    }

    /// One that knows everything until now.
    fn phone(&self, user_id: Uuid) -> Phone {
        Phone { user_id, seen: self.home.change }
    }

    fn send_as(&mut self, phone: Phone, id: Uuid, content: Value) -> Answer {
        let now = time(self.last as i64);
        let command = json!({"id": id, "made_at": now, "seen": phone.seen, "content": content});
        let command = Command::read(&command.to_string()).unwrap();
        let user_id = phone.user_id;
        self.home.answer(&command, &Sender { user_id, device_id: Some(user_id), now })
    }

    fn send(&mut self, phone: Phone, content: Value) -> (Uuid, Answer) {
        self.last += 1;
        let id = Uuid::from_u128(self.last);
        (id, self.send_as(phone, id, content))
    }

    fn done(&mut self, phone: Phone, content: Value) -> Uuid {
        let (id, answer) = self.send(phone, content);
        assert_eq!(answer.refusal, None);
        id
    }

    /// Nothing changed, and nobody has to do anything about it.
    fn ignored(&mut self, phone: Phone, content: Value) {
        let before: Vec<_> = self.home.rows().collect();
        let (_, answer) = self.send(phone, content);
        assert_eq!((answer.refusal, answer.rows), (None, vec![]));
        assert!(self.home.rows().eq(before));
    }

    fn refused(&mut self, phone: Phone, content: Value, code: Code) {
        let before: Vec<_> = self.home.rows().collect();
        let (_, answer) = self.send(phone, content);
        assert_eq!(answer.refusal.map(|refusal| refusal.code), Some(code));
        assert!(self.home.rows().eq(before));
    }

    fn event(&self, id: Uuid) -> &Event {
        &self.home.events[&id]
    }

    fn count(&self, lot: LotRef) -> i64 {
        self.home.lots.get(&lot.id()).map_or(0, |lot| lot.count)
    }

    fn counts<const N: usize>(&self, lots: [LotRef; N]) -> [i64; N] {
        lots.map(|lot| self.count(lot))
    }

    fn total(&self, product_id: Uuid) -> i64 {
        self.home.product(product_id).unwrap().count
    }
}

fn create_parent(id: Uuid, name: &str) -> Value {
    json!({"type": "create_parent", "parent_id": id, "name": name, "default_location_id": PANTRY})
}

fn create_product(id: Uuid, parent_id: Uuid, code: Option<&str>) -> Value {
    let barcode = code.map(|code| json!({"code": code, "items_per_scan": 1}));
    json!({
        "type": "create_product", "product_id": id, "parent_id": parent_id, "barcode": barcode,
        "edits": {"name": "Mine"},
    })
}

fn penne(location_id: Uuid) -> LotRef {
    LotRef { product_id: PENNE, location_id, expires_on: None, weight: None, left: None }
}

fn dated(lot: LotRef, date: &str) -> LotRef {
    LotRef { expires_on: Some(date.parse().unwrap()), ..lot }
}

fn add(lot: LotRef, count: i64) -> Value {
    let LotRef { product_id, location_id, expires_on, weight, left } = lot;
    json!({
        "type": "add", "product_id": product_id, "location_id": location_id,
        "expires_on": expires_on, "weight": weight, "left": left, "count": count,
    })
}

fn take(lot: LotRef, count: i64) -> Value {
    json!({"type": "use", "lot": lot, "count": count})
}

fn move_to(lot: LotRef, count: i64, location_id: Uuid) -> Value {
    json!({"type": "move", "lot": lot, "count": count, "location_id": location_id})
}

fn set_expiry(lot: LotRef, count: i64, date: &str) -> Value {
    json!({"type": "set_expiry", "lot": lot, "count": count, "expires_on": date})
}

fn undo(id: Uuid) -> Value {
    json!({"type": "undo", "event_id": id})
}

/// Both know of this many penne in the pantry.
fn with_penne(count: i64) -> (Server, Phone, Phone) {
    let mut server = Server::new();
    server.done(server.phone(ANNA), add(penne(PANTRY), count));
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    (server, anna, ben)
}

// Taking out

#[test]
fn both_put_in_and_take_out() {
    let (mut server, anna, ben) = with_penne(5);
    server.done(anna, add(penne(PANTRY), 2));
    server.done(ben, add(penne(PANTRY), 1));
    server.done(anna, take(penne(PANTRY), 1));
    server.done(ben, take(penne(PANTRY), 3));
    assert_eq!(server.count(penne(PANTRY)), 4);
}

#[test]
fn both_take_the_last_one() {
    let (mut server, anna, ben) = with_penne(1);
    server.done(anna, take(penne(PANTRY), 1));
    let late = server.done(ben, take(penne(PANTRY), 1));
    assert_eq!(server.count(penne(PANTRY)), 0);
    assert_eq!((server.event(late).changes.len(), server.event(late).short), (0, 1));
    // There is nothing to see in the history, and nothing comes back.
    assert!(server.home.history(None, 10).unwrap().events.iter().all(|event| event.id != late));
    server.done(ben, undo(late));
    assert_eq!(server.count(penne(PANTRY)), 0);
}

#[test]
fn undo_gives_back_only_what_was_taken() {
    let (mut server, anna, ben) = with_penne(3);
    server.done(anna, take(penne(PANTRY), 1));
    let late = server.done(ben, take(penne(PANTRY), 3));
    assert_eq!((server.count(penne(PANTRY)), server.event(late).short), (0, 1));
    server.done(ben, undo(late));
    assert_eq!(server.count(penne(PANTRY)), 2);
}

#[test]
fn nobody_can_say_which_others_were_meant() {
    let (mut server, anna, ben) = with_penne(1);
    server.done(anna, add(dated(penne(CELLAR), "2027-05-01"), 2));
    server.done(anna, take(penne(PANTRY), 1));
    server.refused(ben, take(penne(PANTRY), 1), Code::NotEnoughStock);
    // Also if it is only about some of them
    server.done(anna, add(penne(PANTRY), 1));
    server.refused(ben, take(penne(PANTRY), 2), Code::NotEnoughStock);
}

#[test]
fn taking_out_of_a_product_that_was_deleted() {
    let (mut server, anna, ben) = with_penne(1);
    server.done(anna, take(penne(PANTRY), 1));
    server.done(anna, json!({"type": "delete_product", "product_id": PENNE}));
    // It could only be deleted because nothing was left, so there is nothing to ask.
    let late = server.done(ben, take(penne(PANTRY), 1));
    assert_eq!(server.event(late).short, 1);
    server.refused(ben, add(penne(PANTRY), 1), Code::NotFound);
}

#[test]
fn somebody_who_waits_is_still_told() {
    let (mut server, anna, _) = with_penne(1);
    let command = |id: u128, content: Value| {
        let command = json!({"id": Uuid::from_u128(id), "made_at": time(9000), "content": content});
        Command::read(&command.to_string()).unwrap()
    };
    let sender = Sender { user_id: anna.user_id, device_id: None, now: time(9000) };
    let before = server.home.clone();
    let form = [command(1, add(penne(CELLAR), 1)), command(2, take(penne(PANTRY), 2))];
    let (index, refusal) = server.home.apply(&form, &sender).unwrap_err();
    assert_eq!((index, refusal.code), (1, Code::NotEnoughStock));
    // Nothing of the form was done, and its ids can be used again after correcting it.
    assert_eq!(server.home, before);
    let form = [form[0].clone(), command(2, take(penne(PANTRY), 1))];
    let applied = server.home.apply(&form, &sender).unwrap();
    assert_eq!(applied.repeated, [false, false]);
    assert_eq!(server.home.change, before.change + 1);
    assert_eq!(server.home.apply(&form, &sender).unwrap().repeated, [true, true]);
    assert_eq!(server.counts([penne(PANTRY), penne(CELLAR)]), [0, 1]);
}

// Items that were moved, or got another date

#[test]
fn an_item_is_followed_to_where_it_went() {
    let (mut server, anna, ben) = with_penne(1);
    server.done(anna, add(penne(FREEZER), 5));
    server.done(anna, move_to(penne(PANTRY), 1, CELLAR));
    server.done(anna, set_expiry(penne(CELLAR), 1, "2027-05-01"));
    let late = server.done(ben, take(penne(PANTRY), 1));
    let there = dated(penne(CELLAR), "2027-05-01");
    assert_eq!(server.counts([penne(PANTRY), there, penne(FREEZER)]), [0, 0, 5]);
    assert_eq!(server.event(late).short, 0);
    server.done(ben, undo(late));
    assert_eq!(server.count(there), 1);
}

#[test]
fn only_as_many_are_followed_as_were_moved() {
    let (mut server, anna, ben) = with_penne(3);
    server.done(anna, add(penne(CELLAR), 5));
    server.done(anna, take(penne(PANTRY), 2));
    server.done(anna, move_to(penne(PANTRY), 1, CELLAR));
    server.refused(ben, take(penne(PANTRY), 2), Code::NotEnoughStock);
    server.done(ben, take(penne(PANTRY), 1));
    assert_eq!(server.count(penne(CELLAR)), 5);
}

#[test]
fn not_if_they_went_to_several_places() {
    let (mut server, anna, ben) = with_penne(2);
    server.done(anna, move_to(penne(PANTRY), 1, CELLAR));
    server.done(anna, move_to(penne(PANTRY), 1, FREEZER));
    server.refused(ben, take(penne(PANTRY), 1), Code::NotEnoughStock);
    // All of them are clear again.
    server.done(anna, take(penne(CELLAR), 1));
    server.done(ben, take(penne(PANTRY), 1));
    assert_eq!(server.total(PENNE), 0);
}

#[test]
fn not_if_the_phone_knew_of_the_move() {
    // Moved long ago
    let (mut server, anna, _) = with_penne(2);
    server.done(anna, move_to(penne(PANTRY), 1, CELLAR));
    let ben = server.phone(BEN);
    server.done(anna, take(penne(PANTRY), 1));
    server.refused(ben, take(penne(PANTRY), 1), Code::NotEnoughStock);

    // Moved by the same phone, which the server hears at the same time
    let (mut server, anna, ben) = with_penne(2);
    server.done(anna, take(penne(PANTRY), 1));
    server.done(ben, move_to(penne(PANTRY), 1, CELLAR));
    server.refused(ben, take(penne(PANTRY), 1), Code::NotEnoughStock);

    // Moved back
    let (mut server, anna, ben) = with_penne(1);
    let moved = server.done(anna, move_to(penne(PANTRY), 1, CELLAR));
    server.done(anna, undo(moved));
    server.done(anna, take(penne(PANTRY), 1));
    server.done(anna, add(penne(CELLAR), 1));
    server.refused(ben, take(penne(PANTRY), 1), Code::NotEnoughStock);
}

#[test]
fn both_move_the_same_item() {
    let (mut server, anna, ben) = with_penne(1);
    server.done(anna, move_to(penne(PANTRY), 1, CELLAR));
    let same = server.done(ben, move_to(penne(PANTRY), 1, CELLAR));
    assert_eq!((server.count(penne(CELLAR)), server.event(same).changes.len()), (1, 0));
    // The last one to arrive wins.
    let carol = Phone { user_id: Uuid::from_u128(3), ..ben };
    server.done(carol, move_to(penne(PANTRY), 1, FREEZER));
    assert_eq!(server.counts([penne(PANTRY), penne(CELLAR), penne(FREEZER)]), [0, 0, 1]);
}

#[test]
fn moving_what_was_taken_out() {
    let (mut server, anna, ben) = with_penne(2);
    server.done(anna, take(penne(PANTRY), 1));
    let late = server.done(ben, move_to(penne(PANTRY), 2, CELLAR));
    assert_eq!((server.count(penne(CELLAR)), server.event(late).short), (1, 1));
    let shown = server.home.event_result(late, false).unwrap().event;
    assert_eq!(shown.moved.unwrap().count, 1);
    server.done(anna, take(penne(CELLAR), 1));
    server.done(ben, set_expiry(penne(PANTRY), 1, "2027-05-01"));
    assert_eq!(server.total(PENNE), 0);
}

#[test]
fn corrections_are_about_one_place() {
    let (mut server, anna, ben) = with_penne(1);
    server.done(anna, move_to(penne(PANTRY), 1, CELLAR));
    // Ben has seen that it is not there.
    let late = json!({"type": "correct", "lot": penne(PANTRY), "delta": -1});
    let late = server.done(ben, late);
    assert_eq!((server.count(penne(CELLAR)), server.event(late).short), (1, 1));
}

// Taking a part out of something

const EGGS: Uuid = Uuid::from_u128(23);
const BOX: Uuid = Uuid::from_u128(33);

/// A box of six in the pantry, with this many left if it was started
fn eggs(left: Option<i64>) -> LotRef {
    let left = left.map(|value| Part { value, unit: Unit::Pieces });
    LotRef { product_id: BOX, left, ..penne(PANTRY) }
}

fn take_eggs(left: Option<i64>, value: i64) -> Value {
    let amount = json!({"value": value, "unit": "pieces"});
    json!({"type": "use", "lot": eggs(left), "count": 1, "amount": amount})
}

/// Both know of this many boxes with six eggs.
fn with_eggs(count: i64) -> (Server, Phone, Phone) {
    let mut server = Server::new();
    let anna = server.phone(ANNA);
    server.done(anna, create_parent(EGGS, "Eggs"));
    server.done(
        anna,
        json!({
            "type": "create_product", "product_id": BOX, "parent_id": EGGS,
            "edits": {"size": {"value": 6, "unit": "pieces"}},
        }),
    );
    server.done(anna, add(eggs(None), count));
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    (server, anna, ben)
}

fn pieces(value: i64) -> Option<Part> {
    Some(Part { value, unit: Unit::Pieces })
}

#[test]
fn both_take_eggs_out_of_the_same_box() {
    let (mut server, anna, ben) = with_eggs(1);
    server.done(anna, take_eggs(None, 2));
    server.done(ben, take_eggs(None, 3));
    assert_eq!(server.counts([eggs(None), eggs(Some(4)), eggs(Some(1))]), [0, 0, 1]);
}

#[test]
fn both_open_a_box_if_there_are_two() {
    let (mut server, anna, ben) = with_eggs(2);
    server.done(anna, take_eggs(None, 2));
    server.done(ben, take_eggs(None, 3));
    // Nobody knows whether it was the same one, but there are as many eggs either way.
    assert_eq!(server.counts([eggs(None), eggs(Some(4)), eggs(Some(3))]), [0, 1, 1]);
}

#[test]
fn both_take_more_than_there_is() {
    let (mut server, anna, ben) = with_eggs(1);
    server.done(anna, take_eggs(None, 4));
    let late = server.done(ben, take_eggs(None, 4));
    assert_eq!(server.total(BOX), 0);
    assert_eq!(server.event(late).amount, pieces(2));
    // Only those two come back.
    server.done(ben, undo(late));
    assert_eq!(server.count(eggs(Some(2))), 1);

    let (mut server, anna, ben) = with_eggs(1);
    server.done(anna, take(eggs(None), 1));
    let late = server.done(ben, take_eggs(None, 4));
    let event = server.event(late);
    assert_eq!((event.changes.len(), event.short, event.amount), (0, 1, None));
}

#[test]
fn eggs_that_can_be_from_another_box() {
    let (mut server, anna, ben) = with_eggs(1);
    server.done(anna, take_eggs(None, 4));
    server.done(anna, add(LotRef { location_id: CELLAR, ..eggs(None) }, 1));
    server.refused(ben, take_eggs(None, 4), Code::NotEnoughStock);
}

#[test]
fn a_box_is_followed_to_where_it_went() {
    let (mut server, anna, ben) = with_eggs(1);
    server.done(anna, move_to(eggs(None), 1, CELLAR));
    let cellar = |left| LotRef { location_id: CELLAR, ..eggs(left) };
    server.done(ben, take_eggs(None, 2));
    assert_eq!(server.count(cellar(Some(4))), 1);

    // And the other way round
    let (mut server, anna, ben) = with_eggs(1);
    server.done(anna, take_eggs(None, 2));
    server.done(ben, move_to(eggs(None), 1, CELLAR));
    assert_eq!(server.count(cellar(Some(4))), 1);
}

#[test]
fn a_box_is_followed_if_something_was_undone() {
    let (mut server, anna, _) = with_eggs(1);
    let two = server.done(anna, take_eggs(None, 2));
    let ben = server.phone(BEN);
    server.done(server.phone(ANNA), undo(two));
    server.done(ben, take_eggs(Some(4), 1));
    assert_eq!(server.count(eggs(Some(5))), 1);

    let (mut server, anna, _) = with_eggs(1);
    let moved = server.done(anna, move_to(eggs(None), 1, CELLAR));
    let ben = server.phone(BEN);
    server.done(server.phone(ANNA), undo(moved));
    server.done(ben, take(LotRef { location_id: CELLAR, ..eggs(None) }, 1));
    assert_eq!(server.total(BOX), 0);
}

#[test]
fn what_is_left_is_compared_with_the_item_as_it_is_now() {
    let (mut server, anna, _) = with_penne(1);
    let grams = |value| json!({"value": value, "unit": "g"});
    let started = json!({"type": "set_left", "lot": penne(PANTRY), "count": 1, "left": grams(400)});
    server.done(anna, started);
    let ben = server.phone(BEN);
    let lot = LotRef { left: Some(Part { value: 400, unit: Unit::Gram }), ..penne(PANTRY) };
    let weigh = json!({"type": "set_weight", "lot": lot, "count": 1, "weight": 500});
    server.done(server.phone(ANNA), weigh);
    let more = json!({"type": "set_left", "lot": lot, "count": 1, "left": grams(600)});
    server.refused(ben, more, Code::InvalidRequest);
    // As much as it weighs
    server.done(ben, json!({"type": "set_left", "lot": lot, "count": 1, "left": grams(500)}));
    assert_eq!(server.count(LotRef { weight: Some(500), ..penne(PANTRY) }), 1);
}

#[test]
fn undoing_never_makes_more_than_the_most() {
    let (mut server, anna, _) = with_penne(1);
    let lot = |value| LotRef { left: Some(Part { value, unit: Unit::Gram }), ..penne(PANTRY) };
    let set_left = |from: LotRef, value: i64| {
        let left = json!({"value": value, "unit": "g"});
        json!({"type": "set_left", "lot": from, "count": 1, "left": left})
    };
    server.done(anna, set_left(penne(PANTRY), Part::LARGEST));
    let ten = json!({"value": 10, "unit": "g"});
    let some = json!({"type": "use", "lot": lot(Part::LARGEST), "count": 1, "amount": ten});
    let id = server.done(server.phone(ANNA), some);
    let anna = server.phone(ANNA);
    server.done(server.phone(BEN), set_left(lot(Part::LARGEST - 10), Part::LARGEST - 5));
    server.refused(anna, undo(id), Code::CannotUndo);
}

#[test]
fn an_opened_box_of_another_size() {
    let (mut server, anna, _) = with_eggs(1);
    server.done(
        anna,
        json!({"type": "edit_product", "product_id": BOX,
        "edits": {"size": {"value": 4, "unit": "pieces"}}}),
    );
    // What a phone has put in stays as it was there, unless that is a full one here.
    server.done(anna, add(eggs(Some(5)), 1));
    server.done(anna, add(eggs(Some(4)), 1));
    assert_eq!(server.counts([eggs(None), eggs(Some(4)), eggs(Some(5))]), [2, 0, 1]);
}

#[test]
fn undoing_only_puts_back_what_was_taken() {
    let (mut server, anna, ben) = with_eggs(1);
    let two = server.done(anna, take_eggs(None, 2));
    server.done(ben, take_eggs(None, 3));
    let back = server.done(anna, undo(two));
    assert_eq!(server.count(eggs(Some(3))), 1);
    assert_eq!(server.event(back).amount, pieces(2));

    // Ben has used up the rest, so nothing can come back.
    let (mut server, anna, ben) = with_eggs(1);
    let two = server.done(anna, take_eggs(None, 2));
    server.done(ben, take(eggs(None), 1));
    let back = server.done(anna, undo(two));
    assert_eq!(server.total(BOX), 0);
    assert_eq!((server.event(back).amount, server.event(back).short), (None, 1));
}

#[test]
fn a_part_of_something_that_lost_its_size() {
    let (mut server, anna, ben) = with_eggs(1);
    server.done(anna, json!({"type": "edit_product", "product_id": BOX, "reset": ["size"]}));
    server.refused(ben, take_eggs(None, 2), Code::InvalidRequest);
    // Of a box that was started, it is known.
    let started = json!({"type": "set_left", "lot": eggs(None), "count": 1, "left": pieces(4)});
    server.done(anna, started);
    server.done(server.phone(BEN), take_eggs(Some(4), 2));
    assert_eq!(server.count(eggs(Some(2))), 1);
}

// Undoing

#[test]
fn both_undo_the_same_change() {
    let (mut server, _, _) = with_penne(3);
    let taken = server.done(server.phone(ANNA), take(penne(PANTRY), 1));
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    server.done(anna, undo(taken));
    server.ignored(ben, undo(taken));
    assert_eq!(server.count(penne(PANTRY)), 3);
}

#[test]
fn undoing_what_is_partly_gone() {
    let mut server = Server::new();
    let added = server.done(server.phone(ANNA), add(penne(PANTRY), 3));
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    server.done(ben, take(penne(PANTRY), 1));
    let undoing = server.done(anna, undo(added));
    assert_eq!((server.count(penne(PANTRY)), server.event(undoing).short), (0, 1));

    let mut server = Server::new();
    let added = server.done(server.phone(ANNA), add(penne(PANTRY), 1));
    let anna = server.phone(ANNA);
    server.done(ben, add(penne(CELLAR), 1));
    server.done(ben, take(penne(PANTRY), 1));
    server.refused(anna, undo(added), Code::CannotUndo);
}

#[test]
fn undoing_a_move_of_what_was_moved_on() {
    let (mut server, _, _) = with_penne(2);
    let moved = server.done(server.phone(ANNA), move_to(penne(PANTRY), 2, CELLAR));
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    server.done(ben, move_to(penne(CELLAR), 2, FREEZER));
    server.done(ben, take(penne(FREEZER), 1));
    server.done(anna, undo(moved));
    assert_eq!(server.counts([penne(PANTRY), penne(CELLAR), penne(FREEZER)]), [1, 0, 0]);
}

#[test]
fn undoing_what_did_nothing() {
    let (mut server, anna, ben) = with_penne(1);
    server.done(
        anna,
        json!({"type": "add", "product_id": BASMATI, "location_id": CELLAR, "count": 1}),
    );
    server.done(anna, add(penne(CELLAR), 1));
    server.done(anna, take(penne(PANTRY), 1));
    let (refused, answer) = server.send(ben, take(penne(PANTRY), 1));
    assert!(answer.refusal.is_some());
    server.ignored(ben, undo(refused));
    server.refused(ben, undo(Uuid::from_u128(9)), Code::NotFound);
}

#[test]
fn undoing_after_the_product_was_deleted() {
    let mut server = Server::new();
    let added = server.done(server.phone(ANNA), add(penne(PANTRY), 1));
    let taken = server.done(server.phone(BEN), take(penne(PANTRY), 1));
    let anna = server.phone(ANNA);
    server.done(server.phone(BEN), json!({"type": "delete_product", "product_id": PENNE}));
    server.refused(anna, undo(taken), Code::CannotUndo);
    // Nothing of it is left to take away.
    server.done(anna, undo(added));
    assert!(server.home.products[&PENNE].deleted_at.is_some());
}

// Products and parent products

#[test]
fn both_create_the_same_product() {
    let mut server = Server::new();
    let ben = server.phone(BEN);
    let mine = Uuid::from_u128(41);
    server.done(ben, create_product(mine, PASTA, Some(CODE)));
    assert_eq!(server.home.current(Thing::Product, mine), BASMATI);
    assert!(!server.home.products.contains_key(&mine));

    // What goes into it counts, with all that follows.
    let lot = LotRef { product_id: mine, ..penne(PANTRY) };
    let added = server.done(ben, add(lot, 3));
    server.done(ben, take(lot, 1));
    server.done(ben, move_to(lot, 1, CELLAR));
    assert_eq!((server.total(BASMATI), server.event(added).product_id), (2, BASMATI));

    // Ben changes only his own.
    let before = server.home.products[&BASMATI].clone();
    for content in [
        json!({"type": "edit_product", "product_id": mine, "edits": {"name": "Other"}}),
        json!({"type": "edit_product", "product_id": mine, "parent_id": PASTA}),
        json!({"type": "remove_barcode", "product_id": mine, "code": CODE}),
        json!({"type": "set_barcode", "product_id": mine, "code": CODE, "items_per_scan": 6}),
        json!({"type": "delete_product", "product_id": mine}),
        create_product(mine, PASTA, None),
    ] {
        server.ignored(ben, content);
    }
    assert_eq!(server.home.products[&BASMATI], before);
    // A barcode that nobody knew takes nothing away.
    let new = json!({
        "type": "set_barcode", "product_id": mine, "code": "4000000000013", "items_per_scan": 6
    });
    server.done(ben, new);
    assert_eq!(server.home.owner("4000000000013"), Some(BASMATI));
}

#[test]
fn both_create_the_same_parent_product_and_location() {
    let mut server = Server::new();
    let ben = server.phone(BEN);
    let (attic, noodles) = (Uuid::from_u128(51), Uuid::from_u128(52));
    let new = json!({"type": "create_location", "location_id": attic, "name": "CELLAR"});
    server.done(ben, new);
    server.done(ben, create_parent(noodles, "pasta"));
    let product = Uuid::from_u128(53);
    server.done(ben, create_product(product, noodles, None));
    server.done(ben, add(LotRef { product_id: product, ..penne(attic) }, 1));
    assert_eq!(server.home.products[&product].parent_id, PASTA);
    assert_eq!(server.home.product(product).unwrap().lots[0].location_id, CELLAR);
    let edit = json!({"type": "edit_parent", "parent_id": noodles, "name": "Noodles"});
    server.ignored(ben, edit);
    server.ignored(ben, json!({"type": "delete_parent", "parent_id": noodles}));
    server.ignored(ben, json!({"type": "delete_location", "location_id": attic}));
    // With its new name it would be there twice.
    let edit = json!({"type": "edit_parent", "parent_id": PASTA, "name": "RICE"});
    server.refused(ben, edit, Code::NameTaken);
}

#[test]
fn both_change_the_locations() {
    let mut server = Server::new();
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    let create =
        |id: Uuid, name: &str| json!({"type": "create_location", "location_id": id, "name": name});
    let rename =
        |id: Uuid, name: &str| json!({"type": "rename_location", "location_id": id, "name": name});
    let delete = |id: Uuid| json!({"type": "delete_location", "location_id": id});
    let (attic, shed) = (Uuid::from_u128(51), Uuid::from_u128(52));

    // The same twice, under another id of the command
    server.done(anna, create(attic, "Attic"));
    server.ignored(anna, create(attic, "Attic"));
    // Both give the same one a name: the last one counts.
    server.done(anna, rename(CELLAR, "Basement"));
    server.done(ben, rename(CELLAR, "Vault"));
    assert_eq!(server.home.locations[&CELLAR].name, "Vault");
    // The name was taken meanwhile, also if only the case is different.
    server.refused(ben, rename(CELLAR, "ATTIC"), Code::NameTaken);
    // The old name is free, so this is a new one.
    server.done(ben, create(shed, "Cellar"));
    assert_eq!(server.home.locations[&shed].name, "Cellar");

    // Renaming does not matter to whoever puts something in.
    server.done(ben, add(penne(CELLAR), 1));
    assert_eq!(server.count(penne(CELLAR)), 1);
    // One deletes it, and the other did not know.
    server.done(anna, delete(attic));
    server.ignored(ben, delete(attic));
    server.ignored(ben, rename(attic, "Loft"));
    server.ignored(ben, create(attic, "Attic"));
    server.refused(ben, add(penne(attic), 1), Code::NotFound);
    server.done(ben, add(penne(PANTRY), 1));
    server.refused(ben, move_to(penne(PANTRY), 1, attic), Code::NotFound);
}

#[test]
fn one_location_stays() {
    let mut server = Server::new();
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    let delete = |id: Uuid| json!({"type": "delete_location", "location_id": id});
    for parent in [PASTA, RICE] {
        server.done(anna, json!({"type": "delete_parent", "parent_id": parent}));
    }
    server.done(anna, delete(PANTRY));
    server.done(anna, delete(CELLAR));
    server.refused(ben, delete(FREEZER), Code::LastLocation);
    // Those that are gone are no problem.
    server.ignored(ben, delete(CELLAR));
    let attic = Uuid::from_u128(51);
    server.done(ben, json!({"type": "create_location", "location_id": attic, "name": "Attic"}));
    server.done(ben, delete(FREEZER));
}

#[test]
fn both_change_a_parent_product() {
    let mut server = Server::new();
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    let minimum = json!({"value": 2, "unit": "items"});
    let edit = json!({"type": "edit_parent", "parent_id": PASTA, "name": "Noodles"});
    server.done(anna, edit);
    let edit = json!({"type": "edit_parent", "parent_id": PASTA, "minimum": minimum});
    server.done(ben, edit);
    let pasta = &server.home.parents[&PASTA];
    assert_eq!((pasta.name.as_str(), pasta.minimum.unwrap().value), ("Noodles", 2.0));
    let edit = json!({"type": "edit_parent", "parent_id": PASTA, "no_minimum": true});
    server.done(anna, edit);
    assert_eq!(server.home.parents[&PASTA].minimum, None);
}

#[test]
fn one_changes_the_shape_and_the_other_the_colour() {
    let mut server = Server::new();
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    let navy = json!({"drawing": "tin", "palette": "navy"});
    let edit = |edits: Value| json!({"type": "edit_product", "product_id": PENNE, "edits": edits});
    server.done(anna, edit(json!({"shape": "tin"})));
    server.done(anna, edit(json!({"shape": "box"})));
    server.done(ben, edit(json!({"look": navy})));
    let shown = server.home.product(PENNE).unwrap();
    assert_eq!((shown.info.shape.as_deref(), shown.info.look), (Some("box"), None));
    assert!(!shown.edited_fields.contains(&ProductField::Look));
    server.done(anna, edit(json!({"shape": "tin"})));
    server.done(ben, edit(json!({"look": navy})));
    assert!(server.home.product(PENNE).unwrap().info.look.is_some());
}

#[test]
fn one_merges_and_the_other_goes_on() {
    let (mut server, anna, ben) = with_penne(1);
    server.done(anna, json!({"type": "merge_parent", "parent_id": PASTA, "into_id": RICE}));
    server.done(ben, add(penne(PANTRY), 1));
    let product = Uuid::from_u128(61);
    server.done(ben, create_product(product, PASTA, None));
    assert_eq!(server.home.products[&product].parent_id, RICE);
    server.ignored(ben, json!({"type": "edit_parent", "parent_id": PASTA, "name": "Noodles"}));
    server.ignored(ben, json!({"type": "merge_parent", "parent_id": PASTA, "into_id": RICE}));
    // The other way round it is the same.
    server.ignored(ben, json!({"type": "merge_parent", "parent_id": RICE, "into_id": PASTA}));
    let shelf = server.home.parent_detail(RICE).unwrap();
    assert_eq!((shelf.parent.count, shelf.products.len()), (2, 3));
}

#[test]
fn one_deletes_and_the_other_goes_on() {
    let mut server = Server::new();
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    server.done(anna, json!({"type": "delete_parent", "parent_id": PASTA}));
    server.refused(ben, add(penne(PANTRY), 1), Code::NotFound);
    server.refused(ben, create_product(Uuid::from_u128(71), PASTA, None), Code::NotFound);
    // Nobody needs to know that these had no effect.
    server.ignored(ben, json!({"type": "delete_parent", "parent_id": PASTA}));
    server.ignored(ben, json!({"type": "delete_product", "product_id": PENNE}));
    server.ignored(ben, json!({"type": "edit_parent", "parent_id": PASTA, "name": "Noodles"}));
    let edit = json!({"type": "edit_product", "product_id": PENNE, "edits": {"name": "Other"}});
    server.ignored(ben, edit);
}

#[test]
fn what_is_used_again_is_not_deleted() {
    let mut server = Server::new();
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    server.done(anna, add(penne(FREEZER), 1));
    server.ignored(ben, json!({"type": "delete_product", "product_id": PENNE}));
    server.ignored(ben, json!({"type": "delete_parent", "parent_id": PASTA}));
    server.ignored(ben, json!({"type": "delete_location", "location_id": FREEZER}));
    server.done(anna, create_product(Uuid::from_u128(72), RICE, None));
    let delete = json!({"type": "delete_parent", "parent_id": RICE, "product_count": 1});
    server.ignored(ben, delete);
}

// Inbox

#[test]
fn both_sort_out_the_same_scan() {
    let mut server = Server::new();
    let item = Uuid::from_u128(81);
    let scan = json!({"type": "add_to_inbox", "item_id": item, "code": CODE, "scans": 2});
    server.done(server.phone(ANNA), scan);
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    let resolve = |product_id: Uuid| {
        json!({
            "type": "resolve_inbox", "item_id": item, "product_id": product_id,
            "location_id": PANTRY,
        })
    };
    let done = server.done(anna, resolve(BASMATI));
    server.ignored(ben, resolve(BASMATI));
    assert_eq!(server.total(BASMATI), 2);
    server.refused(ben, resolve(PENNE), Code::AlreadyResolved);
    let discard = json!({"type": "discard_inbox", "item_id": item});
    server.refused(ben, discard.clone(), Code::AlreadyResolved);
    server.done(anna, undo(done));
    server.done(ben, discard);
    assert_eq!(server.home.list_inbox(), vec![]);
}

#[test]
fn a_barcode_that_stands_for_another_number_meanwhile() {
    let mut server = Server::new();
    let (first, second) = (Uuid::from_u128(81), Uuid::from_u128(82));
    let set_barcode = |items_per_scan: i64| {
        json!({
            "type": "set_barcode", "product_id": BASMATI, "code": CODE,
            "items_per_scan": items_per_scan,
        })
    };
    server.done(server.phone(ANNA), set_barcode(6));
    for item in [first, second] {
        let scan = json!({"type": "add_to_inbox", "item_id": item, "code": CODE, "scans": 2});
        server.done(server.phone(ANNA), scan);
    }
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    server.done(anna, set_barcode(1));
    let resolve = |item: Uuid, items_per_scan: Option<i64>| {
        json!({
            "type": "resolve_inbox", "item_id": item, "items_per_scan": items_per_scan,
            "product_id": BASMATI, "location_id": PANTRY,
        })
    };
    server.refused(ben, resolve(first, Some(0)), Code::InvalidRequest);
    // Ben's phone has shown twelve.
    server.done(ben, resolve(first, Some(6)));
    assert_eq!(server.total(BASMATI), 12);
    // An older version of the app does not say so.
    server.done(ben, resolve(second, None));
    assert_eq!(server.total(BASMATI), 14);
}

#[test]
fn a_barcode_that_was_removed_meanwhile() {
    let mut server = Server::new();
    let item = Uuid::from_u128(81);
    let scan = json!({"type": "add_to_inbox", "item_id": item, "code": CODE, "scans": 1});
    server.done(server.phone(ANNA), scan);
    let (anna, ben) = (server.phone(ANNA), server.phone(BEN));
    let remove = json!({"type": "remove_barcode", "product_id": BASMATI, "code": CODE});
    server.done(anna, remove.clone());
    server.ignored(ben, remove);
    // Nothing is lost: the scan still waits. What was put in directly does not need the barcode.
    let resolve = json!({
        "type": "resolve_inbox", "item_id": item, "product_id": BASMATI, "location_id": PANTRY
    });
    server.refused(ben, resolve, Code::InvalidRequest);
    assert_eq!(server.home.list_inbox().len(), 1);
    server.done(ben, add(LotRef { product_id: BASMATI, ..penne(PANTRY) }, 1));
}

// Sending again

#[test]
fn answers_stay_the_same() {
    let (mut server, anna, ben) = with_penne(1);
    server.done(anna, add(penne(CELLAR), 1));
    server.done(anna, take(penne(PANTRY), 1));
    let id = Uuid::from_u128(91);
    let first = server.send_as(ben, id, take(penne(PANTRY), 1));
    assert_eq!(first.refusal.as_ref().unwrap().code, Code::NotEnoughStock);
    // By now it would be possible, but Ben may have been told already.
    server.done(anna, add(penne(PANTRY), 1));
    let again = server.send_as(ben, id, take(penne(PANTRY), 1));
    assert_eq!((again.refusal, again.is_repeated), (first.refusal, true));
    let other = server.send_as(ben, id, take(penne(CELLAR), 1));
    assert_eq!(other.refusal.unwrap().code, Code::IdReused);
}

#[test]
fn clocks_that_are_wrong() {
    let mut server = Server::new();
    let now = time(5000);
    let mut made_at = |clock: &str| {
        server.last += 1;
        let command = json!({
            "id": Uuid::from_u128(server.last), "made_at": clock, "seen": 0,
            "content": add(penne(PANTRY), 1),
        });
        let command = Command::read(&command.to_string()).unwrap();
        server.home.answer(&command, &Sender { user_id: BEN, device_id: Some(BEN), now });
        server.event(command.id).made_at
    };
    assert_eq!(made_at("2099-01-01T00:00:00Z"), now);
    assert_eq!(made_at("+200000-01-01T00:00:00Z"), now);
    // Python and the database could not read these.
    let start: Time = "2000-01-01T00:00:00Z".parse().unwrap();
    assert_eq!([made_at("1970-01-01T00:00:00Z"), made_at("-0044-03-15T00:00:00Z")], [start; 2]);
    assert_eq!(json!(made_at("2016-12-31T23:59:60Z")), "2017-01-01T00:00:00Z");
    assert_eq!(json!(made_at("2026-01-01T10:00:00.123456789Z")), "2026-01-01T10:00:00.123456Z");
}

#[test]
fn numbers_that_nobody_can_mean() {
    let mut server = Server::new();
    let anna = server.phone(ANNA);
    server.done(anna, add(penne(PANTRY), 3));
    for delta in [0, 10_001, i64::MIN, i64::MAX] {
        let correct = json!({"type": "correct", "lot": penne(PANTRY), "delta": delta});
        server.refused(anna, correct, Code::InvalidRequest);
    }
}

#[test]
fn prices_belong_to_the_event() {
    let mut server = Server::new();
    let anna = server.phone(ANNA);
    let line = Uuid::from_u128(93);
    let bought = |value: f64, currency: &str| {
        let mut content = add(penne(PANTRY), 6);
        content["price"] = json!({"value": value, "currency": currency});
        content["receipt_line_id"] = json!(line);
        content
    };
    let first = server.done(anna, bought(1.29, "EUR"));
    let second = server.done(anna, bought(0.99, "EUR"));
    assert_eq!(server.count(penne(PANTRY)), 12);
    let price = |id: Uuid| server.event(id).price.clone().unwrap().value;
    assert_eq!([price(first), price(second)], [1.29, 0.99]);
    assert_eq!(server.event(first).receipt_line_id, Some(line));
    for wrong in [bought(-1.0, "EUR"), bought(1.0, "€"), bought(1.0, "eur"), bought(1e9, "EUR")] {
        server.refused(anna, wrong, Code::InvalidRequest);
    }
}
