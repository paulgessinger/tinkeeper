//! Random changes, and what has to be true for every household. For several tests.

use std::collections::{BTreeMap, BTreeSet};

use chrono::{DateTime, TimeDelta};
use fastrand::Rng;
use serde_json::{Value, json};
use tinkeeper_rules::household::Household;
use tinkeeper_rules::rows::{Lot, LotRef, Time};
use uuid::Uuid;

pub const BARCODES: [&str; 5] =
    ["3017620422003", "4000000000013", "4000000000020", "4000000000037", "4000000000044"];

pub fn new_id(rng: &mut Rng) -> Uuid {
    uuid::Builder::from_random_bytes(rng.u128(..).to_be_bytes()).into_uuid()
}

pub fn time(seconds: i64) -> Time {
    DateTime::from_timestamp(1_800_000_000, 0).unwrap() + TimeDelta::seconds(seconds)
}

pub fn some<T: Copy>(rng: &mut Rng, from: &[T]) -> Option<T> {
    rng.choice(from.iter().copied())
}

/// Few names, barcodes and items, so that the phones often mean the same.
pub fn some_change(rng: &mut Rng, home: &Household) -> Option<Value> {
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
    // What is weighed is in grams, and some products have a size in pieces.
    let unit = lot.map(|lot| if lot.weight.is_some() { "g" } else { "pieces" });
    let few = json!({"value": rng.i64(1..=4), "unit": unit});
    let part = if unit == Some("g") { json!({"value": 160, "unit": unit}) } else { few };

    Some(match rng.u8(..70) {
        _ if locations.is_empty() => {
            json!({"type": "create_location", "location_id": new_id(rng), "name": place})
        }
        0..14 => json!({
            "type": "add", "product_id": some(rng, &products)?,
            "location_id": some(rng, &locations)?, "expires_on": date, "weight": weight,
            "count": rng.i64(1..4),
        }),
        14..22 => json!({"type": "use", "lot": lot_ref?, "count": count}),
        22 => json!({"type": "discard", "lot": lot_ref?, "count": count}),
        23 => json!({"type": "discard", "lot": lot_ref?, "count": 1, "amount": part}),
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
            "edits": {
                "brand": rng.bool().then_some("Mutti"), "shape": "tin",
                "size": (rng.u8(..4) > 0).then(|| json!({"value": 6, "unit": "pieces"})),
            },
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
        60..68 => json!({"type": "use", "lot": lot_ref?, "count": 1, "amount": part}),
        68..70 => json!({
            "type": "set_left", "lot": lot_ref?, "count": count,
            "left": rng.bool().then_some(part),
        }),
        _ => json!({
            "type": "remove_barcode", "product_id": some(rng, &products)?, "code": code
        }),
    })
}

/// What has to be true for every household, whatever happened.
pub fn check(home: &Household) {
    let mut sums: BTreeMap<Uuid, i64> = BTreeMap::new();
    for event in home.events.values() {
        assert!(home.products.contains_key(&event.product_id));
        assert!(event.undoes.is_none_or(|id| home.events.contains_key(&id)));
        for change in &event.changes {
            *sums.entry(change.lot_id).or_default() += change.delta;
        }
    }
    for event in home.events.values().filter(|event| event.is_part_taken()) {
        // What was in it is what was taken out and what is left.
        let lot = |sign: i64| {
            let mut changes = event.changes.iter().filter(|change| change.delta == sign);
            changes.next().map(|change| &home.lots[&change.lot_id])
        };
        let (before, after) = (lot(-1).unwrap(), lot(1));
        assert_eq!(event.changes.len(), 1 + usize::from(after.is_some()));
        let amount = event.amount.unwrap();
        let after = after.map_or(0, |lot| lot.left.unwrap().value);
        let was = before.left.map(|left| left.value).or(before.weight).unwrap_or(6);
        assert_eq!(was, after + amount.value);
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
