//! Converting records of Open Food Facts. They are typed in by volunteers, so any field can hold
//! anything.

use std::fmt;

use serde::de::{Deserialize, Deserializer, IgnoredAny, MapAccess, Visitor};
use serde_json::{Map, Value as Json};

use crate::product::{Packaging, Product, is_language, language};

/// What Open Food Facts says about a barcode
pub struct Record {
    pub product: Product,
    /// In seconds since 1970
    pub modified: i64,
    /// Where it is sold, such as `en:germany`
    pub countries: Vec<String>,
    /// Open Food Facts also has records of soap and pet food.
    pub is_food: bool,
}

/// Besides `product_name_…`
const USED: [&str; 14] = [
    "brands",
    "categories_tags",
    "code",
    "countries_tags",
    "images",
    "lang",
    "last_modified_t",
    "packaging_tags",
    "packagings",
    "product_name",
    "product_quantity",
    "product_quantity_unit",
    "product_type",
    "quantity",
];

/// Only the fields that are used. The others take most of the space, and are never in memory.
struct Fields(Map<String, Json>);

impl<'de> Deserialize<'de> for Fields {
    fn deserialize<D: Deserializer<'de>>(from: D) -> Result<Self, D::Error> {
        struct Used;

        impl<'de> Visitor<'de> for Used {
            type Value = Fields;

            fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str("a product")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut fields: A) -> Result<Fields, A::Error> {
                let mut used = Map::new();
                while let Some(name) = fields.next_key::<String>()? {
                    if language(&name).is_some() || USED.contains(&name.as_str()) {
                        used.insert(name, fields.next_value()?);
                    } else {
                        fields.next_value::<IgnoredAny>()?;
                    }
                }
                Ok(Fields(used))
            }
        }

        from.deserialize_map(Used)
    }
}

/// One line of the export or of the daily changes. `None` for what cannot be scanned.
pub fn from_json(line: &[u8]) -> Option<Record> {
    let fields = serde_json::from_slice(line)
        .or_else(|_| serde_json::from_slice(&without_half_characters(line)));
    let Fields(fields) = fields.ok()?;
    let get = |name: &str| fields.get(name).unwrap_or(&Json::Null);
    let code = get("code").as_str()?;
    let lang = get("lang").as_str().filter(|lang| is_language(lang));
    let mut product = Product {
        code: normalise(code)?,
        lang: lang.map(str::to_owned),
        product_name: text(get("product_name")),
        brands: text(get("brands")),
        quantity: text(get("quantity")),
        product_quantity: number(get("product_quantity")),
        product_quantity_unit: text(get("product_quantity_unit")),
        categories_tags: tags(get("categories_tags")),
        packaging_tags: tags(get("packaging_tags")),
        packagings: packagings(get("packagings")),
        front: front(get("images"), lang.unwrap_or_default()),
        ..Product::default()
    };
    for (field, value) in &fields {
        let Some((language, name)) = language(field).zip(text(value)) else { continue };
        if product.product_name.is_none() && Some(language) == lang {
            product.product_name = Some(name);
        } else {
            product.others.insert(field.clone(), Json::String(name));
        }
    }
    // Most names are only there in the main language, and then twice.
    let main = product.product_name.clone().map(Json::String);
    product.others.retain(|_, name| Some(&*name) != main.as_ref());
    if product.product_quantity.is_some() && product.product_quantity_unit.is_none() {
        product.product_quantity_unit =
            product.quantity.as_deref().and_then(guess_unit).map(str::to_owned);
    }
    Some(Record {
        product,
        modified: number(get("last_modified_t")).unwrap_or(0.0) as i64,
        countries: tags(get("countries_tags")),
        is_food: matches!(get("product_type"), Json::Null) || get("product_type") == "food",
    })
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

/// Without space around it. `None` if there is nothing else.
fn text(value: &Json) -> Option<String> {
    let is_space = |c: char| c.is_whitespace() || ('\x1c'..='\x1f').contains(&c);
    let text = value.as_str()?.trim_matches(is_space);
    (!text.is_empty()).then(|| text.to_owned())
}

fn number(value: &Json) -> Option<f64> {
    let number = match value {
        Json::Number(number) => number.as_f64(),
        Json::String(text) => text.trim().parse().ok(),
        _ => None,
    };
    number.filter(|number: &f64| number.is_finite() && number.abs() < 1e15)
}

/// The copy joins them with commas.
fn tags(value: &Json) -> Vec<String> {
    let tags = value.as_array().map(Vec::as_slice).unwrap_or_default();
    tags.iter().filter_map(text).filter(|tag| !tag.contains(',')).collect()
}

fn packagings(value: &Json) -> Vec<Packaging> {
    let parts = value.as_array().map(Vec::as_slice).unwrap_or_default();
    let part = |part: &Json| {
        Some(Packaging {
            shape: text(part.get("shape")?)?,
            material: part.get("material").and_then(text),
        })
    };
    parts.iter().filter_map(part).collect()
}

/// Only the API has the address of the picture. It consists of the barcode, the language and the
/// revision.
fn front(images: &Json, lang: &str) -> Option<String> {
    let fronts = images.get("selected")?.get("front")?.as_object()?;
    let language = if fronts.contains_key(lang) { lang } else { fronts.keys().min()? };
    let revision = match fronts.get(language)?.get("rev")? {
        Json::String(text) => text.trim().parse().ok()?,
        number => number.as_i64()?,
    };
    is_language(language).then(|| format!("{language}.{revision}"))
}

/// The same as `barcodes.py`, which has the explanation.
fn normalise(code: &str) -> Option<String> {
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
        12 => format!("0{code}"),
        14 => code.strip_prefix('0').unwrap_or(code).to_owned(),
        _ => code.to_owned(),
    })
}

/// Some records have the amount in g or ml, but do not say in which of them.
fn guess_unit(quantity: &str) -> Option<&'static str> {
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
        (true, false) => Some("g"),
        (false, true) => Some("ml"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
            ("32 oz", Some("g")),
            ("12 fl oz (355 ml)", Some("ml")),
            ("6 x 1,5 L", Some("ml")),
            ("1 l (900 g)", None),
            ("", None),
        ] {
            assert_eq!(guess_unit(quantity), expected, "{quantity}");
        }
    }

    #[test]
    fn numbers() {
        assert_eq!(number(&" 1.5 ".into()), Some(1.5));
        for text in ["", "x", "1e999", "nan", "1e15"] {
            assert_eq!(number(&text.into()), None, "{text}");
        }
        for text in ["999.1800000000001", "1.8333333333333302", "1362.7906976744187"] {
            assert_eq!(number(&serde_json::from_str(text).unwrap()), text.parse().ok(), "{text}");
        }
    }

    #[test]
    fn records_can_hold_anything() {
        let record = from_json(
            br#"{"code":"3017620422003","last_modified_t":"5","lang":"fr","product_name":"",
            "product_name_fr":" P\u00e2te \\ \ud83c\udf6b \ud800","product_name_de":"Creme",
            "product_name_en":"  ","product_name_en_imported":"x","brands":7,
            "categories_tags":["en:a","b,c",5,"en:d\n\u001f"],"countries_tags":["en:germany"],
            "quantity":"400 g","product_quantity":"400",
            "packagings":[{"shape":"en:jar","material":"en:glass","recycling":"x"},"?",{"material":"x"}],
            "images":{"selected":{"front":{"de":{"rev":1},"fr":{"rev":"7"}}}},
            "unused":[[[]],{"\ud800":1}]}"#,
        )
        .unwrap();
        assert_eq!((record.modified, record.is_food), (5, true));
        assert_eq!(record.countries, ["en:germany"]);
        let expected = [
            r#"{"code":"3017620422003","lang":"fr","product_name":"Pâte \\ 🍫 ?""#,
            r#""quantity":"400 g","product_quantity":400,"product_quantity_unit":"g""#,
            r#""categories_tags":["en:a","en:d"]"#,
            r#""packagings":[{"shape":"en:jar","material":"en:glass"}]"#,
            r#""front":"fr.7","product_name_de":"Creme"}"#,
        ];
        assert_eq!(record.product.write(), expected.join(","));
        for line in ["", "[]", "{", r#"{"code":5}"#] {
            assert!(from_json(line.as_bytes()).is_none(), "{line}");
        }
        let odd = br#"{"code":"3017620422003","images":[],"packagings":{},"lang":[]}"#;
        assert_eq!(from_json(odd).unwrap().product.write(), r#"{"code":"3017620422003"}"#);
        let soap = br#"{"code":"3017620422003","product_type":"beauty"}"#;
        assert!(!from_json(soap).unwrap().is_food);
    }

    #[test]
    fn a_name_is_there_once() {
        let line = br#"{"code":"96385074","lang":"de","product_name":"Radler",
            "product_name_de":"Radler","product_name_en":"Shandy"}"#;
        let product = from_json(line).unwrap().product;
        assert_eq!(product.names().into_iter().collect::<Vec<_>>(), [("en", "Shandy")]);
    }
}
