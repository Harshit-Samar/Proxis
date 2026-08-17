//! Reachability garbage collection. Reference counting is unsafe under global
//! dedup (a chunk may be reachable from thousands of environments, and a lost
//! increment/decrement corrupts or leaks), so we mark from a set of root commits
//! through the immutable graph (commit -> tree -> blob -> chunk) and sweep the
//! rest. Safe alongside writers: the sweep skips anything newer than `keep_newer`.

use std::collections::HashSet;
use std::time::SystemTime;

use jj_lib::backend::{BackendError, BackendResult, CommitId, TreeValue};
use jj_lib::object_id::ObjectId;

use proxis_store::{blob, Cas, Hash};

use crate::{serial, to_hash};

/// What a collection pass did.
#[derive(Debug, Clone, Copy)]
pub struct GcStats {
    /// Distinct objects reachable from the roots.
    pub reachable_objects: usize,
    /// Objects deleted this pass.
    pub deleted_objects: usize,
    /// Bytes reclaimed this pass.
    pub bytes_freed: u64,
}

/// Collect everything not reachable from `roots`, preserving objects newer than
/// `keep_newer`. `roots` are commit tips (e.g. every live ref's target).
pub fn collect_garbage(
    cas: &Cas,
    roots: &[CommitId],
    keep_newer: SystemTime,
) -> BackendResult<GcStats> {
    let mut reachable: HashSet<Hash> = HashSet::new();
    let zero = [0u8; 32];

    let mut commit_stack: Vec<CommitId> = roots.to_vec();
    while let Some(commit_id) = commit_stack.pop() {
        let commit_hash = to_hash(commit_id.as_bytes(), "commit")?;
        if commit_hash == zero {
            continue; // the virtual root commit has no stored object
        }
        if !reachable.insert(commit_hash) {
            continue; // already visited
        }
        let Ok(bytes) = cas.get(&commit_hash) else {
            continue; // already gone; nothing to walk
        };
        let commit = serial::decode_commit(&bytes)?;
        for parent in &commit.parents {
            commit_stack.push(parent.clone());
        }
        for tree_id in commit.root_tree.iter() {
            mark_tree(cas, tree_id.as_bytes(), &mut reachable)?;
        }
    }

    let (deleted, freed) = cas
        .sweep(keep_newer, |hash| reachable.contains(hash))
        .map_err(|err| BackendError::Other(err.into()))?;

    Ok(GcStats {
        reachable_objects: reachable.len(),
        deleted_objects: deleted,
        bytes_freed: freed,
    })
}

fn mark_tree(cas: &Cas, id_bytes: &[u8], reachable: &mut HashSet<Hash>) -> BackendResult<()> {
    let tree_hash = to_hash(id_bytes, "tree")?;
    if !reachable.insert(tree_hash) {
        return Ok(());
    }
    let Ok(bytes) = cas.get(&tree_hash) else {
        return Ok(());
    };
    let tree = serial::decode_tree(&bytes)?;
    for entry in tree.entries() {
        match entry.value() {
            TreeValue::File { id, .. } => {
                let file_hash = to_hash(id.as_bytes(), "file")?;
                if reachable.insert(file_hash) {
                    // The manifest object plus every chunk it references.
                    if let Ok(chunks) = blob::chunk_ids(cas, &file_hash) {
                        reachable.extend(chunks);
                    }
                }
            }
            TreeValue::Symlink(id) => {
                reachable.insert(to_hash(id.as_bytes(), "symlink")?);
            }
            TreeValue::Tree(id) => {
                mark_tree(cas, id.as_bytes(), reachable)?;
            }
            TreeValue::GitSubmodule(_) => {}
        }
    }
    Ok(())
}
