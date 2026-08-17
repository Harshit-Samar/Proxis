//! A Jujutsu (`jj`) commit backend over the Proxis content plane.
//!
//! Rather than serve a wire protocol, we implement `jj_lib`'s [`Backend`] trait,
//! so unmodified `jj` reads and writes our content-addressed, chunked store: file
//! content is chunked (sub-file dedup), every object is BLAKE3-addressed, and the
//! tree/commit encoding mirrors jj's own so a round-trip reproduces its objects.

pub mod gc;
pub mod read;
mod serial;

use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::time::SystemTime;

use async_trait::async_trait;
use futures::io::Cursor;
use futures::stream::BoxStream;
use futures::{stream, AsyncRead, AsyncReadExt as _, StreamExt as _};

use jj_lib::backend::{
    make_root_commit, Backend, BackendError, BackendResult, ChangeId, Commit, CommitId,
    CopyHistory, CopyId, CopyRecord, FileId, RelatedCopy, SecureSig, SigningFn, SymlinkId, Tree,
    TreeId,
};
use jj_lib::index::Index;
use jj_lib::object_id::ObjectId;
use jj_lib::repo_path::{RepoPath, RepoPathBuf};

use proxis_store::chunking::{cutpoint, MAX_SIZE};
use proxis_store::{blob, Cas, Hash};

/// BLAKE3-256 addresses everything except change ids.
const COMMIT_ID_LENGTH: usize = 32;
/// jj assigns stable change ids; we keep its usual 16-byte width.
const CHANGE_ID_LENGTH: usize = 16;

/// A jj backend over a Proxis content-addressed store.
#[derive(Debug)]
pub struct ProxisBackend {
    cas: Cas,
    root_commit_id: CommitId,
    root_change_id: ChangeId,
    empty_tree_id: TreeId,
}

impl ProxisBackend {
    /// The name jj records in `.jj/repo/store/type`.
    pub fn name() -> &'static str {
        "proxis"
    }

    /// Where object content lives: the shared store at `PROXIS_CAS` if set (free
    /// forks, global dedup), otherwise a per-repo CAS under `.jj`.
    fn cas_root(store_path: &Path) -> PathBuf {
        match std::env::var_os("PROXIS_CAS") {
            Some(shared) => PathBuf::from(shared),
            None => store_path.join("cas"),
        }
    }

    /// Initialize a fresh store, materializing the empty tree so it is readable.
    pub fn init(store_path: &Path) -> BackendResult<Self> {
        let cas = Cas::open(Self::cas_root(store_path)).map_err(to_other)?;
        let backend = Self::from_cas(cas);
        let empty = serial::encode_tree(&Tree::default())?;
        let id = backend.cas.put(&empty).map_err(to_other)?;
        debug_assert_eq!(&id[..], backend.empty_tree_id.as_bytes());
        Ok(backend)
    }

    /// Open an existing store.
    pub fn load(store_path: &Path) -> BackendResult<Self> {
        let cas = Cas::open(Self::cas_root(store_path)).map_err(to_other)?;
        Ok(Self::from_cas(cas))
    }

    /// Open a Proxis content store directly at `cas_root` (used by the control
    /// plane, which reads the shared store without a jj repo).
    pub fn open_cas(cas_root: &Path) -> BackendResult<Self> {
        let cas = Cas::open(cas_root).map_err(to_other)?;
        Ok(Self::from_cas(cas))
    }

    /// The underlying content store -- used by the service tier to drive GC and
    /// by tests to measure physical bytes.
    pub fn cas(&self) -> &Cas {
        &self.cas
    }

    fn from_cas(cas: Cas) -> Self {
        // The empty tree's id is fixed and must equal write_tree(empty).
        let empty_tree_hash = Cas::hash(&serial::encode_tree(&Tree::default()).unwrap());
        Self {
            cas,
            root_commit_id: CommitId::from_bytes(&[0; COMMIT_ID_LENGTH]),
            root_change_id: ChangeId::from_bytes(&[0; CHANGE_ID_LENGTH]),
            empty_tree_id: TreeId::from_bytes(&empty_tree_hash),
        }
    }
}

// --- helpers ----------------------------------------------------------------

fn to_other(err: impl Into<Box<dyn std::error::Error + Send + Sync>>) -> BackendError {
    BackendError::Other(err.into())
}

pub(crate) fn to_hash(bytes: &[u8], object_type: &str) -> BackendResult<Hash> {
    bytes
        .try_into()
        .map_err(|_| BackendError::InvalidHashLength {
            expected: COMMIT_ID_LENGTH,
            actual: bytes.len(),
            object_type: object_type.to_string(),
            hash: hex::encode(bytes),
        })
}

fn map_read(err: std::io::Error, id: &dyn ObjectId, object_type: &str) -> BackendError {
    if err.kind() == std::io::ErrorKind::NotFound {
        BackendError::ObjectNotFound {
            object_type: object_type.to_string(),
            hash: id.hex(),
            source: Box::new(err),
        }
    } else {
        BackendError::ReadObject {
            object_type: object_type.to_string(),
            hash: id.hex(),
            source: Box::new(err),
        }
    }
}

// --- the trait --------------------------------------------------------------

#[async_trait]
impl Backend for ProxisBackend {
    fn name(&self) -> &str {
        Self::name()
    }

    fn commit_id_length(&self) -> usize {
        COMMIT_ID_LENGTH
    }

    fn change_id_length(&self) -> usize {
        CHANGE_ID_LENGTH
    }

    fn root_commit_id(&self) -> &CommitId {
        &self.root_commit_id
    }

    fn root_change_id(&self) -> &ChangeId {
        &self.root_change_id
    }

    fn empty_tree_id(&self) -> &TreeId {
        &self.empty_tree_id
    }

    fn concurrency(&self) -> usize {
        // A content-addressed store handles concurrent reads freely.
        32
    }

    async fn read_file(
        &self,
        _path: &RepoPath,
        id: &FileId,
    ) -> BackendResult<Pin<Box<dyn AsyncRead + Send>>> {
        let file_hash = to_hash(id.as_bytes(), "file")?;
        let bytes = blob::read(&self.cas, &file_hash).map_err(|err| map_read(err, id, "file"))?;
        Ok(Box::pin(Cursor::new(bytes)))
    }

    async fn write_file(
        &self,
        _path: &RepoPath,
        contents: &mut (dyn AsyncRead + Send + Unpin),
    ) -> BackendResult<FileId> {
        // Content-defined chunking, streamed with bounded memory: fill a window,
        // cut one chunk on a content boundary, store it, repeat.
        let mut buf: Vec<u8> = Vec::new();
        let mut chunks: Vec<Hash> = Vec::new();
        let mut total: u64 = 0;
        let mut eof = false;
        let mut scratch = vec![0u8; 1 << 16];
        loop {
            while !eof && buf.len() < MAX_SIZE * 2 {
                let read = contents.read(&mut scratch).await.map_err(to_other)?;
                if read == 0 {
                    eof = true;
                } else {
                    buf.extend_from_slice(&scratch[..read]);
                }
            }
            if buf.is_empty() {
                break;
            }
            let cut = if eof && buf.len() <= MAX_SIZE {
                buf.len()
            } else {
                cutpoint(&buf)
            };
            let chunk: Vec<u8> = buf.drain(..cut).collect();
            total += chunk.len() as u64;
            chunks.push(self.cas.put(&chunk).map_err(to_other)?);
        }
        let file_id = blob::finish(&self.cas, total, &chunks).map_err(to_other)?;
        Ok(FileId::from_bytes(&file_id))
    }

    async fn read_symlink(&self, _path: &RepoPath, id: &SymlinkId) -> BackendResult<String> {
        let hash = to_hash(id.as_bytes(), "symlink")?;
        let bytes = self
            .cas
            .get(&hash)
            .map_err(|err| map_read(err, id, "symlink"))?;
        String::from_utf8(bytes).map_err(|err| BackendError::InvalidUtf8 {
            object_type: "symlink".to_string(),
            hash: id.hex(),
            source: err.utf8_error(),
        })
    }

    async fn write_symlink(&self, _path: &RepoPath, target: &str) -> BackendResult<SymlinkId> {
        let id = self.cas.put(target.as_bytes()).map_err(to_other)?;
        Ok(SymlinkId::from_bytes(&id))
    }

    async fn read_copy(&self, _id: &CopyId) -> BackendResult<CopyHistory> {
        Err(BackendError::Unsupported(
            "Proxis does not yet track copies".to_string(),
        ))
    }

    async fn write_copy(&self, _copy: &CopyHistory) -> BackendResult<CopyId> {
        Err(BackendError::Unsupported(
            "Proxis does not yet track copies".to_string(),
        ))
    }

    async fn get_related_copies(&self, _copy_id: &CopyId) -> BackendResult<Vec<RelatedCopy>> {
        Err(BackendError::Unsupported(
            "Proxis does not yet track copies".to_string(),
        ))
    }

    async fn read_tree(&self, _path: &RepoPath, id: &TreeId) -> BackendResult<Tree> {
        let hash = to_hash(id.as_bytes(), "tree")?;
        let bytes = self.cas.get(&hash).map_err(|err| map_read(err, id, "tree"))?;
        serial::decode_tree(&bytes)
    }

    async fn write_tree(&self, _path: &RepoPath, tree: &Tree) -> BackendResult<TreeId> {
        let bytes = serial::encode_tree(tree)?;
        let id = self.cas.put(&bytes).map_err(to_other)?;
        Ok(TreeId::from_bytes(&id))
    }

    async fn read_commit(&self, id: &CommitId) -> BackendResult<Commit> {
        if *id == self.root_commit_id {
            return Ok(make_root_commit(
                self.root_change_id.clone(),
                self.empty_tree_id.clone(),
            ));
        }
        let hash = to_hash(id.as_bytes(), "commit")?;
        let bytes = self
            .cas
            .get(&hash)
            .map_err(|err| map_read(err, id, "commit"))?;
        serial::decode_commit(&bytes)
    }

    async fn write_commit(
        &self,
        mut commit: Commit,
        sign_with: Option<&mut SigningFn>,
    ) -> BackendResult<(CommitId, Commit)> {
        assert!(commit.secure_sig.is_none(), "commit.secure_sig was set");
        if commit.parents.is_empty() {
            return Err(to_other("cannot write a commit with no parents"));
        }

        if let Some(sign) = sign_with {
            let data = serial::encode_commit(&commit, false);
            let sig = sign(&data).map_err(to_other)?;
            commit.secure_sig = Some(SecureSig { data, sig });
        }

        let bytes = serial::encode_commit(&commit, true);
        let id = self.cas.put(&bytes).map_err(to_other)?;
        Ok((CommitId::from_bytes(&id), commit))
    }

    fn get_copy_records(
        &self,
        _paths: Option<&[RepoPathBuf]>,
        _root: &CommitId,
        _head: &CommitId,
    ) -> BackendResult<BoxStream<'_, BackendResult<CopyRecord>>> {
        Ok(stream::empty().boxed())
    }

    fn gc(&self, index: &dyn Index, keep_newer: SystemTime) -> BackendResult<()> {
        // jj hands us the commits to keep as the index's GC heads; we mark from
        // them through our object graph and sweep the rest.
        let roots: Vec<CommitId> = index
            .all_heads_for_gc()
            .map_err(|err| BackendError::Other(err.into()))?
            .filter(|id| *id != self.root_commit_id)
            .collect();
        gc::collect_garbage(&self.cas, &roots, keep_newer)?;
        Ok(())
    }
}
