//! Exercises the Proxis backend through jj's `Backend` trait exactly as jj
//! would: write a file, put it in a tree, wrap the tree in a commit, and read
//! all three back for equality.

use std::time::{Duration, SystemTime};

use futures::io::Cursor;
use futures::AsyncReadExt as _;
use pollster::block_on;

use jj_lib::backend::{
    Backend, ChangeId, Commit, CommitId, CopyId, MillisSinceEpoch, Signature, Timestamp, Tree,
    TreeValue,
};
use jj_lib::merge::Merge;
use jj_lib::object_id::ObjectId;
use jj_lib::repo_path::{RepoPath, RepoPathComponentBuf};

use proxis_backend::{gc, ProxisBackend};

/// Deterministic pseudo-random bytes (no rand dependency).
fn pseudo_random(seed: u64, len: usize) -> Vec<u8> {
    let mut state = seed | 1;
    let mut out = Vec::with_capacity(len);
    while out.len() < len {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        out.extend_from_slice(&state.to_le_bytes());
    }
    out.truncate(len);
    out
}

fn hash32(id: &impl ObjectId) -> [u8; 32] {
    let mut out = [0u8; 32];
    out.copy_from_slice(id.as_bytes());
    out
}

fn tmpdir(tag: &str) -> std::path::PathBuf {
    let base = std::env::temp_dir().join(format!("proxis-backend-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&base);
    std::fs::create_dir_all(&base).unwrap();
    base
}

fn signature() -> Signature {
    Signature {
        name: "Agent".to_string(),
        email: "agent@proxis.dev".to_string(),
        timestamp: Timestamp {
            timestamp: MillisSinceEpoch(1_700_000_000_000),
            tz_offset: 0,
        },
    }
}

#[test]
fn file_tree_commit_round_trip() {
    let backend = ProxisBackend::init(&tmpdir("roundtrip")).unwrap();

    // empty tree id must equal write_tree(empty)
    let empty = block_on(backend.write_tree(RepoPath::root(), &Tree::default())).unwrap();
    assert_eq!(&empty, backend.empty_tree_id());

    // write a file, read it back
    let content = b"schema_version = \"1.4\"\n[task]\nname = \"web-checkout\"\n";
    let mut reader = Cursor::new(content.to_vec());
    let file_id = block_on(backend.write_file(RepoPath::root(), &mut reader)).unwrap();

    let mut out = Vec::new();
    let mut r = block_on(backend.read_file(RepoPath::root(), &file_id)).unwrap();
    block_on(r.read_to_end(&mut out)).unwrap();
    assert_eq!(out, content, "file content round-trips");

    // identical content -> identical file id (content addressing)
    let mut reader2 = Cursor::new(content.to_vec());
    let file_id2 = block_on(backend.write_file(RepoPath::root(), &mut reader2)).unwrap();
    assert_eq!(file_id, file_id2);

    // put the file in a tree, read the tree back
    let tree = Tree::from_sorted_entries(vec![(
        RepoPathComponentBuf::new("task.toml").unwrap(),
        TreeValue::File {
            id: file_id.clone(),
            executable: false,
            copy_id: CopyId::placeholder(),
        },
    )]);
    let tree_id = block_on(backend.write_tree(RepoPath::root(), &tree)).unwrap();
    let tree_back = block_on(backend.read_tree(RepoPath::root(), &tree_id)).unwrap();
    assert_eq!(tree_back, tree, "tree round-trips");

    // wrap the tree in a commit, read it back
    let commit = Commit {
        parents: vec![backend.root_commit_id().clone()],
        predecessors: vec![],
        root_tree: Merge::resolved(tree_id.clone()),
        conflict_labels: Merge::resolved(String::new()),
        change_id: ChangeId::from_bytes(&[7u8; 16]),
        description: "initial environment".to_string(),
        author: signature(),
        committer: signature(),
        secure_sig: None,
    };
    let (commit_id, written) = block_on(backend.write_commit(commit.clone(), None)).unwrap();
    let read_back = block_on(backend.read_commit(&commit_id)).unwrap();
    assert_eq!(read_back, written, "commit round-trips");
    assert_eq!(read_back.root_tree, Merge::resolved(tree_id));
    assert_eq!(read_back.change_id, ChangeId::from_bytes(&[7u8; 16]));

    // the root commit resolves without being stored
    let root = block_on(backend.read_commit(backend.root_commit_id())).unwrap();
    assert!(root.parents.is_empty());

    // committing with no parents is refused
    let mut orphan = commit;
    orphan.parents = vec![];
    assert!(block_on(backend.write_commit(orphan, None)).is_err());
}

#[test]
fn gc_frees_a_discarded_branch_but_keeps_shared_content() {
    let backend = ProxisBackend::init(&tmpdir("gc")).unwrap();

    // Two versions of one 8 MiB dataset that differ only in a 64 KiB middle
    // region, so they share almost every chunk.
    let data_a = pseudo_random(11, 8 * 1024 * 1024);
    let mut data_b = data_a.clone();
    let mid = data_b.len() / 2;
    for (i, byte) in data_b[mid..mid + 64 * 1024].iter_mut().enumerate() {
        *byte = (i as u8) ^ 0x5A;
    }

    let write_env = |data: &[u8]| -> (CommitId, jj_lib::backend::FileId) {
        let file_id =
            block_on(backend.write_file(RepoPath::root(), &mut Cursor::new(data.to_vec()))).unwrap();
        let tree = Tree::from_sorted_entries(vec![(
            RepoPathComponentBuf::new("data.bin").unwrap(),
            TreeValue::File {
                id: file_id.clone(),
                executable: false,
                copy_id: CopyId::placeholder(),
            },
        )]);
        let tree_id = block_on(backend.write_tree(RepoPath::root(), &tree)).unwrap();
        let commit = Commit {
            parents: vec![backend.root_commit_id().clone()],
            predecessors: vec![],
            root_tree: Merge::resolved(tree_id),
            conflict_labels: Merge::resolved(String::new()),
            change_id: ChangeId::from_bytes(&[1u8; 16]),
            description: "env".to_string(),
            author: signature(),
            committer: signature(),
            secure_sig: None,
        };
        let (id, _) = block_on(backend.write_commit(commit, None)).unwrap();
        (id, file_id)
    };

    let (main_commit, file_a) = write_env(&data_a);
    let (exp_commit, file_b) = write_env(&data_b); // the ephemeral A/B branch

    let before = backend.cas().total_bytes();

    // Discard the experiment: keep only main. keep_newer in the future makes
    // every object eligible (nothing is protected by recency in this test).
    let keep_newer = SystemTime::now() + Duration::from_secs(3600);
    let stats = gc::collect_garbage(backend.cas(), &[main_commit.clone()], keep_newer).unwrap();
    let after = backend.cas().total_bytes();

    // The experiment's exclusive objects are gone; main's survive.
    assert!(!backend.cas().has(&hash32(&exp_commit)), "exp commit kept");
    assert!(!backend.cas().has(&hash32(&file_b)), "exp file manifest kept");
    assert!(backend.cas().has(&hash32(&main_commit)), "main commit swept");
    assert!(backend.cas().has(&hash32(&file_a)), "main file manifest swept");

    // main is still fully readable after collection.
    let mut out = Vec::new();
    let mut r = block_on(backend.read_file(RepoPath::root(), &file_a)).unwrap();
    block_on(r.read_to_end(&mut out)).unwrap();
    assert_eq!(out, data_a, "kept file round-trips after GC");

    // Something was freed, but the ~8 MiB of shared chunks stayed -- only the
    // experiment's exclusive chunks (well under half the file) were reclaimed.
    let freed = before - after;
    assert!(freed > 0, "GC freed nothing");
    assert!(freed == stats.bytes_freed);
    assert!(
        freed < (data_a.len() as u64) / 2,
        "GC over-collected: freed {freed} of {}",
        data_a.len()
    );
}

#[test]
fn identity_matches_id_lengths() {
    let backend = ProxisBackend::init(&tmpdir("lengths")).unwrap();
    assert_eq!(backend.name(), "proxis");
    assert_eq!(backend.commit_id_length(), 32);
    assert_eq!(backend.change_id_length(), 16);
    assert_eq!(backend.root_commit_id().as_bytes(), &[0u8; 32]);
    assert_eq!(backend.root_change_id().as_bytes(), &[0u8; 16]);
}
