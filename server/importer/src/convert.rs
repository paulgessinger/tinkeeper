//! Converting records. They are typed in by volunteers, so any field can hold anything.

use std::fmt;

use serde::de::{Deserialize, Deserializer, IgnoredAny, MapAccess, Visitor};
use serde_json::{Map, Value as Json};

use crate::Res;
use crate::copy::COLUMNS;

pub enum Value {
    Null,
    Integer(i64),
    Real(f64),
    Text(Box<str>),
}

/// In the order of `COLUMNS`.
pub type Row = [Value; COLUMNS.len()];

/// What Open Food Facts calls the last columns, from `NUTRITION_START` on.
const NUTRITION: [&str; 8] =
    ["energy", "fat", "saturated-fat", "carbohydrates", "sugars", "fiber", "proteins", "salt"];
const NUTRITION_START: usize = COLUMNS.len() - NUTRITION.len();

const fn column(name: &str) -> usize {
    let mut i = 0;
    while i < COLUMNS.len() {
        if is_equal(COLUMNS[i].0.as_bytes(), name.as_bytes()) {
            return i;
        }
        i += 1;
    }
    panic!("There is no such column");
}

const fn is_equal(a: &[u8], b: &[u8]) -> bool {
    let mut i = 0;
    while i < a.len() && i < b.len() && a[i] == b[i] {
        i += 1;
    }
    i == a.len() && i == b.len()
}

const CODE: usize = column("code");
const MODIFIED: usize = column("modified");
const NAME: usize = column("name");
const QUANTITY: usize = column("quantity");
const AMOUNT: usize = column("amount");
const UNIT: usize = column("unit");
const PACKAGINGS: usize = column("packagings");
const PICTURE: usize = column("picture");
const NOVA: usize = column("nova");

// The export.

const CSV_TEXTS: [(usize, &str); 13] = [
    (column("name_en"), "product_name"),
    (column("brands"), "brands"),
    (QUANTITY, "quantity"),
    (column("categories"), "categories_tags"),
    (column("packaging"), "packaging_tags"),
    (PICTURE, "image_small_url"),
    (column("ingredients"), "ingredients_text"),
    (column("allergens"), "allergens"),
    (column("traces"), "traces_tags"),
    (column("additives"), "additives_tags"),
    (column("labels"), "labels_tags"),
    (column("serving_size"), "serving_size"),
    (column("nutriscore"), "nutriscore_grade"),
];

/// Where the export has what.
pub struct Header {
    count: usize,
    code: usize,
    modified: usize,
    amount: Option<usize>,
    nova: Option<usize>,
    texts: Vec<(usize, usize)>,
    nutrition: [Option<usize>; NUTRITION.len()],
}

impl Header {
    pub fn new(line: &[u8]) -> Res<Self> {
        let line = String::from_utf8_lossy(line);
        let names: Vec<&str> = line.split('\t').collect();
        let find = |name: &str| names.iter().rposition(|other| *other == name);
        let need = |name: &str| find(name).ok_or(format!("The export has no column {name}."));
        need("product_name")?;
        Ok(Header {
            count: names.len(),
            code: need("code")?,
            modified: need("last_modified_t")?,
            amount: find("product_quantity"),
            nova: find("nova_group"),
            texts: CSV_TEXTS.iter().filter_map(|(to, name)| Some((*to, find(name)?))).collect(),
            nutrition: NUTRITION.map(|name| find(&format!("{name}_100g"))),
        })
    }
}

pub fn from_csv(header: &Header, line: &[u8]) -> Option<Row> {
    let unquoted;
    let mut fields: Vec<&[u8]> = Vec::with_capacity(header.count);
    if memchr::memchr(b'"', line).is_some() {
        unquoted = unquote(line);
        fields.extend(unquoted.iter().map(Vec::as_slice));
    } else {
        let mut start = 0;
        for tab in memchr::memchr_iter(b'\t', line) {
            fields.push(&line[start..tab]);
            start = tab + 1;
        }
        fields.push(&line[start..]);
    }
    if fields.len() != header.count {
        return None;
    }
    let number = |i: usize| str::from_utf8(fields[i]).ok().and_then(parse_number);
    let mut row = new_row(str::from_utf8(fields[header.code]).ok()?)?;
    row[MODIFIED] = Value::Integer(number(header.modified).unwrap_or(0.0) as i64);
    for (to, from) in &header.texts {
        row[*to] = text(&String::from_utf8_lossy(fields[*from]));
    }
    row[AMOUNT] = real(header.amount.and_then(number));
    row[UNIT] = guess_unit(&row[QUANTITY]);
    row[NOVA] = nova(header.nova.and_then(number));
    for (to, from) in (NUTRITION_START..).zip(header.nutrition) {
        row[to] = real(from.and_then(number));
    }
    Some(row)
}

/// Values never contain line breaks, so a wrong quotation mark only spoils one line.
fn unquote(line: &[u8]) -> Vec<Vec<u8>> {
    enum At {
        Start,
        Plain,
        Quoted,
        Quote,
    }
    let (mut fields, mut field) = (Vec::new(), Vec::new());
    let mut at = At::Start;
    for &c in line {
        at = match (at, c) {
            (At::Start, b'"') => At::Quoted,
            (At::Quoted, b'"') => At::Quote,
            (At::Quoted, _) | (At::Quote, b'"') => {
                field.push(c);
                At::Quoted
            }
            (_, b'\t') => {
                fields.push(std::mem::take(&mut field));
                At::Start
            }
            _ => {
                field.push(c);
                At::Plain
            }
        };
    }
    fields.push(field);
    fields
}

// The daily changes.

const JSON_TEXTS: [(usize, &str); 7] = [
    (column("name_en"), "product_name_en"),
    (column("brands"), "brands"),
    (QUANTITY, "quantity"),
    (UNIT, "product_quantity_unit"),
    (column("ingredients"), "ingredients_text"),
    (column("serving_size"), "serving_size"),
    (column("nutriscore"), "nutriscore_grade"),
];
const JSON_TAGS: [(usize, &str); 6] = [
    (column("categories"), "categories_tags"),
    (column("packaging"), "packaging_tags"),
    (column("allergens"), "allergens_tags"),
    (column("traces"), "traces_tags"),
    (column("additives"), "additives_tags"),
    (column("labels"), "labels_tags"),
];
const JSON_OTHERS: [&str; 10] = [
    "code",
    "images",
    "lang",
    "last_modified_t",
    "nova_group",
    "nutrition",
    "packagings",
    "product_name",
    "product_quantity",
    "product_type",
];

/// Only the fields that are used. The others take most of the space, and are never in memory.
struct Record(Map<String, Json>);

impl<'de> Deserialize<'de> for Record {
    fn deserialize<D: Deserializer<'de>>(from: D) -> Result<Self, D::Error> {
        struct Fields;

        impl<'de> Visitor<'de> for Fields {
            type Value = Record;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a product")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut fields: A) -> Result<Record, A::Error> {
                let mut record = Map::new();
                while let Some(name) = fields.next_key::<String>()? {
                    let is_used = name.starts_with("product_name_")
                        || JSON_OTHERS.contains(&name.as_str())
                        || JSON_TEXTS.iter().chain(&JSON_TAGS).any(|(_, used)| *used == name);
                    if is_used {
                        record.insert(name, fields.next_value()?);
                    } else {
                        fields.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(Record(record))
            }
        }

        from.deserialize_map(Fields)
    }
}

pub fn from_json(line: &[u8]) -> Option<Row> {
    let record = serde_json::from_slice(line)
        .or_else(|_| serde_json::from_slice(&without_half_characters(line)));
    let Record(record) = record.ok()?;
    let get = |name: &str| record.get(name).unwrap_or(&Json::Null);
    if !matches!(get("product_type"), Json::Null) && get("product_type") != "food" {
        return None;
    }
    let code = get("code").as_str()?;
    let lang = get("lang").as_str().unwrap_or_default();
    let mut row = new_row(code)?;
    row[MODIFIED] = Value::Integer(json_number(get("last_modified_t")).unwrap_or(0.0) as i64);
    row[NAME] = match json_text(get("product_name")) {
        Value::Null => json_text(get(&format!("product_name_{lang}"))),
        name => name,
    };
    for (to, from) in JSON_TEXTS {
        row[to] = json_text(get(from));
    }
    for (to, from) in JSON_TAGS {
        row[to] = joined(get(from));
    }
    row[AMOUNT] = real(json_number(get("product_quantity")));
    if matches!(row[UNIT], Value::Null) {
        row[UNIT] = guess_unit(&row[QUANTITY]);
    }
    row[PACKAGINGS] = packagings(get("packagings"));
    row[PICTURE] = picture(code, get("images"), lang).map_or(Value::Null, |url| text(&url));
    row[NOVA] = nova(json_number(get("nova_group")));
    for (to, value) in (NUTRITION_START..).zip(nutrition(get("nutrition")).unwrap_or_default()) {
        row[to] = real(value);
    }
    Some(row)
}

/// JSON can hold halves of characters (`\ud800`), which cannot be stored.
fn without_half_characters(line: &[u8]) -> Vec<u8> {
    let unit = |at: usize| {
        let escape = line.get(at..at + 6)?.strip_prefix(b"\\u")?;
        u16::from_str_radix(str::from_utf8(escape).ok()?, 16).ok()
    };
    let mut result = Vec::with_capacity(line.len());
    let mut at = 0;
    while at < line.len() {
        let length = match unit(at) {
            Some(0xD800..=0xDBFF) if matches!(unit(at + 6), Some(0xDC00..=0xDFFF)) => 12,
            Some(0xD800..=0xDFFF) => {
                result.push(b'?');
                at += 6;
                continue;
            }
            _ if line[at] == b'\\' => 2,
            _ => 1,
        };
        let end = line.len().min(at + length);
        result.extend_from_slice(&line[at..end]);
        at = end;
    }
    result
}

fn json_text(value: &Json) -> Value {
    value.as_str().map_or(Value::Null, text)
}

fn json_number(value: &Json) -> Option<f64> {
    match value {
        Json::Number(number) => number.as_f64().filter(is_sensible),
        Json::String(text) => parse_number(text),
        _ => None,
    }
}

fn joined(tags: &Json) -> Value {
    let tags = tags.as_array().map(Vec::as_slice).unwrap_or_default();
    let tags: Vec<_> =
        tags.iter().filter_map(Json::as_str).filter(|tag| !tag.contains(',')).collect();
    text(&tags.join(","))
}

/// Only what the shape is guessed from, as JSON.
fn packagings(value: &Json) -> Value {
    let parts = value.as_array().map(Vec::as_slice).unwrap_or_default();
    let parts: Vec<Json> = parts
        .iter()
        .filter_map(|part| {
            let mut texts = Map::new();
            for key in ["shape", "material"] {
                if let Value::Text(text) = json_text(part.get(key).unwrap_or(&Json::Null)) {
                    texts.insert(key.to_owned(), Json::String(text.into()));
                }
            }
            texts.contains_key("shape").then_some(Json::Object(texts))
        })
        .collect();
    if parts.is_empty() { Value::Null } else { Value::Text(Json::Array(parts).to_string().into()) }
}

/// The address of the small front picture, which the changes do not contain.
fn picture(code: &str, images: &Json, lang: &str) -> Option<String> {
    let fronts = images.get("selected")?.get("front")?.as_object()?;
    let language = if fronts.contains_key(lang) { lang } else { fronts.keys().min()? };
    let revision = match fronts.get(language)?.get("rev")? {
        Json::String(text) => text.trim().parse().ok()?,
        number => number.as_i64()?,
    };
    let is_language =
        matches!(language.len(), 2 | 3) && language.bytes().all(|c| c.is_ascii_lowercase());
    if !is_language {
        return None;
    }
    let code = format!("{code:0>13}");
    let folder = [&code[..3], &code[3..6], &code[6..9], &code[9..]].join("/");
    let name = format!("front_{language}.{revision}.200.jpg");
    Some(format!("https://images.openfoodfacts.org/images/products/{folder}/{name}"))
}

fn nutrition(value: &Json) -> Option<[Option<f64>; NUTRITION.len()]> {
    let found = value.get("aggregated_set")?;
    if !matches!(found.get("per")?.as_str()?, "100g" | "100ml") {
        return None;
    }
    let nutrients = found.get("nutrients")?;
    Some(NUTRITION.map(|name| json_number(nutrients.get(name)?.get("value")?)))
}

// Both.

/// `None` for what cannot be scanned.
fn new_row(code: &str) -> Option<Row> {
    let mut row = [const { Value::Null }; COLUMNS.len()];
    row[CODE] = Value::Text(normalise(code)?);
    Some(row)
}

/// The same as `barcodes.py`, which has the explanation.
fn normalise(code: &str) -> Option<Box<str>> {
    if !matches!(code.len(), 8 | 12..=14) || !code.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let digits = code.bytes().rev().map(|c| u32::from(c - b'0'));
    let sum: u32 =
        digits.zip([1, 3].into_iter().cycle()).map(|(digit, weight)| digit * weight).sum();
    if !sum.is_multiple_of(10) {
        return None;
    }
    Some(match code.len() {
        12 => format!("0{code}").into(),
        14 => code.strip_prefix('0').unwrap_or(code).into(),
        _ => code.into(),
    })
}

fn text(value: &str) -> Value {
    let is_space = |c: char| c.is_whitespace() || ('\x1c'..='\x1f').contains(&c);
    match value.trim_matches(is_space) {
        "" => Value::Null,
        text => Value::Text(text.into()),
    }
}

fn real(value: Option<f64>) -> Value {
    value.map_or(Value::Null, Value::Real)
}

fn nova(value: Option<f64>) -> Value {
    match value.unwrap_or(0.0) as i64 {
        0 => Value::Null,
        group => Value::Integer(group),
    }
}

fn parse_number(text: &str) -> Option<f64> {
    text.trim().parse().ok().filter(is_sensible)
}

fn is_sensible(number: &f64) -> bool {
    number.is_finite() && number.abs() < 1e15
}

/// The export has the amount in g or ml, but does not say in which of them.
fn guess_unit(quantity: &Value) -> Value {
    let Value::Text(quantity) = quantity else {
        return Value::Null;
    };
    let text = quantity.to_lowercase().replace("fl oz", "ml").replace("fl. oz", "ml");
    let (mut is_weight, mut is_volume) = (false, false);
    for word in text.split(|c: char| !c.is_ascii_lowercase()) {
        match word {
            "g" | "gr" | "gram" | "grams" | "gramm" | "gramme" | "grammes" | "kg" | "oz" | "lb" => {
                is_weight = true;
            }
            "ml" | "cl" | "dl" | "l" | "liter" | "litre" | "litres" => is_volume = true,
            _ => {}
        }
    }
    match (is_weight, is_volume) {
        (true, false) => Value::Text("g".into()),
        (false, true) => Value::Text("ml".into()),
        _ => Value::Null,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn get<'a>(row: &'a Row, name: &str) -> &'a str {
        match &row[column(name)] {
            Value::Text(text) => text,
            _ => "",
        }
    }

    #[test]
    fn barcodes() {
        for (code, expected) in [
            ("3017620422003", Some("3017620422003")),
            ("03017620422003", Some("3017620422003")),
            ("036000291452", Some("0036000291452")),
            ("96385074", Some("96385074")),
            ("3017620422004", None),
            ("301762042200", None),
            (" 3017620422003", None),
            ("", None),
        ] {
            assert_eq!(normalise(code).as_deref(), expected, "{code}");
        }
    }

    #[test]
    fn units() {
        for (quantity, expected) in [
            ("32 oz", "g"),
            ("12 fl oz (355 ml)", "ml"),
            ("6 x 1,5 L", "ml"),
            ("1 l (900 g)", ""),
            ("", ""),
        ] {
            let Value::Text(unit) = guess_unit(&Value::Text(quantity.into())) else {
                assert_eq!(expected, "", "{quantity}");
                continue;
            };
            assert_eq!(&*unit, expected, "{quantity}");
        }
    }

    #[test]
    fn quotation_marks() {
        let fields = |line: &str| -> Vec<String> {
            let fields = unquote(line.as_bytes());
            fields.into_iter().map(|field| String::from_utf8(field).unwrap()).collect()
        };
        assert_eq!(fields("a\t\"The \"\"best\"\"\"\t"), ["a", "The \"best\"", ""]);
        assert_eq!(fields("5\" pizza\t\"x\" y\tz"), ["5\" pizza", "x y", "z"]);
        assert_eq!(fields("\"broken\tx"), ["broken\tx"]);
    }

    #[test]
    fn numbers() {
        assert_eq!(parse_number(" 1.5 "), Some(1.5));
        for text in ["", "x", "1e999", "nan", "1e15"] {
            assert_eq!(parse_number(text), None, "{text}");
        }
    }

    #[test]
    fn numbers_in_changes_are_exact() {
        for number in ["999.1800000000001", "1.8333333333333302", "1362.7906976744187"] {
            let json = serde_json::from_str(number).unwrap();
            assert_eq!(json_number(&json), number.parse().ok(), "{number}");
        }
    }

    #[test]
    fn changes_can_hold_anything() {
        let row = from_json(
            br#"{"code":"3017620422003","last_modified_t":"5","lang":"fr","product_name":"",
            "product_name_fr":" P\u00e2te \\ \ud83c\udf6b \ud800","brands":7,"categories_tags":["en:a","b,c",5,"en:d\n\u001f"],
            "packagings":[{"shape":"en:jar","material":"en:glass","recycling":"x"},"?",{"material":"x"}],
            "images":{"selected":{"front":{"de":{"rev":1},"fr":{"rev":"7"}}}},"unused":[[[]],{"\ud800":1}],
            "nutrition":{"aggregated_set":{"per":"100g","nutrients":{"fat":{"value":30.9},"salt":3}}}}"#,
        )
        .unwrap();
        assert_eq!(get(&row, "name"), "P\u{e2}te \\ \u{1f36b} ?");
        assert_eq!(get(&row, "brands"), "");
        assert_eq!(get(&row, "categories"), "en:a,en:d");
        assert_eq!(get(&row, "packagings"), r#"[{"material":"en:glass","shape":"en:jar"}]"#);
        assert_eq!(
            get(&row, "picture"),
            "https://images.openfoodfacts.org/images/products/301/762/042/2003/front_fr.7.200.jpg"
        );
        assert!(matches!(row[column("fat")], Value::Real(30.9)));
        assert!(matches!(row[column("salt")], Value::Null));
        assert!(matches!(row[MODIFIED], Value::Integer(5)));
        for line in
            ["", "[]", "{", r#"{"code":5}"#, r#"{"code":"3017620422003","product_type":"beauty"}"#]
        {
            assert!(from_json(line.as_bytes()).is_none(), "{line}");
        }
        let odd =
            br#"{"code":"3017620422003","images":[],"nutrition":3,"packagings":{},"lang":[]}"#;
        assert!(from_json(odd).is_some());
    }
}
