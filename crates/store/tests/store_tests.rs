use std::io::Cursor;

use proxis_store::{blob, refs::RefError, Cas, RefStore};

/// Deterministic pseudo-random bytes, so tests need no rand dependency and are
/// reproducible.
fn pseudo_random(seed: u64, len: usize) -> Vec<u8> {
    let mut state = seed | 1;
    let mut out = Vec::with_capacity(len);
    while out.len() < len {
        // xorshift64
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        out.extend_from_slice(&state.to_le_bytes());
    }
    out.truncate(len);
    out
}

fn tmpdir(tag: &str) -> std::path::PathBuf {
    let base = std::env::temp_dir().join(format!(
        "proxis-store-test-{tag}-{}",
        std::process::id()
    ));
    let _ = std::fs::remove_dir_all(&base);
    std::fs::create_dir_all(&base).unwrap();
    base
}

#[test]
fn identical_content_is_stored_once() {
    let cas = Cas::open(tmpdir("dedup")).unwrap();
    let bytes = b"the same object, written twice";
    let a = cas.put(bytes).unwrap();
    let b = cas.put(bytes).unwrap();
    assert_eq!(a, b, "same content must yield the same address");
    assert_eq!(cas.object_count(), 1, "identical content stored once");
}

#[test]
fn blob_round_trips_and_dedups_across_files() {
    let cas = Cas::open(tmpdir("blob")).unwrap();
    let data = pseudo_random(42, 8 * 1024 * 1024);
    let (id, size) = blob::write(&cas, Cursor::new(&data)).unwrap();
    assert_eq!(size as usize, data.len());
    assert_eq!(blob::read(&cas, &id).unwrap(), data, "round-trip");

    // Writing the identical file again stores no new bytes.
    let bytes_before = cas.total_bytes();
    let (id2, _) = blob::write(&cas, Cursor::new(&data)).unwrap();
    assert_eq!(id, id2, "identical file -> identical id");
    assert_eq!(cas.total_bytes(), bytes_before, "no new bytes for a duplicate");
}

#[test]
fn editing_the_middle_of_a_large_file_costs_only_the_changed_chunks() {
    let cas = Cas::open(tmpdir("cdc")).unwrap();
    let data = pseudo_random(7, 16 * 1024 * 1024); // 16 MiB
    let (_id1, _) = blob::write(&cas, Cursor::new(&data)).unwrap();
    let after_first = cas.total_bytes();

    // Overwrite 64 KiB in the middle; everything else is byte-identical.
    let mut edited = data.clone();
    let mid = edited.len() / 2;
    for (i, b) in edited[mid..mid + 64 * 1024].iter_mut().enumerate() {
        *b = (i as u8) ^ 0xA5;
    }
    let (id2, _) = blob::write(&cas, Cursor::new(&edited)).unwrap();
    let after_edit = cas.total_bytes();

    assert_eq!(blob::read(&cas, &id2).unwrap(), edited, "edited round-trip");

    let added = after_edit - after_first;
    // A whole-file store would add ~16 MiB. Content-defined chunking must
    // re-synchronize with the original stream within a chunk or two of the edit,
    // so the cost is the touched chunks plus a small re-sync tail -- a tiny
    // fraction of the file, not "everything after the edit". An eighth is a tight
    // bound that a coarse or non-resynchronizing chunker would blow through.
    assert!(
        added < (data.len() as u64) / 8,
        "partial edit re-stored too much (chunker not re-syncing?): added {added} bytes of {}",
        data.len()
    );
}

#[test]
fn ref_compare_and_swap_survives_the_aba_case() {
    let store = RefStore::open(tmpdir("refs")).unwrap();

    let gen1 = store.create("refs/heads/main", "c7a1").unwrap();
    assert_eq!(gen1, 1);

    // A writer reads generation 1 / target c7a1, then two other updates land:
    // move away to c9f2, then back to the *same* target c7a1.
    let gen2 = store.compare_and_set("refs/heads/main", 1, "c9f2").unwrap();
    assert_eq!(gen2, 2);
    let gen3 = store.compare_and_set("refs/heads/main", 2, "c7a1").unwrap();
    assert_eq!(gen3, 3);

    // The stale writer still expects generation 1. Comparing on the *target*
    // would wrongly succeed (it is c7a1 again); comparing on the generation
    // catches it.
    match store.compare_and_set("refs/heads/main", 1, "deadbeef") {
        Err(RefError::Conflict { current: Some(v) }) => {
            assert_eq!(v.generation, 3);
            assert_eq!(v.target, "c7a1");
        }
        other => panic!("expected a conflict on the stale generation, got {other:?}"),
    }

    // A create on an existing ref conflicts; a delete with the right generation
    // frees it.
    assert!(matches!(
        store.create("refs/heads/main", "x"),
        Err(RefError::Conflict { .. })
    ));
    let freed = store.delete("refs/heads/main", 3).unwrap();
    assert_eq!(freed.target, "c7a1");
    assert!(store.get("refs/heads/main").unwrap().is_none());
}
