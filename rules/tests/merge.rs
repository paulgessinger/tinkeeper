//! A household from a phone goes to one on a server that has something in it already.

mod random;

use std::collections::{BTreeMap, BTreeSet};

use fastrand::Rng;
use random::{BARCODES, check, new_id, some_change, time};
use serde_json::{Value, json};
use tinkeeper_rules::apply::Sender;
use tinkeeper_rules::command::Command;
use tinkeeper_rules::connect::{Places, prepare};
use tinkeeper_rules::household::Household;
use tinkeeper_rules::merge::{Food, Matches, Merged, MergedProduct, Origin, Request, merge};
use tinkeeper_rules::rows::Thing;
use uuid::Uuid;

/// A household with all that was ever done to it
#[derive(Clone, Default)]
struct Home {
    home: Household,
    queue: Vec<Command>,
}

fn id(number: u128) -> Uuid {
    Uuid::from_u128(number)
}

fn sender(now: i64) -> Sender {
    Sender { user_id: Uuid::nil(), device_id: None, now: time(now) }
}

impl Home {
    fn send(&mut self, id: Uuid, second: i64, content: Value) -> bool {
        let command = json!({"id": id, "made_at": time(second), "content": content});
        let command = Command::read(&command.to_string()).unwrap();
        let is_done = self.home.apply(std::slice::from_ref(&command), &sender(second)).is_ok();
        if is_done {
            self.queue.push(command);
        }
        is_done
    }

    /// `number` is where its ids start.
    fn must(&mut self, number: u128, content: Value) {
        let id = id(number * 1000 + self.queue.len() as u128);
        assert!(self.send(id, self.queue.len() as i64, content));
    }

    fn change(&mut self, rng: &mut Rng, seconds: std::ops::Range<i64>) {
        for second in seconds {
            if let Some(content) = some_change(rng, &self.home) {
                self.send(new_id(rng), second, content);
            }
        }
    }

    /// Late, like everything that a phone sends
    fn upload(&mut self, commands: &[Command]) {
        for command in commands {
            let command = Command::read(&command.write()).unwrap();
            let answer = self.home.answer(&command, &sender(100_000));
            assert_eq!(answer.refusal, None, "{command:?}");
        }
    }

    fn count(&self, product: u128) -> i64 {
        let lots = self.home.lots.values().filter(|lot| lot.product_id == id(product));
        lots.map(|lot| lot.count).sum()
    }
}

/// A phone, and what it has sent
struct Phone {
    it: Home,
    places: Places,
    matches: Matches,
    own: BTreeSet<Uuid>,
    seed: u128,
}

impl Phone {
    fn new(it: Home) -> Self {
        Self { it, places: Places::new(), matches: Matches::new(), own: BTreeSet::new(), seed: 0 }
    }

    fn match_places(&mut self, server: &Home, rng: &mut Rng) {
        let there: Vec<_> = server.home.locations.keys().copied().collect();
        for place in self.it.home.places_in_use(&server.home) {
            let known = self.places.get(&place.id);
            if known.is_none_or(|id| !server.home.locations.contains_key(id)) {
                let other = place.same.unwrap_or(*rng.choice(&there).unwrap());
                self.places.insert(place.id, other);
            }
        }
    }

    fn merge(&self, server: &Home, food: Food, updates: bool) -> Merged {
        merge(Request {
            phone: &self.it.home,
            server: &server.home,
            places: &self.places,
            matches: &self.matches,
            food,
            own: &self.own,
            updates,
            seed: id(self.seed),
            now: time(100_000),
        })
    }

    /// Everything at once
    fn send(&mut self, server: &mut Home, food: Food) -> Merged {
        self.send_part(server, food, usize::MAX)
    }

    fn send_part(&mut self, server: &mut Home, food: Food, count: usize) -> Merged {
        self.seed += 1;
        let merged = self.merge(server, food, true);
        self.own.extend(merged.commands.iter().map(|command| command.id));
        self.matches.clone_from(&merged.matches);
        server.upload(&merged.commands[..count.min(merged.commands.len())]);
        check(&server.home);
        merged
    }
}

/// Eggs without a barcode, and spaghetti
fn household(number: u128, eggs: i64, spaghetti: i64) -> Home {
    let mut home = Home::default();
    let ids = |other: u128| id(number * 100 + other);
    let mut must = |content| home.must(number, content);
    must(json!({"type": "create_location", "location_id": ids(1), "name": "Pantry"}));
    must(json!({"type": "create_parent", "parent_id": ids(10), "name": "Eggs",
        "default_location_id": ids(1), "minimum": {"value": number, "unit": "items"}}));
    must(json!({"type": "create_product", "product_id": ids(11), "parent_id": ids(10)}));
    must(json!({"type": "create_parent", "parent_id": ids(20),
        "name": if number == 1 { "pasta" } else { "Pasta" }, "default_location_id": ids(1)}));
    must(json!({"type": "create_product", "product_id": ids(21), "parent_id": ids(20),
        "barcode": {"code": BARCODES[0], "items_per_scan": 1}, "edits": {"name": "Spaghetti"}}));
    for (product, count) in [(11, eggs), (21, spaghetti)] {
        if count > 0 {
            must(json!({"type": "add", "product_id": ids(product), "location_id": ids(1),
                "count": count}));
        }
    }
    home
}

/// The phone is 1, the server is 2.
fn both(phone: Home) -> (Phone, Home) {
    let (mut phone, server) = (Phone::new(phone), household(2, 6, 2));
    phone.places = Places::from([(id(101), id(201))]);
    (phone, server)
}

fn line(merged: &Merged, name: &str) -> MergedProduct {
    merged.products.iter().find(|it| it.name == name).unwrap().clone()
}

fn add(product: u128, location: u128, count: i64) -> Value {
    json!({"type": "add", "product_id": id(product), "location_id": id(location), "count": count})
}

/// Something only the phone knows
fn with_jam(mut home: Home) -> Home {
    home.must(
        1,
        json!({"type": "create_parent", "parent_id": id(130), "name": "Jam",
        "default_location_id": id(101)}),
    );
    home.must(
        1,
        json!({"type": "create_product", "product_id": id(131), "parent_id": id(130),
        "edits": {"brand": "Oma"}}),
    );
    home.must(1, add(131, 101, 12_000 - 3000));
    home.must(1, add(131, 101, 3000));
    home
}

#[test]
fn the_same_food_is_counted_once() {
    let (mut phone, mut server) = both(with_jam(household(1, 4, 5)));
    let merged = phone.send(&mut server, Food::Same);
    assert_eq!([server.count(211), server.count(221), server.count(131)], [6, 2, 12_000]);
    // Of what the household knows, everything stays.
    assert_eq!(server.home.parents.len(), 3);
    assert_eq!(server.home.parents[&id(220)].name, "Pasta");
    assert_eq!(server.home.parents[&id(210)].minimum.unwrap().value, 2.0);
    let jam = line(&merged, "Jam");
    assert_eq!((jam.origin, jam.brand.as_deref()), (Origin::New, Some("Oma")));
    assert_eq!((jam.here, jam.there, jam.after), (12_000, 0, 12_000));
    let eggs = line(&merged, "Eggs");
    assert_eq!((eggs.origin, eggs.here, eggs.there, eggs.after), (Origin::Known, 4, 6, 6));
    assert_eq!((merged.total, merged.total_after), (8, 12_008));
}

#[test]
fn other_food_adds_up() {
    let (mut phone, mut server) = both(with_jam(household(1, 4, 5)));
    let merged = phone.send(&mut server, Food::Other);
    assert_eq!([server.count(211), server.count(221), server.count(131)], [10, 7, 12_000]);
    assert_eq!(line(&merged, "Eggs").after, 10);
    assert_eq!(merged.total_after, 12_017);
    // Once it is there, nothing is missing, whatever is said later.
    for food in [Food::Same, Food::Other] {
        let again = phone.merge(&server, food, true);
        assert_eq!(again.commands.is_empty(), food == Food::Other);
    }
}

/// Stopped after some of it, and connected again with the other answer
#[test]
fn another_answer_the_second_time() {
    for (first, second, expected) in
        [(Food::Same, Food::Other, [10, 7]), (Food::Other, Food::Same, [6, 2])]
    {
        for count in 0..12 {
            let (mut phone, mut server) = both(with_jam(household(1, 4, 5)));
            phone.send_part(&mut server, first, count);
            // Four of the jars were eaten since.
            let lot = json!({"product_id": id(131), "location_id": id(101)});
            phone.it.must(1, json!({"type": "use", "lot": lot, "count": 4}));
            let merged = phone.send(&mut server, second);
            assert_eq!([server.count(211), server.count(221)], expected, "{count} {second:?}");
            assert_eq!(server.count(131), 11_996);
            assert!(merged.products.iter().all(|it| !it.is_unclear));
            assert_eq!(phone.merge(&server, second, true).commands, []);
        }
    }
}

/// Both sides have changed it since it arrived, and nobody can tell whether it is the same.
#[test]
fn what_is_unclear_is_left_alone() {
    let (mut phone, mut server) = both(with_jam(household(1, 4, 5)));
    phone.send(&mut server, Food::Same);
    let use_some = |lot: Value, count| json!({"type": "use", "lot": lot, "count": count});
    let there = json!({"product_id": id(131), "location_id": id(201)});
    server.must(2, use_some(there, 1));
    // So far only there.
    assert_eq!(phone.merge(&server, Food::Same, true).commands, []);
    phone.it.must(1, use_some(json!({"product_id": id(131), "location_id": id(101)}), 3));
    let merged = phone.send(&mut server, Food::Same);
    assert_eq!(merged.commands, []);
    let jam = line(&merged, "Jam");
    assert!(jam.is_unclear);
    assert_eq!((jam.here, jam.there, jam.after), (11_997, 11_999, 11_999));

    // Thrown away and deleted there: it does not come back by itself.
    let lot = json!({"product_id": id(131), "location_id": id(201)});
    server.must(2, json!({"type": "discard", "lot": lot, "count": 9999}));
    server.must(2, json!({"type": "discard", "lot": lot, "count": 2000}));
    server.must(2, json!({"type": "delete_parent", "parent_id": id(130)}));
    let merged = phone.send(&mut server, Food::Other);
    assert!(line(&merged, "Jam").is_unclear);
    assert!(merged.commands.iter().all(|it| !it.write().contains("create_product")));
}

/// Deleted there before any of it had arrived, so nobody knew that there is some.
#[test]
fn it_comes_back_if_its_stock_never_arrived() {
    let (mut phone, mut server) = both(with_jam(household(1, 4, 5)));
    let merged = phone.merge(&server, Food::Same, true);
    let is_create = |it: &Command| it.write().contains("create_product");
    let count = merged.commands.iter().position(is_create).unwrap() + 1;
    phone.send_part(&mut server, Food::Same, count);
    server.must(2, json!({"type": "delete_parent", "parent_id": id(130)}));
    for _ in 0..2 {
        let merged = phone.send(&mut server, Food::Same);
        assert_eq!((line(&merged, "Jam").after, merged.total_after), (12_000, 12_008));
    }
}

/// What came from the phone becomes what it is there now. What others have added to it stays.
#[test]
fn changes_after_a_part_was_sent() {
    let (mut phone, mut server) = both(with_jam(household(1, 4, 5)));
    phone.send(&mut server, Food::Same);
    server.must(
        2,
        json!({"type": "edit_product", "product_id": id(131),
        "edits": {"shape": "jar"}}),
    );
    server.must(
        2,
        json!({"type": "set_barcode", "product_id": id(131), "code": BARCODES[1],
        "items_per_scan": 1}),
    );
    server.must(
        2,
        json!({"type": "edit_parent", "parent_id": id(130),
        "minimum": {"value": 3, "unit": "items"}}),
    );
    let mut must = |content| phone.it.must(1, content);
    must(json!({"type": "edit_parent", "parent_id": id(130), "name": "Marmalade"}));
    must(json!({"type": "edit_product", "product_id": id(131), "edits": {"name": "Plum"},
        "clear": ["brand"]}));
    must(json!({"type": "set_barcode", "product_id": id(131), "code": BARCODES[2],
        "items_per_scan": 1}));
    // The household has it, so its name stays.
    must(json!({"type": "edit_parent", "parent_id": id(120), "name": "Noodles"}));
    must(json!({"type": "create_parent", "parent_id": id(140), "name": "Jam",
        "default_location_id": id(101)}));
    phone.send(&mut server, Food::Same);
    let home = &server.home;
    let jam = &home.products[&id(131)];
    assert_eq!((home.display_name(jam), home.info(jam).brand), ("Plum".to_owned(), None));
    assert_eq!(jam.edits.shape.as_deref(), Some("jar"));
    assert_eq!(jam.barcodes.len(), 2);
    let names: BTreeSet<_> = home.parents.values().map(|parent| parent.name.as_str()).collect();
    assert_eq!(names, BTreeSet::from(["Eggs", "Jam", "Marmalade", "Pasta"]));
    assert_eq!(home.parents[&id(130)].minimum.unwrap().value, 3.0);
    let minimum = json!({"type": "edit_parent", "parent_id": id(130),
        "minimum": {"value": 5, "unit": "items"}});
    phone.it.must(1, minimum);
    phone.send(&mut server, Food::Same);
    assert_eq!(server.home.parents[&id(130)].minimum.unwrap().value, 5.0);

    // Merged and deleted on the phone
    let mut must = |content| phone.it.must(1, content);
    must(json!({"type": "merge_parent", "parent_id": id(130), "into_id": id(120)}));
    must(json!({"type": "delete_parent", "parent_id": id(140)}));
    phone.send(&mut server, Food::Same);
    assert_eq!(server.home.products[&id(131)].parent_id, id(220));
    assert_eq!(server.home.current(Thing::Parent, id(130)), id(220));
    assert!(server.home.parents[&id(140)].deleted_at.is_some());
    assert_eq!(phone.merge(&server, Food::Same, true).commands, []);
}

/// Others may be using it by now.
#[test]
fn only_what_nobody_else_uses_is_deleted() {
    let (mut phone, mut server) = both(with_jam(household(1, 4, 5)));
    let mut must = |content| phone.it.must(1, content);
    must(json!({"type": "create_product", "product_id": id(132), "parent_id": id(130),
        "edits": {"name": "Cherry"}}));
    phone.send(&mut server, Food::Same);
    server.must(
        2,
        json!({"type": "create_product", "product_id": id(231), "parent_id": id(130),
        "edits": {"name": "Plum"}}),
    );
    server.must(2, json!({"type": "delete_product", "product_id": id(132)}));
    // Without any stock, there is no reason to bring it back.
    assert_eq!(phone.merge(&server, Food::Same, true).commands, []);
    let lot = json!({"product_id": id(131), "location_id": id(101)});
    phone.it.must(1, json!({"type": "discard", "lot": lot, "count": 10_000}));
    phone.it.must(1, json!({"type": "discard", "lot": lot, "count": 2000}));
    phone.it.must(1, json!({"type": "delete_parent", "parent_id": id(130)}));
    phone.send(&mut server, Food::Same);
    assert!(server.home.products[&id(131)].deleted_at.is_some());
    assert!(server.home.products[&id(231)].deleted_at.is_none());
    assert!(server.home.parents[&id(130)].deleted_at.is_none());
}

/// One of them has arrived. The other one is not the same, only because it has no other name.
#[test]
fn two_with_the_same_name() {
    let mut home = with_jam(household(1, 4, 5));
    home.must(1, json!({"type": "create_product", "product_id": id(132), "parent_id": id(130)}));
    home.must(1, add(132, 101, 2));
    for count in 2..6 {
        let (mut phone, mut server) = both(home.clone());
        phone.send_part(&mut server, Food::Same, count);
        assert_eq!(server.home.products.contains_key(&id(132)), count > 2);
        // Without what was found the first time
        phone.matches.clear();
        phone.send(&mut server, Food::Same);
        assert_eq!([server.count(131), server.count(132)], [12_000, 2]);
    }
}

#[test]
fn barcodes_that_nobody_has_yet() {
    let mut home = household(1, 4, 5);
    let set = |product: u128, code: usize, count: i64| {
        json!({"type": "set_barcode", "product_id": id(product), "code": BARCODES[code],
            "items_per_scan": count})
    };
    home.must(1, set(121, 1, 6));
    home.must(1, set(121, 2, 6));
    let (mut phone, mut server) = both(with_jam(home));
    server.must(2, set(211, 2, 1));
    phone.send(&mut server, Food::Same);
    let codes = |server: &Home, product: u128| -> Vec<_> {
        let barcodes = &server.home.products[&id(product)].barcodes;
        barcodes.iter().map(|it| (it.code.clone(), it.items_per_scan)).collect()
    };
    let known = |code: usize, count: i64| (BARCODES[code].to_owned(), count);
    assert_eq!(codes(&server, 221), [known(0, 1), known(1, 6)]);
    assert_eq!(codes(&server, 211), [known(2, 1)]);
    // Of what came from here, also how many are in a package
    phone.it.must(1, set(131, 3, 2));
    phone.send(&mut server, Food::Same);
    phone.it.must(1, set(131, 3, 4));
    phone.send(&mut server, Food::Same);
    assert_eq!(codes(&server, 131), [known(3, 4)]);
}

/// The same scan was sorted out here and there, and is counted twice if both are added.
#[test]
fn sorted_out_on_both_sides() {
    let mut home = household(1, 4, 0);
    home.must(
        1,
        json!({"type": "add_to_inbox", "item_id": id(150), "code": BARCODES[3],
        "scans": 2, "location_id": id(101)}),
    );
    let (mut phone, mut server) = both(home);
    phone.send(&mut server, Food::Other);
    for (home, number) in [(&mut phone.it, 1), (&mut server, 2)] {
        home.must(
            number,
            json!({"type": "create_product", "product_id": id(number * 100 + 31),
            "parent_id": id(number * 100 + 10),
            "barcode": {"code": BARCODES[3], "items_per_scan": 1}}),
        );
        home.must(
            number,
            json!({"type": "resolve_inbox", "item_id": id(150),
            "product_id": id(number * 100 + 31), "location_id": id(number * 100 + 1)}),
        );
    }
    let merged = phone.send(&mut server, Food::Other);
    assert_eq!((merged.commands, server.count(231)), (vec![], 2));
}

#[test]
fn whether_somebody_else_was_there() {
    let mut phone = Phone::new(with_jam(household(1, 4, 5)));
    phone.places = Places::from([(id(101), id(201))]);
    let mut server = Home::default();
    server.must(2, json!({"type": "create_location", "location_id": id(201), "name": "Pantry"}));
    phone.send(&mut server, Food::Same);
    let is_alone = |server: &Home| phone.it.home.is_origin_of(&server.home, &phone.own);
    assert!(is_alone(&server));
    for content in [
        add(131, 201, 1),
        json!({"type": "add_to_inbox", "item_id": id(250), "code": BARCODES[3], "scans": 1}),
        json!({"type": "create_parent", "parent_id": id(230), "name": "Salt",
            "default_location_id": id(201)}),
        json!({"type": "create_product", "product_id": id(231), "parent_id": id(130)}),
    ] {
        let mut server = server.clone();
        server.must(2, content);
        assert!(!is_alone(&server));
    }
}

/// Two phones with the same backup, for example. Its things have the same ids, but are known.
#[test]
fn another_phone_was_faster() {
    let home = with_jam(household(1, 4, 5));
    let (mut one, mut server) = both(home.clone());
    let (mut two, _) = both(home);
    one.send(&mut server, Food::Same);
    two.seed = 50;
    let merged = two.send(&mut server, Food::Same);
    assert_eq!((merged.commands, server.count(131)), (vec![], 12_000));
}

#[test]
fn products_without_a_barcode_go_by_name() {
    let mut home = household(1, 4, 5);
    // The same name, but another brand
    let mut must = |content| home.must(1, content);
    must(json!({"type": "create_product", "product_id": id(112), "parent_id": id(110),
        "edits": {"name": "Bio", "brand": "Hof"}}));
    must(json!({"type": "create_product", "product_id": id(113), "parent_id": id(110),
        "edits": {"name": "BIO", "brand": "Wald"}}));
    must(json!({"type": "create_product", "product_id": id(114), "parent_id": id(110),
        "barcode": {"code": BARCODES[1], "items_per_scan": 1}, "edits": {"name": "Bio"}}));
    let (mut phone, mut server) = both(home);
    server.must(
        2,
        json!({"type": "create_product", "product_id": id(212), "parent_id": id(210),
        "barcode": {"code": BARCODES[2], "items_per_scan": 1},
        "edits": {"name": "bio", "brand": "HOF"}}),
    );
    let merged = phone.send(&mut server, Food::Same);
    let known: Vec<_> = merged.products.iter().filter(|it| it.origin == Origin::Known).collect();
    let known: Vec<_> = known.iter().map(|it| it.product_id).collect();
    assert_eq!(known, [id(212), id(211), id(221)]);
    assert!(server.home.products.contains_key(&id(113)));
    assert!(server.home.products.contains_key(&id(114)));
}

/// Its products are already somewhere, so nobody needs it. One without any was made on purpose.
#[test]
fn parents_without_new_products() {
    let mut home = household(1, 4, 5);
    let mut must = |content| home.must(1, content);
    must(json!({"type": "edit_parent", "parent_id": id(120), "name": "Noodles"}));
    must(json!({"type": "create_parent", "parent_id": id(130), "name": "Salt",
        "default_location_id": id(101), "minimum": {"value": 1, "unit": "items"}}));
    let (mut phone, mut server) = both(home);
    phone.send(&mut server, Food::Other);
    let names: BTreeSet<_> = server.home.parents.values().map(|it| it.name.as_str()).collect();
    assert_eq!(names, BTreeSet::from(["Eggs", "Pasta", "Salt"]));
    assert_eq!(server.count(221), 7);
    assert_eq!(phone.merge(&server, Food::Other, false).commands, []);
}

#[test]
fn unknown_barcodes() {
    let item = |number: u128, code: &str, place: u128| {
        json!({"type": "add_to_inbox", "item_id": id(number), "code": code, "scans": 2,
            "location_id": id(place)})
    };
    let mut home = household(1, 4, 5);
    home.must(1, item(150, BARCODES[3], 101));
    home.must(1, item(151, BARCODES[4], 101));
    home.must(1, item(152, BARCODES[4], 101));
    for (food, added, waiting) in [(Food::Same, 2, 3), (Food::Other, 3, 4)] {
        let (mut phone, mut server) = both(home.clone());
        server.must(2, item(250, BARCODES[3], 201));
        assert_eq!(phone.send(&mut server, food).inbox, added);
        assert_eq!(phone.send(&mut server, food).inbox, 0);
        assert_eq!(server.home.inbox.len(), waiting);
        // Sorted out on the phone
        phone.it.must(1, json!({"type": "discard_inbox", "item_id": id(151)}));
        phone.send(&mut server, food);
        assert!(!server.home.inbox[&id(151)].is_waiting());
        assert!(server.home.inbox[&id(152)].is_waiting());
    }
}

/// Random households, sent in one go or in parts, with changes on the phone in between and
/// another answer. Somebody else changes things as well, or not.
#[test]
fn it_all_adds_up() {
    let rounds = std::env::var("ROUNDS").map_or(300, |rounds| rounds.parse().unwrap());
    let mut seen: BTreeMap<&str, usize> = BTreeMap::new();
    for seed in 0..rounds {
        let mut rng = Rng::with_seed(seed);
        let mut phone = Phone::new(Home::default());
        phone.it.change(&mut rng, 0..200);
        let mut server = Home::default();
        for (number, name) in ["Kitchen", "Cellar", "Pantry"].into_iter().enumerate() {
            let content = json!({"type": "create_location",
                "location_id": id(500 + number as u128), "name": name});
            server.must(5, content);
        }
        let food = |rng: &mut Rng| if rng.bool() { Food::Same } else { Food::Other };
        let mut answer = food(&mut rng);
        let has_begun_empty = rng.u8(..4) == 0;
        if has_begun_empty {
            // Some of the history was sent to it, and then somebody else came.
            for place in phone.it.home.places_to_match(&phone.it.queue, &server.home) {
                phone.places.insert(place.id, place.same.unwrap_or(id(500)));
            }
            let commands = prepare(
                &phone.it.home,
                &phone.it.queue,
                &[],
                &server.home,
                &phone.places,
                time(100_000),
                None,
            )
            .commands;
            phone.own.extend(commands.iter().map(|command| command.id));
            let count = rng.usize(0..=commands.len());
            server.upload(&commands[..count]);
            assert!(phone.it.home.is_origin_of(&server.home, &phone.own), "seed {seed}");
        } else {
            server.change(&mut rng, 0..200);
        }
        phone.match_places(&server, &mut rng);
        let before = server.clone();
        let is_alone = rng.bool();
        let parts = rng.usize(0..3);
        for part in 0..parts {
            phone.send_part(&mut server, answer, rng.usize(0..30));
            let now = 1000 * (1 + part as i64);
            phone.it.change(&mut rng, now..now + 20);
            if !is_alone {
                server.change(&mut rng, now..now + 10);
            }
            phone.match_places(&server, &mut rng);
            answer = food(&mut rng);
        }
        let preview = phone.merge(&server, answer, true);
        assert_eq!(preview, phone.merge(&server, answer, true), "Always the same");
        let merged = phone.send(&mut server, answer);

        // What was shown before is what came of it.
        let total = |home: &Home| home.home.lots.values().map(|lot| lot.count).sum::<i64>();
        assert_eq!(merged.total_after, total(&server), "seed {seed}");
        for product in &merged.products {
            let lots = server.home.lots.values().filter(|it| it.product_id == product.product_id);
            assert_eq!(lots.map(|lot| lot.count).sum::<i64>(), product.after, "seed {seed}");
        }
        // Nothing is missing any more, apart from what nobody can tell.
        let after = phone.merge(&server, answer, false);
        assert_eq!(after.commands, [], "seed {seed}");
        assert_eq!(after.total, after.total_after);
        for product in &after.products {
            assert!(product.wanted == product.arrived || product.is_unclear, "seed {seed}");
            *seen.entry(if product.is_unclear { "unclear" } else { "clear" }).or_default() += 1;
            let origin = match product.origin {
                Origin::New => "new",
                Origin::Known => "known",
                Origin::Phone => "from here",
            };
            *seen.entry(origin).or_default() += 1;
        }
        // Whatever was sent before, others keep theirs, and what is on the phone comes on top.
        if is_alone && !has_begun_empty {
            assert!(merged.products.iter().all(|it| !it.is_unclear), "seed {seed}");
            let known: BTreeSet<_> = after
                .products
                .iter()
                .filter(|it| it.origin == Origin::Known)
                .map(|it| it.product_id)
                .collect();
            let on_phone = total(&phone.it);
            let of_known: i64 = after
                .products
                .iter()
                .filter(|it| known.contains(&it.product_id))
                .map(|it| it.here)
                .sum();
            let added = if answer == Food::Other { on_phone } else { on_phone - of_known };
            assert_eq!(total(&server), total(&before) + added, "seed {seed}");
            if answer == Food::Same {
                for product in before.home.products.keys() {
                    let count = |home: &Home| {
                        let lots = home.home.lots.values().filter(|it| it.product_id == *product);
                        lots.map(|lot| lot.count).sum::<i64>()
                    };
                    assert_eq!(count(&before), count(&server), "seed {seed}");
                }
            }
        }
        // All that is on the phone is there, or its products are under another parent product.
        let there: BTreeSet<_> = after.products.iter().map(|it| it.product_id).collect();
        for parent in phone.it.home.parents.values().filter(|it| it.deleted_at.is_none()) {
            let id = phone.matches.get(&parent.id);
            let is_there = id.is_some_and(|id| {
                let id = server.home.current(Thing::Parent, *id);
                server.home.parents[&id].deleted_at.is_none()
            });
            let mut products =
                phone.it.home.products.values().filter(|it| it.parent_id == parent.id);
            let is_elsewhere = products.all(|it| {
                it.deleted_at.is_some()
                    || phone.matches.get(&it.id).is_some_and(|id| there.contains(id))
            });
            // Others may have deleted it.
            assert!(is_there || is_elsewhere || !is_alone, "seed {seed}");
        }
        for item in phone.it.home.inbox.values().filter(|item| item.is_waiting()) {
            let is_there = server.home.inbox.contains_key(&item.id);
            assert!(is_there || answer == Food::Same, "seed {seed}");
        }
    }
    println!("{seen:?}");
    for what in ["unclear", "clear", "known", "from here"] {
        assert!(seen.contains_key(what), "{what}");
    }
}

/// Somebody else uses the household just then. What was meant for how it was before may be
/// refused, or do something else, and is made good the next time.
#[test]
fn others_are_faster() {
    let rounds = std::env::var("ROUNDS").map_or(1000, |rounds| rounds.parse().unwrap());
    let (mut again, mut refused, mut unclear) = (0, 0, 0);
    for seed in 0..rounds {
        let mut rng = Rng::with_seed(seed);
        let mut phone = Phone::new(Home::default());
        phone.it.change(&mut rng, 0..100);
        let mut server = household(2, 6, 2);
        let other = Sender { device_id: Some(id(3)), ..sender(100_000) };
        let food = if rng.bool() { Food::Same } else { Food::Other };
        let mut tries = 0;
        loop {
            phone.match_places(&server, &mut rng);
            let merged = phone.merge(&server, food, tries == 0);
            if merged.commands.is_empty() {
                for product in &merged.products {
                    unclear += usize::from(product.is_unclear);
                    assert!(product.wanted == product.arrived || product.is_unclear, "seed {seed}");
                }
                break;
            }
            tries += 1;
            assert!(tries < 5, "seed {seed}: {:?}", merged.commands);
            phone.seed += 1;
            phone.own.extend(merged.commands.iter().map(|command| command.id));
            phone.matches = merged.matches;
            for command in merged.commands {
                if tries == 1
                    && rng.bool()
                    && let Some(content) = some_change(&mut rng, &server.home)
                {
                    let theirs = json!({"id": new_id(&mut rng), "made_at": time(100_000),
                            "content": content});
                    let theirs = Command::read(&theirs.to_string()).unwrap();
                    let _ = server.home.apply(&[theirs], &other);
                }
                let answer = server.home.answer(&command, &sender(100_000));
                refused += usize::from(answer.refusal.is_some());
            }
            check(&server.home);
        }
        again += usize::from(tries > 1);
    }
    println!("{again} again, {refused} refused, {unclear} unclear");
    assert!(again > 0 && refused > 0 && unclear > 0);
}
