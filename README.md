# Proxis

**A version control system for RL environments** — a custom [Jujutsu (`jj`)](https://github.com/jj-vcs/jj)
storage backend over a content-addressed, chunk-deduplicated object store.

Agents keep using ordinary `jj`. Underneath, every version is stored once by the hash of its
bytes, large files are split into reusable chunks, and forking an environment costs a database
row instead of a copy. It replaces GitHub as the system of record for RL environments: no API
rate limits, real sub-file deduplication for large artifacts, reading one file without cloning,
one central build pipeline instead of a per-repository Action, and scoped access tokens.

```bash
cargo test --workspace     # 9 tests
cargo build                # builds jj-proxis and proxis
./demo-brief.sh            # end-to-end walkthrough of every capability
```

---

## The idea

Everything in the system is one of two things:

- **Immutable content** — chunks, files, directories, commits — each named by the **BLAKE3 hash
  of its own bytes**. Written once, never modified. Huge, and shared and cacheable for free.
- **Mutable names** — environments and refs (`main → commit`). Tiny, and the only thing that
  needs coordination.

Keeping them apart is what makes the system cheap: content never changes, so it deduplicates and
caches with no coordination; only the small name side needs careful "who wrote first" logic.

**Object model** — git's shape, with one layer added:

```
git:    commit → tree → blob            blob = the whole file's bytes
Proxis: commit → tree → blob → chunk    blob = a list of chunk hashes
```

That extra `chunk` layer is what lets a small edit to a 40 GB file re-store only the changed
chunk. Chunk boundaries are content-defined (FastCDC), so an edit shifts only the chunk it lands
in — the stream re-synchronizes with the original within a chunk or two.

## Layout

```
crates/store/     proxis-store     content plane: CAS (BLAKE3), FastCDC chunking,
                                   blob manifests, generation-checked refs, GC sweep
crates/backend/   proxis-backend   implements jj-lib 0.44's Backend trait;
                                   read-at-a-commit, tree diff, GC mark
crates/cli/       proxis-cli       the `jj-proxis` binary (the jj client)
crates/control/   proxis-control   the `proxis` binary: environments, refs, fork,
                                   read-without-clone, events, build worker, GC, auth
```

- **`jj-proxis`** is unmodified `jj` with our storage. `jj-proxis init` creates a repo whose
  commit store is Proxis; every other command is jj's own.
- **`proxis`** is the control plane over the shared store: `cat` (read a file, no clone), `fork`,
  `diff`, `revert`, `log`, `build`, `events`, `gc`, `token`, `stats`.
- **One shared store** (`PROXIS_CAS`) holds every environment's objects, so forks are free and
  deduplication is global.

## Capabilities

| Capability | How it works | Code |
|---|---|---|
| Version environments (commit, history, diff, revert) | commits are full snapshots over shared content; history, diff and revert are pointer walks | `backend/read.rs`, `control/lib.rs` |
| Branching and forking (permanent + ephemeral) | fork copies ref rows and zero bytes; ephemeral branches carry a TTL | `control/lib.rs` |
| Discarding a branch frees its storage | reachability mark-and-sweep reclaims only unreferenced objects | `backend/gc.rs`, `store/cas.rs` |
| Large artifacts | content-defined chunking; a version contains its bytes | `store/chunking.rs`, `store/blob.rs` |
| Editing part of a big file ≠ re-storing it | only changed chunks are new | `store/chunking.rs` |
| Read a file at scale, no clone | resolve ref → walk the tree by hash → stream one file's chunks | `backend/read.rs`, `control/lib.rs` |
| Multi-container | compose files and image layers stored as content, digests pinned | `backend/serial.rs` |
| Scoped authorization | capability tokens: environment glob × operations | `control/lib.rs` |
| Build and sync | append-only event log → cursor-driven worker → notes keyed by commit | `control/lib.rs` |
| Concurrent automations | generation-based compare-and-swap on refs; idempotency keys | `store/refs.rs` |
| Deduplication | content addressing (global) + sub-file chunking | `store/cas.rs`, `store/chunking.rs` |
| Integrity | every read re-hashes and refuses a mismatch | `store/cas.rs` |
| Native for agents | a jj storage backend — agents run unmodified `jj` | `backend/lib.rs`, `cli/main.rs` |

## Try it

```bash
cargo build
export PROXIS_CAS=$PWD/store PROXIS_CONTROL=$PWD/control

./target/debug/jj-proxis init /tmp/env           # a jj repo backed by Proxis
cd /tmp/env && echo 'revision = 1' > task.toml
./target/debug/jj-proxis commit -m v1
COMMIT=$(./target/debug/jj-proxis log --no-graph -r @- -T commit_id)

cd -                                             # publish it
./target/debug/proxis env create envs/demo
./target/debug/proxis ref set envs/demo refs/heads/main "$COMMIT"

./target/debug/proxis cat envs/demo refs/heads/main task.toml   # read, no clone
./target/debug/proxis fork envs/demo envs/demo-fork             # 0 bytes copied
./target/debug/proxis stats                                     # dedup ratio
```

## Demos

Each is self-contained and runs against a real store; none of the numbers they print are
hard-coded.

```bash
./demo-brief.sh          # the scenario end to end: a 20-task environment catalog, iterated by
                         # automation, forked, A/B tested and graded, with real git measured
                         # alongside and a closing scoreboard
./demo-guided.sh         # step-by-step walkthrough of every capability
./demo-interactive.sh    # menu-driven visual demo: animated dedup bars, chunk maps, scoreboard
python3 demo-ui/server.py     # web console on localhost:7777; every button runs the real binaries
./swe-demo/setup.sh && ./swe-demo/showcase.sh  # every requirement demonstrated on ONE real RL
                                               # environment: a genuine fastapi/fastapi bug
./swe-demo/rollout.sh                          # the same task attempted by a coding agent, graded for real
./agent-demo/setup.sh    # hand agent-demo/TASK.md to an agent and watch it operate Proxis
```

`swe-demo/` is the most complete example: it packages a genuine
[FastAPI bug](https://github.com/fastapi/fastapi/pull/14786) as an RL environment the way
SWE-bench builds instances (the parent commit is the environment, the fix commit's tests are the
verifier, its source change is withheld), lets an agent attempt it, and grades the result by
running the real test suite — pinning the reward to the commit hash that earned it. See
[`swe-demo/README.md`](swe-demo/README.md).

## Benchmarks

```bash
cargo build --release
./target/release/proxis-bench    # store internals
./bench-scale.sh                 # scaling against real git
```

Reading one file costs the same whether the environment is 16 MB or 256 MB, because it resolves a
ref and walks the tree by hash; git must materialize the repository first:

| environment | Proxis: read one file | git: clone + read |
|---|---|---|
| 16 MB | 3 ms | 65 ms |
| 64 MB | 3 ms | 195 ms |
| 256 MB | 3 ms | 784 ms |

Also measured: ~400 MB/s chunk-and-store throughput; editing 1 MB inside a 256 MB file stores
1.88 MB; and 8 threads contending on one ref produce zero lost updates (asserted, not observed).

## Status and limits

Built and tested: the content plane (CAS, FastCDC chunking, generation-checked refs, GC), the jj
backend against jj-lib 0.44's `Backend` trait, the `jj-proxis` binary, and the control plane
(environments, refs, fork, read-without-clone, diff, revert, events, build worker, notes,
idempotency, integrity verification, scoped tokens, corpus GC).

This is a correct single-node implementation with production seams, not a distributed system.
The parts deliberately left as seams:

- **Refs** are file-backed and single-writer (~1,900 writes/sec, measured) — they belong in a
  SQL or key-value store. `RefStore::compare_and_set` already has the shape of a conditional
  update, and it is the system's narrowest point.
- **Content** lives on local disk; `Cas` (`put`/`get`/`has`/`sweep`) is the single seam an S3
  backend would slot behind.
- **GC** relies on a `--keep-newer` grace window rather than a write barrier, and its sweep cost
  grows faster than linearly with corpus size.
- **jj 0.44 is pinned** and pre-1.0, so the `Backend` trait may change. `proxis-store` has no jj
  dependency at all, so if the trait becomes untenable the storage engine survives and only the
  adapter is rewritten.
