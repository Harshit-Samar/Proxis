//! Store-level benchmarks: chunking throughput, object latency, ref
//! compare-and-swap under contention, and sweep scaling.
//!
//! Build released -- BLAKE3 and the gear hash are 10-50x slower unoptimized:
//!     cargo build --release && ./target/release/proxis-bench [--md FILE]
//!
//! Data is pseudo-random (incompressible), the pessimistic case for dedup: no
//! accidental sharing inflates the numbers.

use std::io::Cursor;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime};

use proxis_store::{blob, refs::RefStore, Cas};

const MIB: usize = 1024 * 1024;

fn pseudo_random(seed: u64, n: usize) -> Vec<u8> {
    let mut s = seed | 1;
    let mut v = Vec::with_capacity(n);
    for _ in 0..n {
        s ^= s << 13;
        s ^= s >> 7;
        s ^= s << 17;
        v.push((s >> 33) as u8);
    }
    v
}

fn tmpdir(tag: &str) -> std::path::PathBuf {
    let d = std::env::temp_dir().join(format!("proxis-bench-{tag}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&d);
    d
}

fn pct(sorted: &[Duration], p: f64) -> Duration {
    if sorted.is_empty() {
        return Duration::ZERO;
    }
    let idx = ((sorted.len() - 1) as f64 * p).round() as usize;
    sorted[idx]
}

fn us(d: Duration) -> f64 {
    d.as_secs_f64() * 1e6
}

/// Collected rows, also emitted as markdown for the report.
struct Report {
    lines: Vec<String>,
}

impl Report {
    fn new() -> Self {
        Report { lines: Vec::new() }
    }
    fn section(&mut self, title: &str, cols: &[&str]) {
        println!("\n\x1b[1m{title}\x1b[0m");
        self.lines.push(String::new());
        self.lines.push(format!("### {title}\n"));
        self.lines.push(format!("| {} |", cols.join(" | ")));
        self.lines
            .push(format!("|{}|", cols.iter().map(|_| "---").collect::<Vec<_>>().join("|")));
    }
    fn row(&mut self, cells: &[String]) {
        println!("  {}", cells.join("   "));
        self.lines.push(format!("| {} |", cells.join(" | ")));
    }
    fn note(&mut self, text: &str) {
        println!("  \x1b[2m{text}\x1b[0m");
        self.lines.push(String::new());
        self.lines.push(format!("_{text}_"));
    }
}

// ── 1. chunking + store throughput ──────────────────────────────────────────
fn bench_throughput(r: &mut Report) {
    r.section(
        "Chunk + store throughput (cold write, then identical rewrite)",
        &["payload", "cold write", "throughput", "rewrite (all dedup)", "throughput"],
    );
    for mb in [64usize, 256] {
        let cas = Cas::open(tmpdir(&format!("tp{mb}"))).unwrap();
        let data = pseudo_random(7 + mb as u64, mb * MIB);

        let t = Instant::now();
        let (id, _) = blob::write(&cas, Cursor::new(&data)).unwrap();
        let cold = t.elapsed();

        let t = Instant::now();
        let (id2, _) = blob::write(&cas, Cursor::new(&data)).unwrap();
        let warm = t.elapsed();
        assert_eq!(id, id2, "identical bytes must yield the same id");

        let mbps = |d: Duration| mb as f64 / d.as_secs_f64();
        r.row(&[
            format!("{mb} MiB"),
            format!("{:.2} s", cold.as_secs_f64()),
            format!("{:.0} MB/s", mbps(cold)),
            format!("{:.2} s", warm.as_secs_f64()),
            format!("{:.0} MB/s", mbps(warm)),
        ]);
    }
    r.note("Cold = FastCDC boundaries + BLAKE3 per chunk + fsync-free atomic writes. \
            Rewrite still hashes every byte but stores nothing: dedup is a write-path saving, not a read of the old data.");
}


// ── 2. sub-file edit cost ───────────────────────────────────────────────────
fn bench_edit_cost(r: &mut Report) {
    r.section(
        "Cost of editing part of a large file",
        &["file", "edit", "new bytes stored", "vs whole-file store"],
    );
    for (mb, edit_kb) in [(64usize, 64usize), (64, 1024), (256, 1024)] {
        let cas = Cas::open(tmpdir(&format!("edit{mb}-{edit_kb}"))).unwrap();
        let data = pseudo_random(11 + mb as u64, mb * MIB);
        blob::write(&cas, Cursor::new(&data)).unwrap();
        let before = cas.total_bytes();

        let mut edited = data.clone();
        let mid = edited.len() / 2;
        for (i, b) in edited[mid..mid + edit_kb * 1024].iter_mut().enumerate() {
            *b = (i as u8) ^ 0xA5;
        }
        blob::write(&cas, Cursor::new(&edited)).unwrap();
        let added = cas.total_bytes() - before;

        r.row(&[
            format!("{mb} MiB"),
            format!("{edit_kb} KiB"),
            format!("{:.2} MiB", added as f64 / MIB as f64),
            format!("{:.1}x cheaper", (mb * MIB) as f64 / added as f64),
        ]);
    }
    r.note("Content-defined boundaries mean the modified stream re-synchronizes with the original \
            within a chunk or two of the edit; git and git-LFS store a whole new copy in every row above.");
}

// ── 3. object latency ───────────────────────────────────────────────────────
fn bench_object_latency(r: &mut Report) {
    r.section(
        "Single-object latency (4 KiB objects, 2,000 ops)",
        &["operation", "p50", "p99", "ops/sec"],
    );
    let cas = Cas::open(tmpdir("obj")).unwrap();
    let n = 2_000;
    let payloads: Vec<Vec<u8>> = (0..n).map(|i| pseudo_random(i as u64 + 1, 4096)).collect();

    let mut put = Vec::with_capacity(n);
    let mut hashes = Vec::with_capacity(n);
    for p in &payloads {
        let t = Instant::now();
        let h = cas.put(p).unwrap();
        put.push(t.elapsed());
        hashes.push(h);
    }
    let mut get = Vec::with_capacity(n);
    for h in &hashes {
        let t = Instant::now();
        let _ = cas.get(h).unwrap();
        get.push(t.elapsed());
    }
    let mut getv = Vec::with_capacity(n);
    for h in &hashes {
        let t = Instant::now();
        let _ = cas.get_verified(h).unwrap();
        getv.push(t.elapsed());
    }

    for (name, mut v) in [("put", put), ("get", get), ("get_verified", getv)] {
        v.sort();
        let total: Duration = v.iter().sum();
        r.row(&[
            name.to_string(),
            format!("{:.0} us", us(pct(&v, 0.50))),
            format!("{:.0} us", us(pct(&v, 0.99))),
            format!("{:.0}", n as f64 / total.as_secs_f64()),
        ]);
    }
    r.note("get_verified re-hashes the bytes on every read -- the integrity guarantee's actual price.");
}

// ── 4. ref compare-and-swap, single + contended ─────────────────────────────
fn bench_refs(r: &mut Report) {
    r.section(
        "Ref compare-and-swap (the only coordinated write)",
        &["scenario", "p50", "p99", "successful writes/sec"],
    );
    let store = RefStore::open(tmpdir("refs")).unwrap();
    store.create("refs/heads/main", "0000").unwrap();
    let n = 1_000u64;
    let mut lat = Vec::with_capacity(n as usize);
    let mut gen = 1u64;
    for i in 0..n {
        let t = Instant::now();
        gen = store
            .compare_and_set("refs/heads/main", gen, &format!("c{i:04}"))
            .unwrap();
        lat.push(t.elapsed());
    }
    lat.sort();
    let total: Duration = lat.iter().sum();
    r.row(&[
        "uncontended (1 writer)".to_string(),
        format!("{:.0} us", us(pct(&lat, 0.50))),
        format!("{:.0} us", us(pct(&lat, 0.99))),
        format!("{:.0}", n as f64 / total.as_secs_f64()),
    ]);

    // Contended: N threads racing on ONE ref. Correctness assertion included --
    // every accepted write must advance the generation by exactly one.
    let threads = 8usize;
    let attempts = 400usize;
    let store = Arc::new(RefStore::open(tmpdir("refs-race")).unwrap());
    store.create("refs/heads/main", "0000").unwrap();
    let ok = Arc::new(AtomicU64::new(0));
    let rejected = Arc::new(AtomicU64::new(0));

    let t = Instant::now();
    let mut handles = Vec::new();
    for th in 0..threads {
        let store = Arc::clone(&store);
        let ok = Arc::clone(&ok);
        let rejected = Arc::clone(&rejected);
        handles.push(std::thread::spawn(move || {
            for i in 0..attempts {
                let cur = store.get("refs/heads/main").unwrap().unwrap();
                match store.compare_and_set("refs/heads/main", cur.generation, &format!("t{th}-{i}"))
                {
                    Ok(_) => ok.fetch_add(1, Ordering::Relaxed),
                    Err(_) => rejected.fetch_add(1, Ordering::Relaxed),
                };
            }
        }));
    }
    for h in handles {
        h.join().unwrap();
    }
    let elapsed = t.elapsed();

    let accepted = ok.load(Ordering::Relaxed);
    let lost = rejected.load(Ordering::Relaxed);
    let final_gen = store.get("refs/heads/main").unwrap().unwrap().generation;
    assert_eq!(
        final_gen,
        accepted + 1,
        "LOST UPDATE: generation {final_gen} != accepted {accepted} + 1"
    );

    r.row(&[
        format!("contended ({threads} threads x {attempts})"),
        "-".to_string(),
        "-".to_string(),
        format!("{:.0}", accepted as f64 / elapsed.as_secs_f64()),
    ]);
    r.note(&format!(
        "Contention check: {threads} threads made {} attempts on ONE ref -- {accepted} accepted, {lost} \
         cleanly rejected, final generation {final_gen} = accepted + 1. Zero lost updates (asserted, \
         not observed): a rejected writer is told the world moved and retries.",
        threads * attempts
    ));
}

// ── 5. sweep scaling ────────────────────────────────────────────────────────
fn bench_sweep(r: &mut Report) {
    r.section(
        "Garbage collection sweep (scan + delete unreachable)",
        &["objects in store", "retained", "sweep time", "objects/sec"],
    );
    for n in [2_000usize, 20_000] {
        let cas = Cas::open(tmpdir(&format!("gc{n}"))).unwrap();
        let mut keep = std::collections::HashSet::new();
        let mut all = std::collections::HashSet::new();
        for i in 0..n {
            // Embed the index so every object is genuinely distinct -- otherwise
            // dedup silently collapses the corpus and the scaling number lies.
            let mut payload = pseudo_random(i as u64 + 3, 256);
            payload[..8].copy_from_slice(&(i as u64).to_le_bytes());
            let h = cas.put(&payload).unwrap();
            all.insert(h);
            if i % 2 == 0 {
                keep.insert(h);
            }
        }
        assert_eq!(all.len(), n, "bench data was not distinct");
        let t = Instant::now();
        let (deleted, _freed) = cas
            .sweep(SystemTime::now(), |h| keep.contains(h))
            .unwrap();
        let el = t.elapsed();
        r.row(&[
            format!("{n}"),
            format!("{}", keep.len()),
            format!("{:.0} ms", el.as_secs_f64() * 1e3),
            format!("{:.0}", n as f64 / el.as_secs_f64()),
        ]);
        assert_eq!(deleted, all.len() - keep.len(), "sweep deleted the wrong count");
    }
    r.note("Sweep cost is proportional to the corpus, not to what is being deleted -- so it runs \
            periodically in the background, not on the path of a branch discard.");
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let md_out = args.iter().position(|a| a == "--md").and_then(|i| args.get(i + 1)).cloned();

    println!("\x1b[1mProxis store benchmarks\x1b[0m");
    println!(
        "  {} | {} threads available",
        if cfg!(debug_assertions) {
            "\x1b[31mDEBUG BUILD -- numbers are meaningless, rebuild with --release\x1b[0m"
        } else {
            "release build"
        },
        std::thread::available_parallelism().map(|n| n.get()).unwrap_or(0)
    );

    let mut r = Report::new();
    bench_throughput(&mut r);
    bench_edit_cost(&mut r);
    bench_object_latency(&mut r);
    bench_refs(&mut r);
    bench_sweep(&mut r);
    println!();

    if let Some(path) = md_out {
        std::fs::write(&path, r.lines.join("\n") + "\n").unwrap();
        println!("wrote {path}");
    }
}
