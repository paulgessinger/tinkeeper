//! A household from a phone goes to an empty one on a server, and has to be the same there.

mod random;

use std::collections::{BTreeMap, BTreeSet};

use fastrand::Rng;
use random::{BARCODES, check, new_id, some_change, time};
use serde_json::{Value, json};
use tinkeeper_rules::apply::Sender;
use tinkeeper_rules::command::Command;
use tinkeeper_rules::connect::{Difference, Places, Prepared, codes, prepare};
use tinkeeper_rules::household::Household;
use tinkeeper_rules::rows::{
    Amount, Location, Product, ProductField, ProductInfo, Record, Row, Unit,
};
use uuid::Uuid;

/// A phone without a server.
#[derive(Default)]
struct Phone {
    home: Household,
    queue: Vec<Command>,
}

fn sender(now: i64) -> Sender {
    Sender { user_id: Uuid::nil(), device_id: None, now: time(now) }
}

impl Phone {
    fn send(&mut self, id: Uuid, second: i64, content: Value) -> bool {
        let command = json!({"id": id, "made_at": time(second), "content": content});
        let command = Command::read(&command.to_string()).unwrap();
        let is_done = self.home.apply(std::slice::from_ref(&command), &sender(second)).is_ok();
        if is_done {
            self.queue.push(command);
        }
        is_done
    }

    fn must(&mut self, content: Value) -> Uuid {
        let number = self.queue.len();
        let id = Uuid::from_u128(1000 + number as u128);
        assert!(self.send(id, number as i64, content));
        id
    }
}

fn id(number: u128) -> Uuid {
    Uuid::from_u128(number)
}

fn server(names: &[&str]) -> Household {
    let mut home = Household::default();
    for (number, name) in names.iter().enumerate() {
        let location = Location { id: id(500 + number as u128), name: (*name).to_owned() };
        home.load(Row::Location(location));
    }
    home
}

fn record(code: &str, name: Option<&str>) -> Row {
    let info = name.map(|name| ProductInfo {
        name: Some(name.to_owned()),
        brand: Some("Barilla".to_owned()),
        picture: Some(format!("/api/v1/pictures/{code}")),
        ..ProductInfo::default()
    });
    Row::Record(Record { code: code.to_owned(), info })
}

fn upload(server: &mut Household, prepared: &[Command]) {
    for command in prepared {
        let command = Command::read(&command.write()).unwrap();
        let answer = server.answer(&command, &sender(100_000));
        assert_eq!(answer.refusal, None, "{command:?}");
    }
}

fn all(phone: &Phone, server: &Household, places: &Places) -> Prepared {
    prepare(&phone.home, &phone.queue, &[], server, places, time(100_000), None)
}

fn infos(home: &Household) -> BTreeMap<Uuid, ProductInfo> {
    let live = home.products.values().filter(|product| product.deleted_at.is_none());
    live.map(|product| (product.id, home.info(product))).collect()
}

#[test]
fn places_go_by_name() {
    let mut phone = Phone::default();
    for (number, name) in ["Vorrat", "Keller", "Kühlschrank", "Dach"].into_iter().enumerate() {
        phone.must(json!({
            "type": "create_location", "location_id": id(1 + number as u128), "name": name
        }));
    }
    let eggs = json!({"type": "create_parent", "parent_id": id(10), "name": "Eggs",
        "default_location_id": id(1)});
    phone.must(eggs);
    phone.must(json!({"type": "create_product", "product_id": id(11), "parent_id": id(10)}));
    phone.must(json!({
        "type": "add", "product_id": id(11), "location_id": id(3), "count": 4
    }));
    let lot = json!({"product_id": id(11), "location_id": id(3)});
    phone.must(json!({"type": "move", "lot": lot, "count": 1, "location_id": id(2)}));
    let lot = json!({"product_id": id(11), "location_id": id(2)});
    phone.must(json!({"type": "use", "lot": lot, "count": 1}));

    let server = server(&["KELLER", "Pantry"]);
    let places = phone.home.places_to_match(&phone.queue, &server);
    let found: Vec<_> =
        places.iter().map(|place| (place.name.as_str(), place.count, place.same)).collect();
    // Nothing was ever under the roof.
    assert_eq!(
        found,
        [("Keller", 0, Some(id(500))), ("Kühlschrank", 3, None), ("Vorrat", 0, None)]
    );
}

/// The phone knows from Open Food Facts how many are in it, and the server does not.
#[test]
fn eggs_that_only_the_phone_can_count() {
    let mut phone = Phone::default();
    phone.must(json!({"type": "create_location", "location_id": id(1), "name": "Fridge"}));
    phone.must(json!({"type": "create_parent", "parent_id": id(10), "name": "Eggs",
        "default_location_id": id(1), "asks_for_amount": true}));
    let info = ProductInfo {
        size: Some(Amount { value: 6.0, unit: Unit::Pieces }),
        ..ProductInfo::default()
    };
    phone.home.load(Row::Record(Record { code: BARCODES[0].to_owned(), info: Some(info) }));
    phone.must(json!({"type": "create_product", "product_id": id(11), "parent_id": id(10),
        "barcode": {"code": BARCODES[0], "items_per_scan": 1}}));
    phone.must(json!({"type": "add", "product_id": id(11), "location_id": id(1), "count": 2}));
    let lot = json!({"product_id": id(11), "location_id": id(1)});
    let two = json!({"value": 2, "unit": "pieces"});
    phone.must(json!({"type": "use", "lot": lot, "count": 1, "amount": two}));

    let mut server = server(&["Fridge"]);
    let places = Places::from([(id(1), id(500))]);
    let prepared = all(&phone, &server, &places);
    assert!(prepared.has_history);
    upload(&mut server, &prepared.commands);
    let parent = server.parent_detail(id(10)).unwrap().parent;
    assert_eq!((parent.count, parent.total.unwrap().value), (2, 10.0));
    assert!(parent.asks_for_amount);
}

/// The server has another size, and on the phone the product is gone by now.
#[test]
fn eggs_that_were_counted_in_another_way() {
    let mut phone = Phone::default();
    phone.must(json!({"type": "create_location", "location_id": id(1), "name": "Fridge"}));
    phone.must(json!({"type": "create_parent", "parent_id": id(10), "name": "Eggs",
        "default_location_id": id(1)}));
    let sized = |value, unit| {
        let size = Some(Amount { value, unit });
        let info = ProductInfo { size, ..ProductInfo::default() };
        Row::Record(Record { code: BARCODES[0].to_owned(), info: Some(info) })
    };
    phone.home.load(sized(6.0, Unit::Pieces));
    phone.must(json!({"type": "create_product", "product_id": id(11), "parent_id": id(10),
        "barcode": {"code": BARCODES[0], "items_per_scan": 1}}));
    phone.must(json!({"type": "add", "product_id": id(11), "location_id": id(1), "count": 1}));
    let lot = json!({"product_id": id(11), "location_id": id(1)});
    let some = |value| json!({"value": value, "unit": "pieces"});
    phone.must(json!({"type": "use", "lot": lot, "count": 1, "amount": some(2)}));
    let lot = json!({"product_id": id(11), "location_id": id(1), "left": some(4)});
    phone.must(json!({"type": "use", "lot": lot, "count": 1, "amount": some(4)}));
    phone.must(json!({"type": "delete_product", "product_id": id(11)}));

    let mut server = server(&["Fridge"]);
    server.load(sized(330.0, Unit::Gram));
    let prepared = all(&phone, &server, &Places::from([(id(1), id(500))]));
    assert!(prepared.has_history);
    upload(&mut server, &prepared.commands);
    assert!(server.products[&id(11)].deleted_at.is_some());
}

/// Somebody changes a barcode on the server before the scan is sorted out there.
#[test]
fn a_barcode_keeps_its_number() {
    let mut phone = Phone::default();
    phone.must(json!({"type": "create_location", "location_id": id(1), "name": "Fridge"}));
    phone.must(json!({"type": "add_to_inbox", "item_id": id(12), "code": BARCODES[0],
        "scans": 2}));
    phone.must(json!({"type": "create_parent", "parent_id": id(10), "name": "Milk",
        "default_location_id": id(1)}));
    phone.must(json!({"type": "create_product", "product_id": id(11), "parent_id": id(10),
        "barcode": {"code": BARCODES[0], "items_per_scan": 6}}));
    phone.must(json!({"type": "resolve_inbox", "item_id": id(12), "product_id": id(11),
        "location_id": id(1)}));

    let mut server = server(&["Fridge"]);
    let prepared = all(&phone, &server, &Places::from([(id(1), id(500))]));
    let (last, before) = prepared.commands.split_last().unwrap();
    upload(&mut server, before);
    let change = json!({"id": id(900), "made_at": time(100_000), "content": {
        "type": "set_barcode", "product_id": id(11), "code": BARCODES[0], "items_per_scan": 1}});
    server.apply(&[Command::read(&change.to_string()).unwrap()], &sender(100_000)).unwrap();
    upload(&mut server, std::slice::from_ref(last));
    assert_eq!(phone.home.differences(&server, &BTreeSet::new()), []);
    assert_eq!(server.product(id(11)).unwrap().count, 12);
}

#[test]
fn two_places_become_one() {
    let mut phone = Phone::default();
    phone.must(json!({"type": "create_location", "location_id": id(1), "name": "Fridge"}));
    phone.must(json!({"type": "create_location", "location_id": id(2), "name": "Freezer"}));
    phone.must(json!({"type": "create_parent", "parent_id": id(10), "name": "Eggs",
        "default_location_id": id(1)}));
    phone.must(json!({"type": "create_product", "product_id": id(11), "parent_id": id(10)}));
    let in_fridge = json!({"product_id": id(11), "location_id": id(1)});
    let in_freezer = json!({"product_id": id(11), "location_id": id(2)});
    for (place, count) in [(1, 5), (2, 2)] {
        phone.must(json!({
            "type": "add", "product_id": id(11), "location_id": id(place), "count": count
        }));
    }
    let moved =
        phone.must(json!({"type": "move", "lot": in_fridge, "count": 3, "location_id": id(2)}));
    phone.must(json!({"type": "use", "lot": in_freezer, "count": 4}));
    phone.must(json!({"type": "add", "product_id": id(11), "location_id": id(2), "count": 2}));
    phone.must(json!({"type": "undo", "event_id": moved}));

    let mut server = server(&["Kitchen"]);
    let places = Places::from([(id(1), id(500)), (id(2), id(500))]);
    let prepared = all(&phone, &server, &places);
    assert!(prepared.has_history);
    upload(&mut server, &prepared.commands);
    check(&server);
    let counts: Vec<_> = server.lots.values().map(|lot| lot.count).collect();
    assert_eq!(counts, [5]);
    // Moving did nothing, and so the history does not show it.
    assert!(server.events[&moved].changes.is_empty());
    assert!(server.has_any_of(&prepared.commands));
}

/// The server does not know what the phone has looked up.
#[test]
fn names_stay() {
    let mut phone = Phone::default();
    for (code, name) in BARCODES.into_iter().zip(["Spaghetti", "Penne", "Farfalle", "Fusilli"]) {
        phone.home.load(record(code, Some(name)));
    }
    phone.must(json!({"type": "create_location", "location_id": id(1), "name": "Pantry"}));
    for (parent, name) in [(10, "Long pasta"), (20, "Pasta"), (30, "Other pasta")] {
        phone.must(json!({"type": "create_parent", "parent_id": id(parent), "name": name,
            "default_location_id": id(1)}));
    }
    for (product, parent, code) in [(11, 10, 0), (21, 20, 1), (22, 20, 2), (31, 30, 3)] {
        phone.must(json!({"type": "create_product", "product_id": id(product),
            "parent_id": id(parent), "barcode": {"code": BARCODES[code], "items_per_scan": 1}}));
    }
    phone.must(json!({"type": "merge_parent", "parent_id": id(10), "into_id": id(20)}));
    phone.must(json!({"type": "delete_product", "product_id": id(22)}));
    phone.must(json!({"type": "delete_parent", "parent_id": id(30)}));

    let names = |home: &Household| {
        let name = |product: &Product| home.display_name(product);
        home.products.values().map(name).collect::<Vec<_>>()
    };
    let expected = ["Spaghetti", "Penne", "Farfalle", "Fusilli"];
    assert_eq!(names(&phone.home), expected);
    let places = Places::from([(id(1), id(500))]);

    let mut without = server(&["Pantry"]);
    // Asked, and it does not exist there
    without.load(record(BARCODES[0], None));
    let mut with = server(&["Pantry"]);
    for (code, name) in BARCODES.into_iter().zip(expected) {
        with.load(record(code, Some(name)));
    }
    for (mut server, has_edits) in [(without, true), (with, false)] {
        let prepared = all(&phone, &server, &places);
        assert!(prepared.has_history);
        assert_eq!(prepared.commands.len() > phone.queue.len() - 1, has_edits);
        upload(&mut server, &prepared.commands);
        assert_eq!(names(&server), expected);
        let live = &server.products[&id(11)];
        assert_eq!(live.edits.name.is_some(), has_edits);
        assert_eq!(server.info(live).brand.as_deref(), Some("Barilla"));
    }
    let asked = codes(&phone.home, &phone.queue);
    assert_eq!(asked, BARCODES[..4].iter().map(|code| (*code).to_owned()).collect());
}

/// If the commands do not lead to what the phone has, what it has counts.
#[test]
fn what_is_there_matters_more_than_the_history() {
    let mut phone = Phone::default();
    phone.must(json!({"type": "create_location", "location_id": id(1), "name": "Pantry"}));
    phone.must(json!({"type": "create_parent", "parent_id": id(10), "name": "Eggs",
        "default_location_id": id(1), "minimum": {"value": 6, "unit": "items"}}));
    phone.must(json!({"type": "create_product", "product_id": id(11), "parent_id": id(10),
        "barcode": {"code": BARCODES[0], "items_per_scan": 6}, "edits": {"name": "Bio"}}));
    phone.must(json!({"type": "set_barcode", "product_id": id(11), "code": BARCODES[1],
        "items_per_scan": 10}));
    phone.must(json!({"type": "edit_product", "product_id": id(11), "clear": ["brand"]}));
    phone.must(json!({"type": "add", "product_id": id(11), "location_id": id(1), "count": 9000}));
    phone.must(json!({"type": "add", "product_id": id(11), "location_id": id(1), "count": 9000}));
    phone.must(json!({"type": "add_to_inbox", "item_id": id(40), "code": BARCODES[2],
        "scans": 2, "location_id": id(1), "expires_on": "2027-01-01"}));
    phone.queue.remove(6);

    let mut server = server(&["Pantry"]);
    let prepared = all(&phone, &server, &Places::from([(id(1), id(500))]));
    assert!(!prepared.has_history);
    upload(&mut server, &prepared.commands);
    check(&server);
    assert_eq!(server.lots.values().map(|lot| lot.count).collect::<Vec<_>>(), [18_000]);
    let (here, there) = (&phone.home.products[&id(11)], &server.products[&id(11)]);
    assert_eq!((&here.barcodes, &here.edits), (&there.barcodes, &there.edits));
    assert_eq!(there.cleared, BTreeSet::from([ProductField::Brand]));
    assert_eq!(server.inbox[&id(40)].location_id, Some(id(500)));
    assert_eq!(server.parents[&id(10)].minimum, phone.home.parents[&id(10)].minimum);
}

#[test]
fn it_is_the_same_there() {
    let rounds = std::env::var("ROUNDS").map_or(300, |rounds| rounds.parse().unwrap());
    let (mut merged_places, mut kept_names, mut empty_events) = (0, 0, 0);
    for seed in 0..rounds {
        let mut rng = Rng::with_seed(seed);
        let mut phone = Phone::default();
        let names = ["Kitchen", "Cellar", "PANTRY"];
        let mut server = server(&names[..rng.usize(1..=3)]);
        // Each knows something else about some of them.
        for code in BARCODES {
            if rng.u8(..3) > 0 {
                phone.home.load(record(code, Some("Bio")));
            }
            if rng.bool() {
                server.load(record(code, rng.bool().then_some("Organic")));
            }
        }

        let change = |phone: &mut Phone, rng: &mut Rng, seconds: std::ops::Range<i64>| {
            for second in seconds {
                if let Some(content) = some_change(rng, &phone.home) {
                    phone.send(new_id(rng), second, content);
                }
            }
        };
        change(&mut phone, &mut rng, 0..300);
        if phone.home.locations.is_empty() {
            continue;
        }
        let there: Vec<_> = server.locations.keys().copied().collect();
        let places: Places = phone
            .home
            .places_to_match(&phone.queue, &server)
            .iter()
            .map(|place| (place.id, place.same.unwrap_or(*rng.choice(&there).unwrap())))
            .collect();
        merged_places += usize::from(places.values().collect::<BTreeSet<_>>().len() < places.len());
        // Queues were always understood here, whatever is in them.
        let first = all(&phone, &server, &places);
        assert!(first.has_history, "seed {seed}");
        assert_eq!(first, all(&phone, &server, &places), "Always the same");
        let base = server.clone();
        upload(&mut server, &first.commands[..rng.usize(0..=first.commands.len())]);

        // It was interrupted, and used without the server for a while. Another place is new.
        let before = phone.queue.len();
        change(&mut phone, &mut rng, 300..360);
        let mut places = places;
        for place in phone.home.places_to_match(&phone.queue, &server) {
            places.entry(place.id).or_insert(there[0]);
        }
        let queue = &phone.queue[before..];
        let more =
            prepare(&phone.home, queue, &first.commands, &base, &places, time(100_000), None)
                .commands;
        let commands: Vec<_> = first.commands.into_iter().chain(more).collect();
        let ids: BTreeSet<_> = commands.iter().map(|command| command.id).collect();
        assert_eq!(ids.len(), commands.len());
        // Those that arrived before are sent again.
        upload(&mut server, &commands);
        check(&server);
        let is_same = prepare(&phone.home, &[], &commands, &base, &places, time(100_000), None);
        assert_eq!(is_same.commands, [], "seed {seed}");

        let stock = |home: &Household, places: &dyn Fn(Uuid) -> Uuid| {
            let mut stock = BTreeMap::new();
            for lot in home.lots.values().filter(|lot| lot.count > 0) {
                let what =
                    (lot.product_id, places(lot.location_id), lot.expires_on, lot.weight, lot.left);
                *stock.entry(what).or_insert(0) += lot.count;
            }
            stock
        };
        assert_eq!(stock(&phone.home, &|id| places[&id]), stock(&server, &|id| id), "seed {seed}");
        assert_eq!(phone.home.differences(&server, &BTreeSet::new()), []);

        for (id, here) in infos(&phone.home) {
            let there = &infos(&server)[&id];
            for field in ProductField::ALL.into_iter().filter(|f| *f != ProductField::Picture) {
                // The server can know more.
                assert!(!here.has(field) || there.has(field), "seed {seed}: {field:?} of {id}");
            }
        }
        for product in phone.home.products.values().filter(|p| p.deleted_at.is_some()) {
            let there = &server.products[&product.id];
            assert_eq!(product.edits.name, there.edits.name, "seed {seed}");
            assert_eq!(product.deleted_at, there.deleted_at);
        }
        let made: BTreeSet<_> = phone.queue.iter().map(|command| command.id).collect();
        kept_names += ids.difference(&made).count();

        // The whole history, apart from moves that do nothing any more.
        for event in phone.home.events.values() {
            let there = &server.events[&event.id];
            assert_eq!((event.kind, event.made_at, event.short), (there.kind, there.made_at, 0));
            let total = |changes: &[tinkeeper_rules::rows::LotChange]| {
                changes.iter().map(|change| change.delta).sum::<i64>()
            };
            assert_eq!(total(&event.changes), total(&there.changes));
            empty_events += usize::from(there.changes.is_empty());
        }
    }
    println!("{merged_places} with merged places, {kept_names} edits, {empty_events} empty events");
    assert!(merged_places > 0 && kept_names > 0 && empty_events > 0);
}

/// A phone with eggs in the pantry and jam in the cellar
fn eggs_and_jam() -> Phone {
    let mut phone = Phone::default();
    phone.must(json!({"type": "create_location", "location_id": id(1), "name": "Pantry"}));
    phone.must(json!({"type": "create_location", "location_id": id(2), "name": "Cellar"}));
    for (number, name, place) in [(10, "Eggs", 1), (20, "Jam", 2)] {
        phone.must(json!({"type": "create_parent", "parent_id": id(number), "name": name,
            "default_location_id": id(place)}));
        phone.must(json!({
            "type": "create_product", "product_id": id(number + 1), "parent_id": id(number)
        }));
        phone.must(json!({
            "type": "add", "product_id": id(number + 1), "location_id": id(place), "count": 3
        }));
    }
    phone
}

/// Without what would be refused, how many there are is only compared for what others left alone.
#[test]
fn differences_are_found() {
    let phone = eggs_and_jam();
    let mut server = server(&["Pantry", "Cellar"]);
    let places = Places::from([(id(1), id(500)), (id(2), id(501))]);
    let mut commands = all(&phone, &server, &places).commands;
    commands.pop();
    upload(&mut server, &commands);
    let jam = Difference { product_id: id(21), name: "Jam".to_owned(), here: 3, there: 0 };
    assert_eq!(phone.home.differences(&server, &BTreeSet::new()), [jam]);
    assert_eq!(phone.home.differences(&server, &BTreeSet::from([id(21)])), []);
}

/// It has refused all of them, and does so for ever.
#[test]
fn starting_again_with_other_ids() {
    let mut phone = eggs_and_jam();
    let before = phone.home.clone();
    let added = phone.queue.last().unwrap().id;
    phone.must(json!({"type": "undo", "event_id": added}));
    let mut server = server(&["Pantry", "Cellar", "Shed"]);
    let shed = Places::from([(id(1), id(502)), (id(2), id(502))]);
    let commands = all(&phone, &server, &shed).commands;
    server.locations.remove(&id(502));
    for command in commands {
        server.answer(&command, &sender(100_000));
    }
    assert!(server.is_empty() && !server.has_any_of(&phone.queue));

    let places = Places::from([(id(1), id(500)), (id(2), id(501))]);
    let again = |home: &Household, queue: &[Command], done: &[Command], server: &Household| {
        prepare(home, queue, done, server, &places, time(100_000), Some(id(9)))
    };
    let first = again(&before, &phone.queue[..8], &[], &server).commands;
    let rest = again(&phone.home, &phone.queue[8..], &first, &server).commands;
    let all = again(&phone.home, &phone.queue, &[], &server).commands;
    assert_eq!([first.clone(), rest.clone()].concat(), all);
    upload(&mut server, &first);
    upload(&mut server, &rest);
    check(&server);
    assert_eq!(phone.home.differences(&server, &BTreeSet::new()), []);
    assert!(server.events.values().any(|event| event.undoes.is_some()));
}

/// Sending stops for a while. Then some locations are gone, and others use the household as well.
#[test]
fn others_are_there_meanwhile() {
    let rounds = std::env::var("ROUNDS").map_or(300, |rounds| rounds.parse().unwrap());
    let (mut matched_again, mut refused, mut touched_some) = (0, 0, 0);
    for seed in 0..rounds {
        let mut rng = Rng::with_seed(seed);
        let mut phone = Phone::default();
        let mut second = 0;
        let mut change = |phone: &mut Phone, rng: &mut Rng, count: i64| {
            for _ in 0..count {
                second += 1;
                if let Some(content) = some_change(rng, &phone.home) {
                    phone.send(new_id(rng), second, content);
                }
            }
        };
        let count = rng.i64(5..150);
        change(&mut phone, &mut rng, count);
        let mut server = server(&["Kitchen", "Shed", "Garage", "Pantry", "Cellar"]);
        let there: Vec<_> = server.locations.keys().copied().collect();
        let mut places: Places = phone
            .home
            .places_to_match(&phone.queue, &server)
            .iter()
            .map(|place| (place.id, *rng.choice(&there).unwrap()))
            .collect();
        let first = all(&phone, &server, &places).commands;
        let done = rng.usize(0..=first.len());
        let before = phone.queue.len();
        upload(&mut server, &first[..done]);

        // An administrator removes what is not used yet, with the web page, which asks at once.
        for location_id in &there[..4] {
            let content = json!({"type": "delete_location", "location_id": location_id});
            let command =
                json!({"id": new_id(&mut rng), "made_at": time(50_000), "content": content});
            let command = Command::read(&command.to_string()).unwrap();
            let _ = server.apply(&[command], &sender(50_000));
        }
        change(&mut phone, &mut rng, 10);

        let answered: BTreeSet<_> = first[..done].iter().map(|command| command.id).collect();
        let is_open = |command: &&Command| !answered.contains(&command.id);
        let left: Vec<_> = phone.queue.iter().filter(is_open).cloned().collect();
        let open: Vec<_> = first.iter().filter(is_open).cloned().collect();
        let is_moved = server.lacks_locations_of(&open);
        for place in phone.home.places_to_match(&left, &server) {
            if places.get(&place.id).is_none_or(|id| !server.locations.contains_key(id)) {
                let now: Vec<_> = server.locations.keys().copied().collect();
                places.insert(place.id, *rng.choice(&now).unwrap());
            }
        }
        matched_again += usize::from(is_moved);
        let commands = if is_moved {
            all(&phone, &server, &places).commands
        } else {
            let new = &phone.queue[before..];
            let now = time(100_000);
            let more = prepare(&phone.home, new, &first, &server, &places, now, None).commands;
            [first.clone(), more].concat()
        };
        let mut open: Vec<_> = commands.iter().filter(is_open).cloned().collect();

        // Nobody else is there, so nothing can go wrong.
        let mut alone = server.clone();
        upload(&mut alone, &open);
        check(&alone);
        assert_eq!(phone.home.differences(&alone, &BTreeSet::new()), [], "seed {seed}");

        // Now with somebody else. If nothing is refused, nothing may look like a mistake.
        let ours: BTreeSet<_> = commands.iter().map(|command| command.id).collect();
        let mut was_refused = false;
        let other = Sender { device_id: Some(id(3)), ..sender(100_000) };
        while !open.is_empty() {
            for command in open.drain(..rng.usize(1..=open.len())) {
                was_refused |= server.answer(&command, &sender(100_000)).refusal.is_some();
            }
            if let Some(content) = some_change(&mut rng, &server) {
                let command =
                    json!({"id": new_id(&mut rng), "made_at": time(100_000), "content": content});
                let _ = server.apply(&[Command::read(&command.to_string()).unwrap()], &other);
            }
        }
        check(&server);
        refused += usize::from(was_refused);
        let touched: BTreeSet<_> = server
            .events
            .values()
            .filter(|event| !ours.contains(&event.id))
            .map(|event| event.product_id)
            .collect();
        touched_some += usize::from(!touched.is_empty());
        if !was_refused {
            assert_eq!(phone.home.differences(&server, &touched), [], "seed {seed}");
        }
    }
    println!(
        "{matched_again} matched again, {refused} refused, {touched_some} with changes of others"
    );
    assert!(matched_again > 0 && refused > 0 && touched_some > 0);
}
