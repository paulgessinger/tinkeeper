//! Reads expiry dates in the pictures of a camera, in the browser. See README.md.

pub mod detect;
pub mod model;
pub mod picture;
pub mod reader;
#[cfg(target_arch = "wasm32")]
mod wasm;
