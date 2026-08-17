//! Proxis content plane: content-addressed storage (`cas`), content-defined
//! chunking (`chunking`), files as chunk lists (`blob`), and refs (`refs`).
//! Nothing here knows about repositories or environments.

pub mod blob;
pub mod cas;
pub mod chunking;
pub mod refs;

/// A content address: the 32-byte BLAKE3 hash of an object's bytes.
pub type Hash = [u8; 32];

pub use cas::Cas;
pub use refs::{RefError, RefStore, RefVal};
