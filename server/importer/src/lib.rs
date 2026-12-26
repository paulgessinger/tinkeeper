//! What the program that fills the local copy of Open Food Facts and the one that makes the
//! product files have in common.

pub mod convert;
pub mod copy;
pub mod download;
pub mod downloads;
pub mod exports;
pub mod files;
mod names;
pub mod product;
pub mod registry;

use std::error::Error;
use std::time::{SystemTime, UNIX_EPOCH};

/// Errors are for administrators: the server page shows them.
pub type Res<T> = Result<T, Box<dyn Error + Send + Sync>>;

pub const DAY: i64 = 86400;
/// Where the product files are
pub const REGISTRY: &str = "https://ghcr.io/v2/paulgessinger/tinkeeper/products";

/// The name of the files of an area. Another number is for files that older versions of the server
/// and the app could not read.
pub fn tag(area: &str) -> String {
    format!("{area}-v1")
}

pub fn seconds(time: SystemTime) -> i64 {
    time.duration_since(UNIX_EPOCH).map_or(0, |time| time.as_secs() as i64)
}

pub fn seconds_now() -> i64 {
    seconds(SystemTime::now())
}
