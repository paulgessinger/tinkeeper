//! Taking a part out of an item, such as two eggs out of a box. `late.rs` has what happens if
//! others do the same meanwhile.

use serde_json::{Value, json};
use tinkeeper_rules::apply::Sender;
use tinkeeper_rules::command::Command;
use tinkeeper_rules::household::Household;
use tinkeeper_rules::refusal::{Code, Refusal};
use tinkeeper_rules::rows::{Amount, EventType, LotRef, Part, Time, Unit};
use tinkeeper_rules::views::{EventLine, ParentSummary};
use uuid::Uuid;

const PANTRY: Uuid = Uuid::from_u128(11);
const PARENT: Uuid = Uuid::from_u128(21);
const PRODUCT: Uuid = Uuid::from_u128(31);

struct Home {
    home: Household,
    last: u128,
}

impl Home {
    fn new(size: Value, minimum: Value) -> Self {
        let mut it = Self { home: Household::default(), last: 100 };
        it.done(json!({"type": "create_location", "location_id": PANTRY, "name": "Pantry"}));
        it.done(json!({
            "type": "create_parent", "parent_id": PARENT, "name": "Food", "minimum": minimum,
            "default_location_id": PANTRY, "asks_for_amount": true,
        }));
        it.done(json!({
            "type": "create_product", "product_id": PRODUCT, "parent_id": PARENT,
            "edits": {"size": size},
        }));
        it
    }

    fn send(&mut self, content: Value) -> Result<Uuid, Refusal> {
        self.last += 1;
        let id = Uuid::from_u128(self.last);
        let now = Time::from_timestamp(1_800_000_000 + self.last as i64, 0).unwrap();
        let command = json!({"id": id, "made_at": now, "content": content});
        let command = Command::read(&command.to_string()).unwrap();
        let sender = Sender { user_id: Uuid::nil(), device_id: None, now };
        self.home.apply(&[command], &sender).map(|_| id).map_err(|(_, refusal)| refusal)
    }

    fn done(&mut self, content: Value) -> Uuid {
        self.send(content).unwrap()
    }

    fn refused(&mut self, content: Value) -> Code {
        let before = self.home.clone();
        let code = self.send(content).unwrap_err().code;
        assert!(self.home == before);
        code
    }

    fn add(&mut self, count: i64, weight: Option<i64>, left: Option<Part>) {
        self.done(json!({
            "type": "add", "product_id": PRODUCT, "location_id": PANTRY, "count": count,
            "weight": weight, "left": left,
        }));
    }

    fn parent(&self) -> ParentSummary {
        self.home.parent_detail(PARENT).unwrap().parent
    }

    /// In the order in which they are shown
    fn lots(&self) -> Vec<(i64, Option<i64>)> {
        let lots = self.home.product(PRODUCT).unwrap().lots;
        lots.into_iter().map(|lot| (lot.count, lot.left.map(|left| left.value))).collect()
    }

    fn line(&self, id: Uuid) -> EventLine {
        self.home.event(id).unwrap()
    }
}

fn eggs() -> Home {
    let size = json!({"value": 6, "unit": "pieces"});
    Home::new(size, json!({"value": 12, "unit": "pieces"}))
}

fn part(value: i64, unit: Unit) -> Option<Part> {
    Some(Part { value, unit })
}

fn pieces(value: i64) -> Option<Part> {
    part(value, Unit::Pieces)
}

fn lot(weight: Option<i64>, left: Option<Part>) -> LotRef {
    LotRef { product_id: PRODUCT, location_id: PANTRY, expires_on: None, weight, left }
}

fn take(lot: LotRef, amount: Option<Part>) -> Value {
    json!({"type": "use", "lot": lot, "count": 1, "amount": amount})
}

fn set_left(lot: LotRef, left: Option<Part>) -> Value {
    json!({"type": "set_left", "lot": lot, "count": 1, "left": left})
}

fn undo(id: Uuid) -> Value {
    json!({"type": "undo", "event_id": id})
}

#[test]
fn eggs_from_one_of_two_boxes() {
    let mut home = eggs();
    home.add(2, None, None);
    assert!(!home.parent().is_low);

    let id = home.done(take(lot(None, None), pieces(2)));
    let parent = home.parent();
    // Items are counted whole, and what they hold is what is there.
    assert_eq!((parent.count, parent.started, parent.held), (2, 1, Some(10.0)));
    assert_eq!(parent.total, Some(Amount { value: 10.0, unit: Unit::Pieces }));
    // One more full box is enough.
    assert_eq!((parent.is_low, parent.missing.unwrap().count), (true, 1));
    // The one that was started comes first.
    assert_eq!(home.lots(), [(1, Some(4)), (1, None)]);
    let line = home.line(id);
    assert_eq!((line.kind, line.delta), (EventType::Use, 0));
    assert_eq!((line.amount, line.left), (pieces(2), pieces(4)));
}

#[test]
fn an_item_is_gone_with_its_last_part() {
    let mut home = eggs();
    home.add(1, None, None);
    home.done(take(lot(None, None), pieces(4)));
    assert_eq!(home.refused(take(lot(None, pieces(2)), pieces(3))), Code::NotEnoughStock);
    let id = home.done(take(lot(None, pieces(2)), pieces(2)));
    assert_eq!(home.lots(), []);
    let line = home.line(id);
    assert_eq!((line.delta, line.amount, line.left), (-1, pieces(2), None));

    let back = home.done(undo(id));
    assert_eq!(home.lots(), [(1, Some(2))]);
    let line = home.line(back);
    assert_eq!((line.delta, line.amount, line.left), (1, pieces(2), pieces(2)));
}

#[test]
fn a_box_can_be_taken_whole_or_thrown_away_in_parts() {
    let mut home = eggs();
    home.add(2, None, None);
    let broken = json!({
        "type": "discard", "lot": lot(None, None), "count": 1, "amount": pieces(1),
    });
    home.done(broken);
    let id = home.done(take(lot(None, pieces(5)), None));
    assert_eq!(home.lots(), [(1, None)]);
    let line = home.line(id);
    assert_eq!((line.delta, line.amount, line.left), (-1, None, pieces(5)));
    // All six at once are the same as the box.
    home.done(take(lot(None, None), pieces(6)));
    assert_eq!(home.lots(), []);
}

#[test]
fn undoing_makes_it_full_again() {
    let mut home = eggs();
    home.add(1, None, None);
    let first = home.done(take(lot(None, None), pieces(2)));
    let second = home.done(take(lot(None, pieces(4)), pieces(1)));
    // They are in another box by now, as far as anybody can tell.
    assert_eq!(home.refused(undo(first)), Code::CannotUndo);
    home.done(undo(second));
    let id = home.done(undo(first));
    assert_eq!(home.lots(), [(1, None)]);
    let line = home.line(id);
    assert_eq!((line.delta, line.amount, line.left), (0, pieces(2), None));
}

#[test]
fn what_was_weighed_keeps_its_weight() {
    let mut home = Home::new(Value::Null, json!({"value": 500, "unit": "g"}));
    home.add(1, Some(480), None);
    let grams = |value| part(value, Unit::Gram);
    home.done(take(lot(Some(480), None), grams(200)));
    let parent = home.parent();
    assert_eq!((parent.held, parent.uncounted), (Some(280.0), 0));
    assert_eq!(home.home.product(PRODUCT).unwrap().lots[0].weight, Some(480));

    // It weighed something else, but nobody has said that there is less in it.
    let weigh =
        |lot, weight: i64| json!({"type": "set_weight", "lot": lot, "count": 1, "weight": weight});
    home.done(weigh(lot(Some(480), grams(280)), 450));
    assert_eq!(home.lots(), [(1, Some(280))]);
    // Now it is as much as it has ever been.
    home.done(weigh(lot(Some(450), grams(280)), 250));
    assert_eq!(home.lots(), [(1, None)]);
}

#[test]
fn flour_and_milk() {
    for (size, unit, amount, left) in
        [(1000.0, "g", 250, 750), (1000.0, "ml", 300, 700), (62.5, "g", 20, 43)]
    {
        let mut home = Home::new(json!({"value": size, "unit": unit}), Value::Null);
        home.add(1, None, None);
        let amount = json!({"value": amount, "unit": unit});
        home.done(json!({
            "type": "use", "lot": lot(None, None), "count": 1, "amount": amount,
        }));
        assert_eq!(home.lots(), [(1, Some(left))]);
        assert_eq!(home.parent().total.unwrap().value, left as f64);
    }
}

#[test]
fn saying_what_is_left() {
    let mut home = eggs();
    home.add(1, None, pieces(4));
    let id = home.done(set_left(lot(None, pieces(4)), pieces(3)));
    let measured = home.line(id).measured.unwrap();
    assert_eq!((measured.count, measured.left), (1, pieces(3)));
    assert_eq!(home.refused(set_left(lot(None, pieces(3)), pieces(3))), Code::InvalidRequest);
    assert_eq!(home.refused(set_left(lot(None, pieces(3)), pieces(7))), Code::InvalidRequest);
    let grams = part(3, Unit::Gram);
    assert_eq!(home.refused(set_left(lot(None, pieces(3)), grams)), Code::InvalidRequest);
    // Six of six is full, not started.
    home.done(set_left(lot(None, pieces(3)), pieces(6)));
    assert_eq!(home.lots(), [(1, None)]);
}

#[test]
fn what_is_not_possible() {
    let mut home = eggs();
    home.add(2, None, None);
    for amount in [part(0, Unit::Pieces), part(-1, Unit::Pieces), part(2, Unit::Gram)] {
        assert_eq!(home.refused(take(lot(None, None), amount)), Code::InvalidRequest);
    }
    let two = json!({"type": "use", "lot": lot(None, None), "count": 2, "amount": pieces(2)});
    assert_eq!(home.refused(two), Code::InvalidRequest);

    // Nobody knows how much is in it, until somebody says so.
    let mut home = Home::new(Value::Null, Value::Null);
    home.add(1, None, None);
    assert_eq!(home.refused(take(lot(None, None), pieces(2))), Code::InvalidRequest);
    home.done(set_left(lot(None, None), pieces(4)));
    home.done(take(lot(None, pieces(4)), pieces(1)));
    assert_eq!(home.lots(), [(1, Some(3))]);
}

#[test]
fn items_that_were_started_count_as_items() {
    let size = json!({"value": 6, "unit": "pieces"});
    let mut home = Home::new(size, json!({"value": 2, "unit": "items"}));
    home.add(2, None, None);
    home.done(take(lot(None, None), pieces(5)));
    assert_eq!((home.parent().held, home.parent().is_low), (Some(2.0), false));
}

#[test]
fn putting_in_what_is_opened() {
    let mut home = eggs();
    home.add(1, None, pieces(6));
    assert_eq!(home.lots(), [(1, None)]);
    for left in [pieces(7), part(3, Unit::Gram)] {
        let new = json!({
            "type": "add", "product_id": PRODUCT, "location_id": PANTRY, "count": 1, "left": left,
        });
        assert_eq!(home.refused(new), Code::InvalidRequest);
    }
}

#[test]
fn a_weight_that_does_not_fit_what_is_left() {
    let mut home = Home::new(json!({"value": 6, "unit": "pieces"}), Value::Null);
    home.add(1, Some(400), part(300, Unit::Gram));
    // Without the weight, it is counted in pieces again.
    home.done(json!({
        "type": "set_weight", "lot": lot(Some(400), part(300, Unit::Gram)), "count": 1,
        "weight": null,
    }));
    assert_eq!(home.lots(), [(1, None)]);
}
