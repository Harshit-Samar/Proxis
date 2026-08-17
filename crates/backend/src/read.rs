//! Reading content at a commit without a working copy -- the "read a file at scale
//! without cloning" capability: given a commit and path, walk the tree by hash
//! (O(path depth)) and return the bytes. Used by the control plane to serve one
//! file straight from the store.

use jj_lib::backend::{BackendError, BackendResult, CommitId, TreeValue};
use jj_lib::object_id::ObjectId;
use jj_lib::repo_path::RepoPathComponent;

use proxis_store::{blob, Cas, Hash};

use crate::{serial, to_hash};

/// What a directory entry is.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Kind {
    File,
    Dir,
    Symlink,
}

/// One entry in a directory listing.
#[derive(Debug, Clone)]
pub struct Entry {
    pub name: String,
    pub kind: Kind,
    /// File length, resolved from the manifest without fetching chunks.
    pub size: Option<u64>,
}

fn other(msg: String) -> BackendError {
    BackendError::Other(msg.into())
}

fn split(path: &str) -> Vec<&str> {
    path.split('/').filter(|s| !s.is_empty()).collect()
}

fn root_tree_hash(cas: &Cas, commit: &CommitId) -> BackendResult<Hash> {
    let commit_hash = to_hash(commit.as_bytes(), "commit")?;
    let bytes = cas
        .get_verified(&commit_hash)
        .map_err(|err| other(format!("commit {} not found: {err}", commit.hex())))?;
    let commit = serial::decode_commit(&bytes)?;
    let tree_id = commit
        .root_tree
        .as_resolved()
        .ok_or_else(|| BackendError::Unsupported("conflicted root tree".to_string()))?;
    to_hash(tree_id.as_bytes(), "tree")
}

fn tree_at(cas: &Cas, tree_hash: &Hash) -> BackendResult<jj_lib::backend::Tree> {
    let bytes = cas
        .get_verified(tree_hash)
        .map_err(|err| other(format!("tree not found: {err}")))?;
    serial::decode_tree(&bytes)
}

fn component(name: &str) -> BackendResult<&RepoPathComponent> {
    RepoPathComponent::new(name).map_err(|_| other(format!("invalid path component {name:?}")))
}

/// How a path changed between two versions.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChangeKind {
    Added,
    Modified,
    Deleted,
}

/// One path-level change between two commits.
#[derive(Debug, Clone)]
pub struct Change {
    pub path: String,
    pub kind: ChangeKind,
}

/// Compare two versions and report the files that changed. Subtrees whose hash
/// matches on both sides are skipped whole, so the cost is proportional to what
/// changed, not to the size of the environment.
pub fn diff(cas: &Cas, from: &CommitId, to: &CommitId) -> BackendResult<Vec<Change>> {
    let from_tree = root_tree_hash(cas, from)?;
    let to_tree = root_tree_hash(cas, to)?;
    let mut out = Vec::new();
    diff_trees(cas, "", &from_tree, &to_tree, &mut out)?;
    out.sort_by(|a, b| a.path.cmp(&b.path));
    Ok(out)
}

fn join(prefix: &str, name: &str) -> String {
    if prefix.is_empty() {
        name.to_string()
    } else {
        format!("{prefix}/{name}")
    }
}

fn entries_map(tree: &jj_lib::backend::Tree) -> std::collections::BTreeMap<String, TreeValue> {
    tree.entries()
        .map(|e| (e.name().as_internal_str().to_string(), e.value().clone()))
        .collect()
}

/// Emit every file under a tree as a single change kind (used when a whole
/// subtree is added or deleted).
fn enumerate(cas: &Cas, prefix: &str, tree_hash: &Hash, kind: &ChangeKind, out: &mut Vec<Change>) -> BackendResult<()> {
    let tree = tree_at(cas, tree_hash)?;
    for (name, value) in entries_map(&tree) {
        let path = join(prefix, &name);
        match value {
            TreeValue::Tree(id) => enumerate(cas, &path, &to_hash(id.as_bytes(), "tree")?, kind, out)?,
            _ => out.push(Change { path, kind: kind.clone() }),
        }
    }
    Ok(())
}

fn diff_trees(cas: &Cas, prefix: &str, a_hash: &Hash, b_hash: &Hash, out: &mut Vec<Change>) -> BackendResult<()> {
    if a_hash == b_hash {
        return Ok(()); // identical subtree -- skip whole
    }
    let a = entries_map(&tree_at(cas, a_hash)?);
    let b = entries_map(&tree_at(cas, b_hash)?);

    let mut names: std::collections::BTreeSet<&String> = a.keys().collect();
    names.extend(b.keys());

    for name in names {
        let path = join(prefix, name);
        match (a.get(name), b.get(name)) {
            (Some(av), Some(bv)) if av == bv => {}
            (Some(TreeValue::Tree(ai)), Some(TreeValue::Tree(bi))) => diff_trees(
                cas,
                &path,
                &to_hash(ai.as_bytes(), "tree")?,
                &to_hash(bi.as_bytes(), "tree")?,
                out,
            )?,
            (Some(TreeValue::Tree(ai)), None) => {
                enumerate(cas, &path, &to_hash(ai.as_bytes(), "tree")?, &ChangeKind::Deleted, out)?
            }
            (None, Some(TreeValue::Tree(bi))) => {
                enumerate(cas, &path, &to_hash(bi.as_bytes(), "tree")?, &ChangeKind::Added, out)?
            }
            (Some(_), None) => out.push(Change { path, kind: ChangeKind::Deleted }),
            (None, Some(_)) => out.push(Change { path, kind: ChangeKind::Added }),
            (Some(_), Some(_)) => out.push(Change { path, kind: ChangeKind::Modified }),
            (None, None) => {} // unreachable: names come from the union of keys
        }
    }
    Ok(())
}

/// Total logical size of all files in a commit (sum of file lengths, read from
/// manifests without fetching chunks). Summed across refs, this is the "if every
/// version stored its files independently" figure that dedup is measured against.
pub fn total_file_bytes(cas: &Cas, commit: &CommitId) -> BackendResult<u64> {
    let tree_hash = root_tree_hash(cas, commit)?;
    let mut total = 0u64;
    sum_tree(cas, &tree_hash, &mut total)?;
    Ok(total)
}

fn sum_tree(cas: &Cas, tree_hash: &Hash, total: &mut u64) -> BackendResult<()> {
    for entry in tree_at(cas, tree_hash)?.entries() {
        match entry.value() {
            TreeValue::File { id, .. } => {
                *total += blob::size(cas, &to_hash(id.as_bytes(), "file")?).unwrap_or(0);
            }
            TreeValue::Tree(id) => sum_tree(cas, &to_hash(id.as_bytes(), "tree")?, total)?,
            _ => {}
        }
    }
    Ok(())
}

/// A commit's parents and description, for walking history without a working
/// copy.
#[derive(Debug, Clone)]
pub struct CommitSummary {
    pub parents: Vec<CommitId>,
    pub description: String,
}

/// Read a commit's parents and description.
pub fn commit_summary(cas: &Cas, commit: &CommitId) -> BackendResult<CommitSummary> {
    let commit_hash = to_hash(commit.as_bytes(), "commit")?;
    let bytes = cas
        .get_verified(&commit_hash)
        .map_err(|err| other(format!("commit {} not found: {err}", commit.hex())))?;
    let commit = serial::decode_commit(&bytes)?;
    Ok(CommitSummary {
        parents: commit.parents,
        description: commit.description,
    })
}

/// Read one file's bytes at `path` in `commit`. Errors if the path is missing or
/// is not a file.
pub fn read_file_at(cas: &Cas, commit: &CommitId, path: &str) -> BackendResult<Vec<u8>> {
    let parts = split(path);
    if parts.is_empty() {
        return Err(other("path is a directory, not a file".to_string()));
    }
    let mut tree_hash = root_tree_hash(cas, commit)?;
    for (i, part) in parts.iter().enumerate() {
        let tree = tree_at(cas, &tree_hash)?;
        let value = tree
            .value(component(part)?)
            .ok_or_else(|| other(format!("no '{path}' in commit")))?;
        let last = i + 1 == parts.len();
        match value {
            TreeValue::File { id, .. } if last => {
                let file_hash = to_hash(id.as_bytes(), "file")?;
                return blob::read(cas, &file_hash)
                    .map_err(|err| other(format!("reading '{path}': {err}")));
            }
            TreeValue::Tree(id) if !last => {
                tree_hash = to_hash(id.as_bytes(), "tree")?;
            }
            _ if last => return Err(other(format!("'{path}' is not a regular file"))),
            _ => return Err(other(format!("'{part}' is not a directory"))),
        }
    }
    unreachable!()
}

/// List the directory at `path` in `commit` (empty path = the root).
pub fn list_dir_at(cas: &Cas, commit: &CommitId, path: &str) -> BackendResult<Vec<Entry>> {
    let mut tree_hash = root_tree_hash(cas, commit)?;
    for part in split(path) {
        let tree = tree_at(cas, &tree_hash)?;
        match tree.value(component(part)?) {
            Some(TreeValue::Tree(id)) => tree_hash = to_hash(id.as_bytes(), "tree")?,
            Some(_) => return Err(other(format!("'{part}' is not a directory"))),
            None => return Err(other(format!("no '{path}' in commit"))),
        }
    }
    let tree = tree_at(cas, &tree_hash)?;
    let mut entries = Vec::new();
    for entry in tree.entries() {
        let (kind, size) = match entry.value() {
            TreeValue::File { id, .. } => {
                let file_hash = to_hash(id.as_bytes(), "file")?;
                (Kind::File, blob::size(cas, &file_hash).ok())
            }
            TreeValue::Symlink(_) => (Kind::Symlink, None),
            TreeValue::Tree(_) => (Kind::Dir, None),
            TreeValue::GitSubmodule(_) => (Kind::Dir, None),
        };
        entries.push(Entry {
            name: entry.name().as_internal_str().to_string(),
            kind,
            size,
        });
    }
    Ok(entries)
}
