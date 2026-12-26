//! Shared test cases in `api/cases/`, run by Rust (`rules`), Python (`server`), and Swift (`ios`);
//! Android is not wired up yet while on hold.

use std::fs;
use std::path::Path;

use chrono::NaiveDate;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Deserializer};
use tinkeeper_rules::barcodes::{is_shop_internal, normalise, read_typed};
use tinkeeper_rules::dates::{find, find_passed, typed};
use tinkeeper_rules::looks::fits;
use tinkeeper_rules::refusal::Code;
use tinkeeper_rules::rows::Look;

fn load<T: DeserializeOwned>(name: &str) -> T {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../api/cases").join(name);
    let text = fs::read_to_string(&path).unwrap_or_else(|error| panic!("{path:?}: {error}"));
    serde_json::from_str(&text).unwrap_or_else(|error| panic!("{path:?}: {error}"))
}

/// Requires an `Option<T>` field to be present in JSON (as a value or `null`), rather than
/// silently defaulting to `None` when omitted.
fn required<'de, D: Deserializer<'de>, T: Deserialize<'de>>(
    deserializer: D,
) -> Result<T, D::Error> {
    T::deserialize(deserializer)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct BarcodesCases {
    normalise: Vec<TextCase>,
    typed: Vec<TextCase>,
    shop_internal: Vec<ShopInternalCase>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TextCase {
    input: String,
    #[serde(deserialize_with = "required")]
    expected: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ShopInternalCase {
    code: String,
    expected: bool,
}

#[test]
fn barcodes() {
    let cases: BarcodesCases = load("barcodes.json");
    assert!(!cases.normalise.is_empty());
    assert!(!cases.typed.is_empty());
    assert!(!cases.shop_internal.is_empty());
    for case in cases.normalise {
        let input = &case.input;
        match case.expected {
            Some(expected) => assert_eq!(normalise(input).unwrap(), expected, "{input}"),
            None => assert_eq!(normalise(input).unwrap_err().code, Code::InvalidBarcode, "{input}"),
        }
    }
    for case in cases.typed {
        let input = &case.input;
        match case.expected {
            Some(expected) => assert_eq!(read_typed(input).unwrap(), expected, "{input}"),
            None => {
                assert_eq!(read_typed(input).unwrap_err().code, Code::InvalidBarcode, "{input}");
            }
        }
    }
    for case in cases.shop_internal {
        assert_eq!(is_shop_internal(&case.code), case.expected, "{}", case.code);
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DatesCases {
    today: NaiveDate,
    find: Vec<DateLinesCase>,
    passed: Vec<DateLinesCase>,
    typed: Vec<DateTextCase>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DateLinesCase {
    lines: Vec<String>,
    #[serde(deserialize_with = "required")]
    expected: Option<NaiveDate>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DateTextCase {
    input: String,
    #[serde(deserialize_with = "required")]
    expected: Option<NaiveDate>,
}

#[test]
fn dates() {
    let cases: DatesCases = load("dates.json");
    assert!(!cases.find.is_empty());
    assert!(!cases.passed.is_empty());
    assert!(!cases.typed.is_empty());
    for case in cases.find {
        assert_eq!(find(&case.lines, cases.today), case.expected, "{:?}", case.lines);
    }
    for case in cases.passed {
        assert_eq!(find_passed(&case.lines, cases.today), case.expected, "{:?}", case.lines);
    }
    for case in cases.typed {
        assert_eq!(typed(&case.input, cases.today), case.expected, "{}", case.input);
    }
}

#[derive(Deserialize)]
struct DrawingsCases {
    fits: Vec<FitsCase>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FitsCase {
    #[serde(deserialize_with = "required")]
    shape: Option<String>,
    look: Look,
    expected: bool,
}

#[test]
fn drawings_fits() {
    let cases: DrawingsCases = load("drawings.json");
    assert!(!cases.fits.is_empty());
    for case in cases.fits {
        let got = fits(&case.look, case.shape.as_deref());
        assert_eq!(got, case.expected, "{:?} {:?}", case.shape, case.look);
    }
}
