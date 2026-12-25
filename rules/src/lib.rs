//! What a change of the household does, and what follows from its rows: for the server and the
//! apps. It has no database, no network and no clock. See `README.md`.

pub mod apply;
pub mod barcodes;
pub mod command;
pub mod connect;
pub mod dates;
mod drawings;
pub mod household;
mod items;
pub mod looks;
pub mod merge;
pub mod names;
pub mod openfoodfacts;
pub mod refusal;
pub mod rows;
pub mod transfer;
pub mod views;
