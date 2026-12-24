use std::fmt;

use serde::{Deserialize, Serialize};

/// What an app can react to. The same codes as in the API.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Code {
    InvalidRequest,
    InvalidBarcode,
    NotFound,
    IdReused,
    NotEnoughStock,
    StillInStock,
    ProductsChanged,
    AlreadyUndone,
    CannotUndo,
    NameTaken,
    BarcodeTaken,
    AlreadyResolved,
    /// New: the API could not delete locations before.
    LocationInUse,
}

/// Why a command cannot be done. The message is for people and may change.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Refusal {
    pub code: Code,
    pub message: String,
}

impl Refusal {
    pub fn new(code: Code, message: impl Into<String>) -> Self {
        Self { code, message: message.into() }
    }

    pub(crate) fn invalid(message: impl Into<String>) -> Self {
        Self::new(Code::InvalidRequest, message)
    }

    pub(crate) fn not_found(what: &str) -> Self {
        Self::new(Code::NotFound, format!("This {what} does not exist"))
    }
}

impl fmt::Display for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for Refusal {}
