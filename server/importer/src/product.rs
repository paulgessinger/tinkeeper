//! One product as the product files have it, see `api/products.md`.
//!
//! The values are those of Open Food Facts, under its names, so that they can be converted again.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize, Serializer};

/// Fields that are missing are left out.
#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Product {
    /// As `barcodes.py` writes it
    pub code: String,
    /// It is not in this file any more. Then there is nothing else.
    #[serde(skip_serializing_if = "is_false")]
    pub deleted: bool,
    /// The main language of the package
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lang: Option<String>,
    /// In that language
    #[serde(skip_serializing_if = "Option::is_none")]
    pub product_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub brands: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub quantity: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "short_number")]
    pub product_quantity: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub product_quantity_unit: Option<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub categories_tags: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub packaging_tags: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub packagings: Vec<Packaging>,
    /// Language and revision of the front picture, `de.7`. Its address follows from that.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub front: Option<String>,
    /// Among them the names in other languages, `product_name_de`. When reading, also whatever a
    /// newer version of the file has.
    #[serde(flatten)]
    pub others: BTreeMap<String, serde_json::Value>,
}

/// Only what the shape is guessed from
#[derive(Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Packaging {
    pub shape: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub material: Option<String>,
}

fn is_false(value: &bool) -> bool {
    !value
}

/// 400, not 400.0
fn short_number<S: Serializer>(value: &Option<f64>, to: S) -> Result<S::Ok, S::Error> {
    match value {
        Some(value) if value.fract() == 0.0 && value.abs() < 1e15 => {
            to.serialize_i64(*value as i64)
        }
        Some(value) => to.serialize_f64(*value),
        None => to.serialize_none(),
    }
}

const NAME: &str = "product_name_";

/// The language, if this is the name of a product in another one. Open Food Facts has more fields
/// that start like that.
pub fn language(field: &str) -> Option<&str> {
    field.strip_prefix(NAME).filter(|language| is_language(language))
}

pub fn is_language(text: &str) -> bool {
    matches!(text.len(), 2 | 3) && text.bytes().all(|c| c.is_ascii_lowercase())
}

impl Product {
    /// Names in other languages, by language
    pub fn names(&self) -> BTreeMap<&str, &str> {
        self.others
            .iter()
            .filter_map(|(field, name)| Some((language(field)?, name.as_str()?)))
            .collect()
    }

    /// One line of a file, without the line break
    pub fn write(&self) -> String {
        serde_json::to_string(self).expect("a product can always be written")
    }

    pub fn deleted(code: &str) -> Self {
        Product { code: code.to_owned(), deleted: true, ..Product::default() }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines() {
        let line = r#"{"code":"96385074","lang":"de","product_name":"Käse","product_quantity":0.5,"product_name_fr":"Fromage"}"#;
        let product: Product = serde_json::from_str(line).unwrap();
        assert_eq!(product.names(), BTreeMap::from([("fr", "Fromage")]));
        assert_eq!(product.write(), line);
        assert_eq!(Product::deleted("96385074").write(), r#"{"code":"96385074","deleted":true}"#);
        let whole = Product { product_quantity: Some(400.0), ..Product::default() };
        assert_eq!(whole.write(), r#"{"code":"","product_quantity":400}"#);
        // Of a newer version
        let newer: Product = serde_json::from_str(r#"{"code":"1","new":[1]}"#).unwrap();
        assert_eq!(newer.names().len(), 0);
    }
}
