//! What came out of the Python code that did all this before (`stock.py` and `products.py`), for
//! random commands of one person. `README.md` says where the rules differ on purpose.
//!
//! `CASES=<file>` checks another recording than the one that is kept here.

use serde_json::{Map, Value, json};
use tinkeeper_rules::apply::Sender;
use tinkeeper_rules::command::Command;
use tinkeeper_rules::household::Household;
use tinkeeper_rules::rows::{Date, Record, Row, User};
use uuid::Uuid;

const USER: Uuid = Uuid::from_u128(2);

#[test]
fn does_the_same() {
    let path = std::env::var("CASES")
        .unwrap_or_else(|_| concat!(env!("CARGO_MANIFEST_DIR"), "/tests/python.json").into());
    let cases: Vec<Value> = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    assert!(!cases.is_empty());
    for (number, case) in cases.iter().enumerate() {
        play(case, number);
    }
}

fn play(case: &Value, number: usize) {
    let mut home = Household::default();
    home.load(Row::User(User { id: USER, name: "Demo".into() }));
    for record in case["records"].as_array().unwrap() {
        let record: Record = serde_json::from_value(record.clone()).unwrap();
        home.load(Row::Record(record));
    }
    let today: Date = serde_json::from_value(case["today"].clone()).unwrap();

    for (index, step) in case["steps"].as_array().unwrap().iter().enumerate() {
        let place = format!("case {number}, step {index}: {}", step["command"]);
        let command = Command::read(&step["command"].to_string()).unwrap();
        let sender = Sender { user_id: USER, device_id: None, now: command.made_at };
        let before = home.clone();
        let done = home.apply(std::slice::from_ref(&command), &sender);
        let refused = done.as_ref().err().map(|(_, refusal)| json!(refusal.code));
        assert_eq!(refused.as_ref(), step.get("refused"), "{place}");
        if refused.is_some() {
            assert_eq!(home, before, "{place}");
        } else if let Some(expected) = step.get("result") {
            let result = home.event_result(command.id, done.unwrap().repeated[0]);
            compare(&json!(result), expected, &place);
        }
        if let Some(expected) = step.get("views") {
            compare(&views(&home, command.made_at.date_naive()), expected, &place);
        }
    }
    compare(&views(&home, today), &case["views"], &format!("case {number}, at the end"));
}

fn views(home: &Household, today: Date) -> Value {
    let products = home.list_products();
    let ids = products.parents.iter().map(|shelf| shelf.parent.id);
    let parents: Map<_, _> =
        ids.map(|id| (id.to_string(), json!(home.parent_detail(id).unwrap()))).collect();
    let search: Map<_, _> = ["", "mutti", " STRASS ", "ap"]
        .into_iter()
        .map(|query| {
            let found = home.search_parents(query);
            (query.into(), found.iter().map(|parent| json!(parent.id)).collect())
        })
        .collect();
    let suggested: Map<_, _> = home
        .records
        .values()
        .filter(|record| record.info.is_some())
        .map(|record| {
            // Only shown for a barcode that no product has.
            let taken = home.owner(&record.code).is_some();
            let suggested = home.look_up(&record.code).unwrap().suggested_parent;
            let suggested = if taken { json!("taken") } else { json!(suggested.map(|s| s.id)) };
            (record.code.clone(), suggested)
        })
        .collect();
    json!({
        "stock": home.stock(today),
        "products": products,
        "parents": parents,
        "history": home.history(None, 1000).unwrap(),
        "page": home.history(None, 5).unwrap(),
        "inbox": home.list_inbox(),
        "search": search,
        "suggested": suggested,
    })
}

/// What the Python code did not have yet. It never happens there.
const NEWER: [&str; 5] = ["amount", "asks_for_amount", "left", "measured", "started"];

/// Numbers are the same if their values are.
fn compare(found: &Value, expected: &Value, place: &str) {
    match (found, expected) {
        (Value::Object(found), Value::Object(expected)) => {
            let is_newer = |name: &str| NEWER.contains(&name) && !expected.contains_key(name);
            for (_, value) in found.iter().filter(|(name, _)| is_newer(name)) {
                assert!([json!(null), json!(false), json!(0)].contains(value), "{place}");
            }
            let names = found.keys().filter(|name| !is_newer(name));
            assert!(names.eq(expected.keys()), "{place}");
            for (name, value) in expected {
                compare(&found[name], value, &format!("{place}.{name}"));
            }
        }
        (Value::Array(found), Value::Array(expected)) => {
            assert_eq!(found.len(), expected.len(), "{place}: {found:?} {expected:?}");
            for (index, value) in expected.iter().enumerate() {
                compare(&found[index], value, &format!("{place}[{index}]"));
            }
        }
        (Value::Number(found), Value::Number(expected)) => {
            let (found, expected) = (found.as_f64().unwrap(), expected.as_f64().unwrap());
            let is_same = (found - expected).abs() <= expected.abs() * 1e-12;
            assert!(is_same, "{place}: {found} instead of {expected}");
        }
        (Value::String(found), _) if found == "taken" => {}
        _ => assert_eq!(found, expected, "{place}"),
    }
}
