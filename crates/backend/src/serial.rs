//! Canonical binary encoding for Proxis trees and commits -- our format, not jj's
//! protobufs, because a custom backend owns its encoding. Deterministic (fixed
//! field order, length-prefixed) so an object's BLAKE3 address is its identity and
//! dedup stays exact. The commit encoding mirrors jj's fields so round-trips are
//! byte-exact.

use jj_lib::backend::{
    BackendError, BackendResult, ChangeId, Commit, CommitId, MillisSinceEpoch, SecureSig,
    Signature, Timestamp, Tree, TreeId, TreeValue,
};
use jj_lib::merge::MergeBuilder;
use jj_lib::object_id::ObjectId;
use jj_lib::repo_path::RepoPathComponentBuf;

const TREE_MAGIC: &[u8; 4] = b"PXT1";
const COMMIT_MAGIC: &[u8; 4] = b"PXC1";

const KIND_FILE: u8 = 1;
const KIND_SYMLINK: u8 = 2;
const KIND_TREE: u8 = 3;

// --- writer -----------------------------------------------------------------

struct Writer(Vec<u8>);

impl Writer {
    fn new() -> Self {
        Self(Vec::new())
    }
    fn u8(&mut self, v: u8) {
        self.0.push(v);
    }
    fn u32(&mut self, v: u32) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn i32(&mut self, v: i32) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn i64(&mut self, v: i64) {
        self.0.extend_from_slice(&v.to_le_bytes());
    }
    fn bytes(&mut self, b: &[u8]) {
        self.u32(b.len() as u32);
        self.0.extend_from_slice(b);
    }
    fn str(&mut self, s: &str) {
        self.bytes(s.as_bytes());
    }
    fn sig(&mut self, s: &Signature) {
        self.str(&s.name);
        self.str(&s.email);
        self.i64(s.timestamp.timestamp.0);
        self.i32(s.timestamp.tz_offset);
    }
}

// --- reader -----------------------------------------------------------------

struct Reader<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }
    fn take(&mut self, n: usize) -> BackendResult<&'a [u8]> {
        if self.pos + n > self.buf.len() {
            return Err(other("unexpected end of Proxis object"));
        }
        let out = &self.buf[self.pos..self.pos + n];
        self.pos += n;
        Ok(out)
    }
    fn u8(&mut self) -> BackendResult<u8> {
        Ok(self.take(1)?[0])
    }
    fn u32(&mut self) -> BackendResult<u32> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    fn i32(&mut self) -> BackendResult<i32> {
        Ok(i32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    fn i64(&mut self) -> BackendResult<i64> {
        Ok(i64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }
    fn bytes(&mut self) -> BackendResult<Vec<u8>> {
        let len = self.u32()? as usize;
        Ok(self.take(len)?.to_vec())
    }
    fn str(&mut self) -> BackendResult<String> {
        let raw = self.bytes()?;
        String::from_utf8(raw).map_err(|_| other("invalid utf-8 in Proxis object"))
    }
    fn magic(&mut self, expected: &[u8; 4]) -> BackendResult<()> {
        if self.take(4)? != expected {
            return Err(other("wrong Proxis object magic"));
        }
        Ok(())
    }
    fn sig(&mut self) -> BackendResult<Signature> {
        let name = self.str()?;
        let email = self.str()?;
        let millis = self.i64()?;
        let tz = self.i32()?;
        Ok(Signature {
            name,
            email,
            timestamp: Timestamp {
                timestamp: MillisSinceEpoch(millis),
                tz_offset: tz,
            },
        })
    }
}

fn other(msg: &str) -> BackendError {
    BackendError::Other(msg.to_string().into())
}

// --- trees ------------------------------------------------------------------

pub fn encode_tree(tree: &Tree) -> BackendResult<Vec<u8>> {
    let mut w = Writer::new();
    w.0.extend_from_slice(TREE_MAGIC);
    let entries: Vec<_> = tree.entries().collect();
    w.u32(entries.len() as u32);
    for entry in entries {
        w.str(entry.name().as_internal_str());
        match entry.value() {
            TreeValue::File {
                id,
                executable,
                copy_id,
            } => {
                w.u8(KIND_FILE);
                w.bytes(id.as_bytes());
                w.u8(u8::from(*executable));
                w.bytes(copy_id.as_bytes());
            }
            TreeValue::Symlink(id) => {
                w.u8(KIND_SYMLINK);
                w.bytes(id.as_bytes());
            }
            TreeValue::Tree(id) => {
                w.u8(KIND_TREE);
                w.bytes(id.as_bytes());
            }
            TreeValue::GitSubmodule(_) => {
                return Err(BackendError::Unsupported(
                    "Proxis does not store git submodules".to_string(),
                ));
            }
        }
    }
    Ok(w.0)
}

pub fn decode_tree(bytes: &[u8]) -> BackendResult<Tree> {
    use jj_lib::backend::{CopyId, FileId, SymlinkId};

    let mut r = Reader::new(bytes);
    r.magic(TREE_MAGIC)?;
    let count = r.u32()? as usize;
    let mut entries = Vec::with_capacity(count);
    for _ in 0..count {
        let name = r.str()?;
        let name = RepoPathComponentBuf::new(name).map_err(|_| other("bad path component"))?;
        let value = match r.u8()? {
            KIND_FILE => {
                let id = FileId::new(r.bytes()?);
                let executable = r.u8()? != 0;
                let copy_id = CopyId::new(r.bytes()?);
                TreeValue::File {
                    id,
                    executable,
                    copy_id,
                }
            }
            KIND_SYMLINK => TreeValue::Symlink(SymlinkId::new(r.bytes()?)),
            KIND_TREE => TreeValue::Tree(TreeId::new(r.bytes()?)),
            other_kind => return Err(other(&format!("unknown tree entry kind {other_kind}"))),
        };
        entries.push((name, value));
    }
    // Entries were written in the tree's own (sorted) order.
    Ok(Tree::from_sorted_entries(entries))
}

// --- commits ----------------------------------------------------------------

/// Encode a commit. When `include_sig` is false the signature is omitted, which
/// yields exactly the bytes that get signed.
pub fn encode_commit(commit: &Commit, include_sig: bool) -> Vec<u8> {
    let mut w = Writer::new();
    w.0.extend_from_slice(COMMIT_MAGIC);

    w.u32(commit.parents.len() as u32);
    for parent in &commit.parents {
        w.bytes(parent.as_bytes());
    }
    w.u32(commit.predecessors.len() as u32);
    for pred in &commit.predecessors {
        w.bytes(pred.as_bytes());
    }

    let root_tree: Vec<&TreeId> = commit.root_tree.iter().collect();
    w.u32(root_tree.len() as u32);
    for id in root_tree {
        w.bytes(id.as_bytes());
    }

    let labels: Vec<&String> = commit.conflict_labels.iter().collect();
    w.u32(labels.len() as u32);
    for label in labels {
        w.str(label);
    }

    w.bytes(commit.change_id.as_bytes());
    w.str(&commit.description);
    w.sig(&commit.author);
    w.sig(&commit.committer);

    match (include_sig, &commit.secure_sig) {
        (true, Some(sig)) => {
            w.u8(1);
            w.bytes(&sig.sig);
        }
        _ => w.u8(0),
    }
    w.0
}

pub fn decode_commit(bytes: &[u8]) -> BackendResult<Commit> {
    let mut r = Reader::new(bytes);
    r.magic(COMMIT_MAGIC)?;

    let n = r.u32()? as usize;
    let mut parents = Vec::with_capacity(n);
    for _ in 0..n {
        parents.push(CommitId::new(r.bytes()?));
    }
    let n = r.u32()? as usize;
    let mut predecessors = Vec::with_capacity(n);
    for _ in 0..n {
        predecessors.push(CommitId::new(r.bytes()?));
    }

    let n = r.u32()? as usize;
    let mut tree_terms = Vec::with_capacity(n);
    for _ in 0..n {
        tree_terms.push(TreeId::new(r.bytes()?));
    }
    let root_tree = tree_terms.into_iter().collect::<MergeBuilder<_>>().build();

    let n = r.u32()? as usize;
    let mut label_terms = Vec::with_capacity(n);
    for _ in 0..n {
        label_terms.push(r.str()?);
    }
    let conflict_labels = label_terms.into_iter().collect::<MergeBuilder<_>>().build();

    let change_id = ChangeId::new(r.bytes()?);
    let description = r.str()?;
    let author = r.sig()?;
    let committer = r.sig()?;
    let sig_flag = r.u8()?;

    let mut commit = Commit {
        parents,
        predecessors,
        root_tree,
        conflict_labels,
        change_id,
        description,
        author,
        committer,
        secure_sig: None,
    };
    if sig_flag == 1 {
        let sig = r.bytes()?;
        // The signed data is the encoding with the signature omitted.
        let data = encode_commit(&commit, false);
        commit.secure_sig = Some(SecureSig { data, sig });
    }
    Ok(commit)
}
