//! Files as chunk lists. A file is stored as a manifest -- total length plus the
//! ordered addresses of its content-defined chunks -- which is itself a
//! content-addressed object, so its address is the file's id. Byte-identical
//! files share a manifest; a partial edit yields a new manifest that still points
//! at every unchanged chunk. No single object is ever large.

use std::io::Read;

use crate::chunking::Chunker;
use crate::{Cas, Hash};

const MAGIC: &[u8; 4] = b"PXB1";

fn encode_manifest(total_len: u64, chunks: &[Hash]) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + 8 + 4 + chunks.len() * 32);
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&total_len.to_le_bytes());
    out.extend_from_slice(&(chunks.len() as u32).to_le_bytes());
    for chunk in chunks {
        out.extend_from_slice(chunk);
    }
    out
}

fn decode_manifest(bytes: &[u8]) -> std::io::Result<(u64, Vec<Hash>)> {
    let bad = |msg: &str| std::io::Error::new(std::io::ErrorKind::InvalidData, msg.to_string());
    if bytes.len() < 16 || &bytes[0..4] != MAGIC {
        return Err(bad("not a Proxis blob manifest"));
    }
    let total_len = u64::from_le_bytes(bytes[4..12].try_into().unwrap());
    let count = u32::from_le_bytes(bytes[12..16].try_into().unwrap()) as usize;
    let expected = 16 + count * 32;
    if bytes.len() != expected {
        return Err(bad("truncated blob manifest"));
    }
    let mut chunks = Vec::with_capacity(count);
    for i in 0..count {
        let start = 16 + i * 32;
        let mut hash = [0u8; 32];
        hash.copy_from_slice(&bytes[start..start + 32]);
        chunks.push(hash);
    }
    Ok((total_len, chunks))
}

/// Chunk `reader` into `cas` and return `(file_id, total_len)`. The `file_id` is
/// the address of the stored manifest.
pub fn write<R: Read>(cas: &Cas, reader: R) -> std::io::Result<(Hash, u64)> {
    let mut total = 0u64;
    let mut chunks: Vec<Hash> = Vec::new();
    for chunk in Chunker::new(reader) {
        let chunk = chunk?;
        total += chunk.len() as u64;
        chunks.push(cas.put(&chunk)?);
    }
    let manifest = encode_manifest(total, &chunks);
    let file_id = cas.put(&manifest)?;
    Ok((file_id, total))
}

/// Reassemble a file from its manifest id, verifying every chunk against its
/// address so corruption is detected rather than returned.
pub fn read(cas: &Cas, file_id: &Hash) -> std::io::Result<Vec<u8>> {
    let manifest = cas.get_verified(file_id)?;
    let (total_len, chunks) = decode_manifest(&manifest)?;
    let mut out = Vec::with_capacity(total_len as usize);
    for chunk in &chunks {
        out.extend_from_slice(&cas.get_verified(chunk)?);
    }
    if out.len() as u64 != total_len {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "integrity check failed: reassembled length does not match the manifest",
        ));
    }
    Ok(out)
}

/// Finalize a file whose chunks were already streamed into `cas`: encode the
/// manifest, store it, and return its address (the file id). Used by callers
/// that chunk incrementally from an async reader.
pub fn finish(cas: &Cas, total_len: u64, chunks: &[Hash]) -> std::io::Result<Hash> {
    let manifest = encode_manifest(total_len, chunks);
    cas.put(&manifest)
}

/// The chunk addresses a file references, for reachability during GC.
pub fn chunk_ids(cas: &Cas, file_id: &Hash) -> std::io::Result<Vec<Hash>> {
    let manifest = cas.get(file_id)?;
    let (_total, chunks) = decode_manifest(&manifest)?;
    Ok(chunks)
}

/// A file's total length, read from its manifest without fetching any chunk.
pub fn size(cas: &Cas, file_id: &Hash) -> std::io::Result<u64> {
    let manifest = cas.get(file_id)?;
    let (total_len, _chunks) = decode_manifest(&manifest)?;
    Ok(total_len)
}
