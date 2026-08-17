//! Refs -- the only mutable state. A ref maps a name to a commit; every update is
//! a compare-and-swap on a per-ref generation counter (not the target), so a
//! writer whose ref moved "away and back" is still told it is stale rather than
//! silently overwriting the update in between. File-backed and mutex-guarded here;
//! a production deployment swaps in a partitioned SQL/KV store with the same
//! conditional write.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

/// A ref's current value: where it points and how many times it has moved.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RefVal {
    pub generation: u64,
    pub target: String,
}

/// Why a ref update did not apply.
#[derive(Debug)]
pub enum RefError {
    /// The caller's expected generation did not match. Carries the current
    /// value so the caller can rebase and retry.
    Conflict { current: Option<RefVal> },
    Io(std::io::Error),
}

impl std::fmt::Display for RefError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            RefError::Conflict { current } => write!(f, "ref conflict (current: {current:?})"),
            RefError::Io(err) => write!(f, "ref io error: {err}"),
        }
    }
}

impl std::error::Error for RefError {}

impl From<std::io::Error> for RefError {
    fn from(err: std::io::Error) -> Self {
        RefError::Io(err)
    }
}

/// A file-backed ref store with generation-based compare-and-swap.
#[derive(Debug)]
pub struct RefStore {
    root: PathBuf,
    lock: Mutex<()>,
}

impl RefStore {
    pub fn open(root: impl AsRef<Path>) -> std::io::Result<Self> {
        let root = root.as_ref().join("refs");
        fs::create_dir_all(&root)?;
        Ok(Self {
            root,
            lock: Mutex::new(()),
        })
    }

    fn ref_path(&self, name: &str) -> PathBuf {
        // Hex-encode the name to a flat, filesystem-safe filename.
        self.root.join(hex::encode(name.as_bytes()))
    }

    fn read_val(&self, name: &str) -> std::io::Result<Option<RefVal>> {
        match fs::read_to_string(self.ref_path(name)) {
            Ok(text) => {
                let (gen, target) = text.split_once('\n').unwrap_or(("0", ""));
                Ok(Some(RefVal {
                    generation: gen.trim().parse().unwrap_or(0),
                    target: target.to_string(),
                }))
            }
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(err) => Err(err),
        }
    }

    fn write_val(&self, name: &str, val: &RefVal) -> std::io::Result<()> {
        let dst = self.ref_path(name);
        let tmp = dst.with_extension("tmp");
        fs::write(&tmp, format!("{}\n{}", val.generation, val.target))?;
        fs::rename(tmp, dst)
    }

    /// Current value of a ref, if it exists.
    pub fn get(&self, name: &str) -> std::io::Result<Option<RefVal>> {
        let _guard = self.lock.lock().unwrap();
        self.read_val(name)
    }

    /// Create a ref that does not yet exist. Returns generation 1.
    pub fn create(&self, name: &str, target: &str) -> Result<u64, RefError> {
        let _guard = self.lock.lock().unwrap();
        if let Some(current) = self.read_val(name)? {
            return Err(RefError::Conflict {
                current: Some(current),
            });
        }
        let val = RefVal {
            generation: 1,
            target: target.to_string(),
        };
        self.write_val(name, &val)?;
        Ok(1)
    }

    /// Move a ref only if its generation still matches `expected_generation`.
    /// Returns the new generation, or `Conflict` with the current value.
    pub fn compare_and_set(
        &self,
        name: &str,
        expected_generation: u64,
        new_target: &str,
    ) -> Result<u64, RefError> {
        let _guard = self.lock.lock().unwrap();
        let current = self.read_val(name)?;
        match &current {
            Some(val) if val.generation == expected_generation => {
                let next = RefVal {
                    generation: val.generation + 1,
                    target: new_target.to_string(),
                };
                self.write_val(name, &next)?;
                Ok(next.generation)
            }
            _ => Err(RefError::Conflict { current }),
        }
    }

    /// Delete a ref only if its generation matches. Returns the freed value.
    pub fn delete(&self, name: &str, expected_generation: u64) -> Result<RefVal, RefError> {
        let _guard = self.lock.lock().unwrap();
        let current = self.read_val(name)?;
        match current {
            Some(val) if val.generation == expected_generation => {
                fs::remove_file(self.ref_path(name)).map_err(RefError::Io)?;
                Ok(val)
            }
            other => Err(RefError::Conflict { current: other }),
        }
    }

    /// All refs and their current values.
    pub fn list(&self) -> std::io::Result<Vec<(String, RefVal)>> {
        let _guard = self.lock.lock().unwrap();
        let mut out = Vec::new();
        for entry in fs::read_dir(&self.root)? {
            let entry = entry?;
            if !entry.file_type()?.is_file() {
                continue;
            }
            let Some(fname) = entry.file_name().to_str().map(str::to_owned) else {
                continue;
            };
            let Ok(raw) = hex::decode(&fname) else {
                continue;
            };
            let Ok(name) = String::from_utf8(raw) else {
                continue;
            };
            if let Some(val) = self.read_val(&name)? {
                out.push((name, val));
            }
        }
        out.sort_by(|a, b| a.0.cmp(&b.0));
        Ok(out)
    }
}
