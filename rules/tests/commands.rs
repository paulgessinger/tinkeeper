//! The format of the commands. Phones can keep them for years, so the examples in `commands.json`
//! have to be understood forever: add new ones, but never change or remove any.

use std::collections::BTreeSet;

use serde_json::{Value, json};
use tinkeeper_rules::command::Command;

fn examples() -> Vec<Value> {
    serde_json::from_str(include_str!("commands.json")).unwrap()
}

/// Without null, which means the same as leaving it out.
fn without_null(value: &Value) -> Value {
    match value {
        Value::Object(fields) => {
            let set = fields.iter().filter(|(_, value)| !value.is_null());
            set.map(|(name, value)| (name.clone(), without_null(value))).collect()
        }
        other => other.clone(),
    }
}

/// A setting that an old command does not have is written as "no", which it meant before.
fn without_new_settings(mut written: Value, example: &Value) -> Value {
    if example["content"].get("asks_for_amount").is_none() {
        let content = written["content"].as_object_mut().unwrap();
        assert!([None, Some(json!(false))].contains(&content.remove("asks_for_amount")));
    }
    written
}

#[test]
fn understands_every_example() {
    for example in examples() {
        let command = Command::read(&example.to_string()).unwrap();
        let written: Value = serde_json::from_str(&command.write()).unwrap();
        assert_eq!(without_new_settings(without_null(&written), &example), example);
        assert_eq!(Command::read(&command.write()).unwrap(), command);
    }
}

/// The compiler does not say so if a new type has no example.
#[test]
fn has_an_example_of_every_type() {
    let error = read(&json!({"type": "?"})).unwrap_err();
    let (_, known) = error.split_once("expected one of ").unwrap();
    let known: BTreeSet<_> = known.split('`').skip(1).step_by(2).map(str::to_owned).collect();
    let shown = examples();
    let shown = shown.iter().map(|command| command["content"]["type"].as_str().unwrap().into());
    assert_eq!(shown.collect::<BTreeSet<String>>(), known);
}

fn read(content: &Value) -> Result<Command, String> {
    let id = "00000009-0000-4000-8000-000000000001";
    let command = json!({"id": id, "made_at": "2026-12-24T10:00:00Z", "content": content});
    Command::read(&command.to_string()).map_err(|error| error.0)
}

const ID: &str = "00000003-0000-4000-8000-000000000001";

#[test]
fn leaves_nothing_out_that_it_does_not_know() {
    let edit = |edits: Value| json!({"type": "edit_product", "product_id": ID, "edits": edits});
    let minimum = json!({"value": 1, "unit": "crates"});
    let lot = json!({"product_id": ID, "location_id": ID, "opened": true});
    let (known, crates) = (json!({"product_id": ID, "location_id": ID}), &minimum);
    for newer in [
        json!({"type": "freeze", "product_id": ID}),
        json!({"type": "undo", "event_id": ID, "partly": true}),
        json!({"type": "use", "lot": lot, "count": 1}),
        edit(json!({"origin": "Italy"})),
        edit(json!({"size": {"value": 1, "unit": "crates"}})),
        edit(json!({"size": {"value": 1, "unit": "items"}})),
        edit(json!({"shape": "amphora"})),
        json!({"type": "edit_parent", "parent_id": ID, "minimum": minimum}),
        json!({"type": "edit_product", "product_id": ID, "clear": ["origin"]}),
        json!({"type": "add", "product_id": ID, "location_id": ID, "count": 1, "left": crates}),
        json!({"type": "use", "lot": known, "count": 1, "amount": crates}),
        json!({"type": "set_left", "lot": known, "count": 1, "left": crates}),
    ] {
        assert!(read(&newer).is_err(), "{newer}");
    }
    let mut newer = examples().remove(0);
    newer["reason"] = json!("spoiled");
    assert!(Command::read(&newer.to_string()).is_err());
}

#[test]
fn null_is_the_same_as_leaving_it_out() {
    let edit = json!({"type": "edit_parent", "parent_id": ID, "minimum": null, "newer": null});
    let without = json!({"type": "edit_parent", "parent_id": ID});
    assert_eq!(read(&edit).unwrap(), read(&without).unwrap());
}

/// Unlike a shape, a drawing or colour that is not known is left out later, like one that does not
/// fit. It is not worth stopping all changes of a phone until the server was updated.
#[test]
fn reads_looks_that_it_does_not_know() {
    let look = json!({"drawing": "amphora", "palette": "clay"});
    let edit = json!({"type": "edit_product", "product_id": ID, "edits": {"look": look}});
    assert!(read(&edit).is_ok());
}
