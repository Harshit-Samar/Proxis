//! Content-addressed object store over a local directory. An object's key is the
//! BLAKE3 hash of its bytes, so writes are idempotent, atomic (temp + rename),
//! and dedup for free. Reimplement this type against a bucket to move to S3.

use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::SystemTime;

use crate::Hash;

static TMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// A local content-addressed store rooted at a directory.
#[derive(Debug, Clone)]
pub struct Cas {
    root: PathBuf,
}

impl Cas {
    /// Open (creating if needed) a store rooted at `root`.
    pub fn open(root: impl AsRef<Path>) -> std::io::Result<Self> {
        let root = root.as_ref().to_path_buf();
        fs::create_dir_all(root.join("tmp"))?;
        fs::create_dir_all(root.join("objects"))?;
        Ok(Self { root })
    }

    /// The address of some bytes: their BLAKE3-256 hash.
    pub fn hash(bytes: &[u8]) -> Hash {
        *blake3::hash(bytes).as_bytes()
    }

    fn object_path(&self, hash: &Hash) -> PathBuf {
        let hex = hex::encode(hash);
        self.root
            .join("objects")
            .join(&hex[0..2])
            .join(&hex[2..4])
            .join(hex)
    }

    /// Is this object already stored?
    pub fn has(&self, hash: &Hash) -> bool {
        self.object_path(hash).exists()
    }

    /// Store `bytes`, returning their address. A no-op if already present (dedup).
    pub fn put(&self, bytes: &[u8]) -> std::io::Result<Hash> {
        let hash = Self::hash(bytes);
        let dst = self.object_path(&hash);
        if dst.exists() {
            return Ok(hash);
        }
        if let Some(parent) = dst.parent() {
            fs::create_dir_all(parent)?;
        }
        let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let tmp = self
            .root
            .join("tmp")
            .join(format!("{}.{}.tmp", hex::encode(hash), seq));
        {
            let mut file = fs::File::create(&tmp)?;
            file.write_all(bytes)?;
            file.flush()?;
        }
        match fs::rename(&tmp, &dst) {
            Ok(()) => Ok(hash),
            // Another writer won the race; the content is identical by address.
            Err(_) if dst.exists() => {
                let _ = fs::remove_file(&tmp);
                Ok(hash)
            }
            Err(err) => {
                let _ = fs::remove_file(&tmp);
                Err(err)
            }
        }
    }

    /// Read an object by address.
    pub fn get(&self, hash: &Hash) -> std::io::Result<Vec<u8>> {
        fs::read(self.object_path(hash))
    }

    /// Read an object and verify its bytes match the requested address, so
    /// on-disk corruption is caught at the point of use rather than handed out.
    pub fn get_verified(&self, hash: &Hash) -> std::io::Result<Vec<u8>> {
        let bytes = self.get(hash)?;
        if Self::hash(&bytes) != *hash {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidData,
                format!(
                    "integrity check failed: object {} does not match its content hash",
                    hex::encode(hash)
                ),
            ));
        }
        Ok(bytes)
    }

    /// The sweep half of GC: delete stored objects that `retain` rejects, except
    /// those newer than `keep_newer` (which protects in-flight writes). Returns
    /// `(objects_deleted, bytes_freed)`.
    pub fn sweep(
        &self,
        keep_newer: SystemTime,
        retain: impl Fn(&Hash) -> bool,
    ) -> std::io::Result<(usize, u64)> {
        let mut deleted = 0usize;
        let mut freed = 0u64;
        let mut stack = vec![self.root.join("objects")];
        while let Some(dir) = stack.pop() {
            let Ok(entries) = fs::read_dir(&dir) else {
                continue;
            };
            for entry in entries.flatten() {
                let Ok(ft) = entry.file_type() else { continue };
                if ft.is_dir() {
                    stack.push(entry.path());
                    continue;
                }
                if !ft.is_file() {
                    continue;
                }
                let Ok(name) = entry.file_name().into_string() else {
                    continue;
                };
                let raw = match hex::decode(&name) {
                    Ok(raw) if raw.len() == 32 => raw,
                    _ => continue,
                };
                let mut hash = [0u8; 32];
                hash.copy_from_slice(&raw);
                let Ok(meta) = entry.metadata() else { continue };
                // Preserve anything written after the cutoff.
                if let Ok(modified) = meta.modified() {
                    if modified > keep_newer {
                        continue;
                    }
                }
                if retain(&hash) {
                    continue;
                }
                if fs::remove_file(entry.path()).is_ok() {
                    deleted += 1;
                    freed += meta.len();
                }
            }
        }
        Ok((deleted, freed))
    }

    /// Number of stored objects -- used by tests to prove dedup.
    pub fn object_count(&self) -> usize {
        let mut count = 0;
        Self::walk(&self.root.join("objects"), &mut |_, _| count += 1);
        count
    }

    /// Physical bytes on disk -- used by tests to measure that a partial edit
    /// costs only the changed chunks.
    pub fn total_bytes(&self) -> u64 {
        let mut total = 0u64;
        Self::walk(&self.root.join("objects"), &mut |_, len| total += len);
        total
    }

    fn walk(dir: &Path, f: &mut dyn FnMut(&Path, u64)) {
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            match entry.file_type() {
                Ok(t) if t.is_dir() => Self::walk(&path, f),
                Ok(t) if t.is_file() => {
                    if let Ok(meta) = entry.metadata() {
                        f(&path, meta.len());
                    }
                }
                _ => {}
            }
        }
    }
}
