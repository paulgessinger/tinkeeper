//! A household goes into a file, and from there into another one.

mod random;

use std::collections::{BTreeMap, BTreeSet};

use fastrand::Rng;
use random::{check, new_id, some_change, time};
use serde_json::{Value, json};
use tinkeeper_rules::apply::Sender;
use tinkeeper_rules::command::Command;
use tinkeeper_rules::household::Household;
use tinkeeper_rules::rows::{EventType, Row, User};
use tinkeeper_rules::transfer::{About, END, File, Imported, import};
use uuid::Uuid;

const NOW: i64 = 1_000_000;

fn id(number: u128) -> Uuid {
    Uuid::from_u128(number)
}

fn new_household() -> Household {
    let mut home = Household { change: 7, ..Household::default() };
    for (number, name) in [(901, "pantry"), (902, "Garage")] {
        home.load(
            serde_json::from_value(
                json!({"table": "location", "row": {"id": id(number), "name": name}}),
            )
            .unwrap(),
        );
    }
    home.load(Row::User(User { id: id(900), name: "Ada".into() }));
    home
}

fn random_household(rng: &mut Rng) -> Household {
    let mut home = Household::default();
    for (number, name) in [(1, "Ada"), (2, "Ben"), (3, "Ben")] {
        home.load(Row::User(User { id: id(number), name: name.into() }));
    }
    for second in 0..rng.i64(1..200) {
        let Some(content) = some_change(rng, &home) else { continue };
        // Several in the same second
        let command = json!({"id": new_id(rng), "made_at": time(second / 5), "content": content});
        let command = Command::read(&command.to_string()).unwrap();
        let user_id = id(rng.u128(1..4));
        let sender = Sender { user_id, device_id: None, now: time(second / 5) };
        let _ = home.apply(&[command], &sender);
    }
    home
}

fn exported(home: &Household) -> File {
    let text = home.export(About::default());
    // A server has the events only one part after the other.
    let mut parts = home.clone();
    parts.forget_history();
    let mut events: Vec<_> = home.events.values().cloned().collect();
    events.sort_by_key(|event| (event.made_at, event.change, event.id));
    let mut same = parts.export_start(About::default());
    for (index, part) in events.chunks(7).enumerate() {
        same += &parts.export_history(part.to_vec(), index == 0);
    }
    assert_eq!(same + END, text);
    File::read(&text).unwrap()
}

fn put(file: &File, home: &mut Household) -> Result<Imported, String> {
    let done = import(file, home, id(77), id(900), time(NOW)).map_err(|it| it.message)?;
    for row in done.rows.clone() {
        home.load(row);
    }
    home.change = done.change;
    Ok(done)
}

/// Without ids, which are new everywhere
fn without_ids(file: &File) -> Value {
    let mut ids: BTreeMap<String, usize> = BTreeMap::new();
    let mut value = serde_json::to_value(file).unwrap();
    // The first people were there already or not, so they are in another order.
    let names: BTreeMap<_, _> =
        file.people.iter().map(|it| (it.id.to_string(), it.name.clone())).collect();
    fn walk(
        value: &mut Value,
        ids: &mut BTreeMap<String, usize>,
        names: &BTreeMap<String, String>,
    ) {
        match value {
            Value::Object(fields) => {
                fields.remove("people");
                // Those that are not used
                fields.remove("locations");
                fields.values_mut().for_each(|value| walk(value, ids, names));
            }
            Value::Array(values) => values.iter_mut().for_each(|value| walk(value, ids, names)),
            Value::String(text) if text.parse::<Uuid>().is_ok() => {
                *text = names.get(text).cloned().unwrap_or_else(|| {
                    let next = ids.len();
                    ids.entry(text.clone()).or_insert(next).to_string()
                });
            }
            _ => {}
        }
    }
    walk(&mut value, &mut ids, &names);
    // Locations go by the name that is there already.
    serde_json::from_str(&value.to_string().replace("Pantry", "pantry")).unwrap()
}

#[test]
fn everything_comes_back() {
    let rounds = std::env::var("ROUNDS").map_or(300, |rounds| rounds.parse().unwrap());
    let mut kinds = BTreeSet::new();
    for round in 0..rounds {
        let mut rng = Rng::with_seed(round);
        let from = random_household(&mut rng);
        kinds.extend(from.events.values().map(|event| event.kind));
        let file = exported(&from);
        let mut to = new_household();
        let done = put(&file, &mut to).unwrap_or_else(|error| panic!("{round}: {error}"));
        check(&to);
        let again = exported(&to);
        // Things of the same time and name are in the order of their ids.
        let is_ordered =
            |file: &File| file.history.windows(2).all(|two| two[0].made_at <= two[1].made_at);
        assert!(is_ordered(&file) && is_ordered(&again));
        let sorted = |file: &File| {
            let mut file = file.clone();
            // By what cannot be the same twice
            file.parent_products.sort_by_key(|it| (it.deleted_at, it.name.clone()));
            for parent in &mut file.parent_products {
                parent.products.clear();
            }
            file.inbox.clear();
            without_ids(&file)
        };
        assert_eq!(sorted(&file), sorted(&again), "{round}");
        assert_eq!(to.change, 7 + (from.events.len() as i64).max(1));

        let same = |old: Uuid| Uuid::new_v5(&id(77), old.as_bytes());
        for product in from.products.values() {
            let new = &to.products[&same(product.id)];
            assert_eq!(new.parent_id, same(product.parent_id));
            assert_eq!(
                (&new.barcodes, &new.edits, &new.cleared, new.created_at, new.deleted_at),
                (
                    &product.barcodes,
                    &product.edits,
                    &product.cleared,
                    product.created_at,
                    product.deleted_at
                )
            );
            let count = |home: &Household, id: Uuid| {
                home.lots.values().filter(|lot| lot.product_id == id).map(|lot| lot.count).sum()
            };
            let (before, after): (i64, i64) = (count(&from, product.id), count(&to, new.id));
            assert_eq!(before, after);
        }
        for item in from.inbox.values() {
            let new = &to.inbox[&same(item.id)];
            assert_eq!(new.event_id, item.event_id.map(same));
            assert_eq!(
                (&new.code, new.scans, new.discarded_at),
                (&item.code, item.scans, item.discarded_at)
            );
        }

        // The same once more is not a mistake, but another time is one.
        if !file.parent_products.is_empty() {
            assert!(!done.is_repeated);
            assert!(put(&file, &mut to.clone()).unwrap().is_repeated);
        }
        // It goes on like any other household.
        for second in 0..30 {
            let Some(content) = some_change(&mut rng, &to) else { continue };
            let made_at = time(NOW + second);
            let command = json!({"id": new_id(&mut rng), "made_at": made_at, "content": content});
            let command = Command::read(&command.to_string()).unwrap();
            let sender = Sender { user_id: id(900), device_id: None, now: made_at };
            let _ = to.apply(&[command], &sender);
        }
        check(&to);
    }
    assert_eq!(kinds.len(), 9, "{kinds:?}");
}

fn read(value: &Value) -> File {
    File::read(&value.to_string()).unwrap()
}

fn small() -> Value {
    json!({
        "format": "tinkeeper-household",
        "version": 1,
        "locations": [{"name": "Pantry"}, {"name": "Shed"}],
        "people": [{"id": id(1), "name": "ADA"}, {"id": id(2), "name": "Ben"}],
        "parent_products": [{
            "id": id(10), "name": "Pasta", "default_location": "Shed",
            "products": [{
                "id": id(11), "name": "Penne", "size": {"value": 500, "unit": "g"},
                "barcodes": [{"code": "4000000000013", "items_per_scan": 1}],
                "stock": [{"location": "Shed", "count": 3}],
            }],
        }],
    })
}

/// `at` is where, as a JSON pointer.
fn changed(at: &str, value: Value) -> Value {
    let mut file = small();
    let (parent, name) = at.rsplit_once('/').unwrap();
    file.pointer_mut(parent).unwrap()[name] = value;
    file
}

/// Other programs can write one, with as little as this in it.
#[test]
fn stock_without_a_history() {
    let mut home = new_household();
    put(&read(&small()), &mut home).unwrap();
    check(&home);
    let product = home.products.values().next().unwrap();
    assert_eq!(product.edits.name.as_deref(), Some("Penne"));
    assert_eq!(product.edits.size.unwrap().value, 500.0);
    let event = home.events.values().next().unwrap();
    assert_eq!((event.kind, event.user_id), (EventType::Add, id(900)));
    assert_eq!(home.locations.len(), 3);
}

#[test]
fn people_with_the_same_name() {
    let mut home = new_household();
    put(&read(&small()), &mut home).unwrap();
    let names: Vec<_> = home.users.values().map(|user| user.name.as_str()).collect();
    assert_eq!(names.len(), 2, "{names:?}");
    // Nobody can say which of the two it is.
    let mut home = new_household();
    let people = json!([{"id": id(1), "name": "Ada"}, {"id": id(2), "name": "Ada"}]);
    put(&read(&changed("/people", people)), &mut home).unwrap();
    assert_eq!(home.users.len(), 3);
}

/// What only the other server knew about a barcode stays, without hiding what this one knows.
#[test]
fn keeps_what_is_not_known_here() {
    let file = read(&changed("/parent_products/0/products/0/edits", json!({"brand": "Mine"})));
    let mut home = new_household();
    let record = json!({"code": "4000000000013", "info": {"name": "Penne rigate"}});
    home.load(serde_json::from_value(json!({"table": "record", "row": record})).unwrap());
    put(&file, &mut home).unwrap();
    let product = home.products.values().next().unwrap();
    assert_eq!(product.edits.name, None);
    assert_eq!(product.edits.brand.as_deref(), Some("Mine"));
    assert_eq!(product.edits.size.unwrap().value, 500.0);
}

#[test]
fn only_into_an_empty_household() {
    let mut home = new_household();
    put(&read(&small()), &mut home).unwrap();
    let refused = import(&read(&small()), &home, id(78), id(900), time(NOW)).unwrap_err();
    assert!(refused.message.contains("already"), "{refused}");
}

/// Files from before anybody could take a part out of something
#[test]
fn reads_the_first_version() {
    let mut home = new_household();
    let file = read(&changed("/version", json!(1)));
    put(&file, &mut home).unwrap();
    assert!(home.lots.values().all(|lot| lot.left.is_none()));
}

#[test]
fn refuses_what_is_no_export() {
    for text in ["", "[]", "{}", "null", r#"{"format": "x", "version": 1}"#] {
        assert!(File::read(text).unwrap_err().message.contains("not a file"), "{text}");
    }
    let newer = File::read(&changed("/version", json!(3)).to_string()).unwrap_err();
    assert!(newer.message.contains("newer"), "{newer}");
    let wrong = File::read(&changed("/people", json!([{"id": 1}])).to_string()).unwrap_err();
    assert!(wrong.message.contains("line 1"), "{wrong}");
}

#[test]
fn refuses_what_does_not_fit() {
    let product = "/parent_products/0/products/0";
    let event = |more: Value| {
        let mut event =
            json!({"id": id(20), "type": "add", "made_at": time(0), "product_id": id(11)});
        event.as_object_mut().unwrap().extend(more.as_object().unwrap().clone());
        event
    };
    let undo = event(json!({"id": id(21), "type": "undo", "undoes": id(20)}));
    let use_one = json!([{"location": "Shed", "delta": -1}]);
    let receipt = |line: Value| {
        let mut whole = json!({"id": id(31), "kind": "item", "text": "X", "amount": 1, "count": 1});
        whole.as_object_mut().unwrap().extend(line.as_object().unwrap().clone());
        json!([{"id": id(30), "currency": "EUR", "lines": [whole]}])
    };
    let twice = |at: &str| {
        let first = small().pointer(at).unwrap().clone();
        changed(at.rsplit_once("/0").unwrap().0, json!([first, first]))
    };
    let mut same_code = small();
    same_code["parent_products"][0]["products"]
        .as_array_mut()
        .unwrap()
        .push(json!({"id": id(12), "barcodes": [{"code": "4000000000013", "items_per_scan": 1}]}));
    for (message, file) in [
        ("same person twice", twice("/people/0")),
        ("same location “Pantry” twice", twice("/locations/0")),
        ("same parent product twice", twice("/parent_products/0")),
        ("same product twice", twice(product)),
        ("same barcode 4000000000013 twice", same_code),
        ("location “Attic” that", changed("/parent_products/0/default_location", json!("Attic"))),
        ("needs a default", changed("/parent_products/0/default_location", json!(null))),
        (
            "“Pasta”: Items and",
            changed("/parent_products/0/minimum", json!({"value": 1.5, "unit": "items"})),
        ),
        ("newer", changed("/parent_products/0/minimum", json!({"value": 1, "unit": "cups"}))),
        ("but not the product", changed("/parent_products/0/deleted_at", json!(time(0)))),
        ("was deleted", changed(&format!("{product}/deleted_at"), json!(time(0)))),
        ("shape", changed(&format!("{product}/shape"), json!("barrel"))),
        ("shape", changed(&format!("{product}/size/unit"), json!("items"))),
        ("number of items", changed(&format!("{product}/stock/0/count"), json!(-1))),
        ("weight", changed(&format!("{product}/stock/0/grams"), json!(0))),
        (
            "from 1 to 10000000",
            changed(&format!("{product}/stock/0/left"), json!({"value": 0, "unit": "g"})),
        ),
        (
            "history is wrong",
            changed("/history", json!([event(json!({"amount": {"value": 2, "unit": "g"}}))])),
        ),
        ("date", changed(&format!("{product}/stock/0/expires_on"), json!("1900-01-01"))),
        ("“Penne”: ", changed(&format!("{product}/barcodes/0/code"), json!("4000000000014"))),
        ("newer", changed("/history", json!([event(json!({"type": "eat"}))]))),
        ("person that", changed("/history", json!([event(json!({"person_id": id(5)}))]))),
        ("product that", changed("/history", json!([event(json!({"product_id": id(5)}))]))),
        ("history twice", changed("/history", json!([event(json!({})), event(json!({}))]))),
        ("history that", changed("/history", json!([undo]))),
        (
            "undo twice",
            changed(
                "/history",
                json!([
                    event(json!({})),
                    undo,
                    event(json!({"id": id(22), "type": "undo", "undoes": id(20)}))
                ]),
            ),
        ),
        ("Only an undo", changed("/history", json!([event(json!({"type": "undo"}))]))),
        (
            "number in",
            changed(
                "/history",
                json!([event(json!({"changes": [{"location": "Shed", "delta": i64::MIN}]}))]),
            ),
        ),
        (
            "price",
            changed("/history", json!([event(json!({"price": {"value": -1, "currency": "EUR"}}))])),
        ),
        (
            "history that",
            changed(
                "/inbox",
                json!([
            {"id": id(40), "code": "4000000000020", "scans": 1, "event_id": id(5)}]),
            ),
        ),
        ("history that", changed("/receipts", receipt(json!({"event_id": id(5)})))),
        ("not food", changed("/receipts", receipt(json!({"event_id": id(5), "not_food": true})))),
        ("amount", changed("/receipts", receipt(json!({"amount": i64::MAX})))),
        ("product that", changed("/receipt_links", json!([{"key": "x", "product_id": id(5)}]))),
    ] {
        let refused = put(&read(&file), &mut new_household()).unwrap_err();
        assert!(refused.contains(message), "{message}: {refused}");
    }
    // More was taken out than was ever put in, and there are 3: so 4 must have been there.
    let history = json!([event(json!({"type": "use", "changes": use_one}))]);
    let mut home = new_household();
    put(&read(&changed("/history", history)), &mut home).unwrap();
    check(&home);
    assert!(home.events.values().any(|event| event.changes[0].delta == 4));
}

#[test]
fn local_nameless_user_exports_without_people_and_reimports() {
    let mut from = Household::default();
    let local_user = id(1);
    from.load(Row::User(User { id: local_user, name: String::new() }));
    let sender = Sender { user_id: local_user, device_id: None, now: time(10) };
    let commands: Vec<_> = [
        json!({"id": id(10), "made_at": time(10), "content": {"type": "create_location", "location_id": id(20), "name": "Pantry"}}),
        json!({"id": id(11), "made_at": time(10), "content": {"type": "create_parent", "parent_id": id(21), "name": "Pasta", "default_location_id": id(20)}}),
        json!({"id": id(12), "made_at": time(10), "content": {"type": "create_product", "product_id": id(22), "parent_id": id(21), "barcode": {"code": "4000000000013", "items_per_scan": 1}}}),
        json!({"id": id(13), "made_at": time(10), "content": {"type": "add", "product_id": id(22), "location_id": id(20), "count": 2}}),
        json!({"id": id(14), "made_at": time(10), "content": {"type": "add_to_inbox", "item_id": id(23), "code": "4000000000020", "scans": 1, "location_id": id(20)}}),
    ]
    .into_iter()
    .map(|value| Command::read(&value.to_string()).unwrap())
    .collect();
    from.apply(&commands, &sender).unwrap();

    let file = exported(&from);
    assert!(file.people.is_empty());
    assert_eq!(file.history.len(), 1);
    assert_eq!(file.history[0].person_id, None);
    assert_eq!(file.inbox.len(), 1);
    assert_eq!(file.inbox[0].person_id, None);

    let mut to = new_household();
    put(&file, &mut to).unwrap();
    check(&to);
    assert_eq!(to.events.len(), 1);
    assert_eq!(to.events.values().next().unwrap().user_id, id(900));
    assert_eq!(to.inbox.len(), 1);
    assert_eq!(to.inbox.values().next().unwrap().user_id, id(900));
}
