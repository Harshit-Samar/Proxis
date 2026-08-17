//! Proxis control plane -- the mutable half. The content plane and jj backend
//! hold immutable objects in one shared store; this crate tracks which
//! environments exist and where their refs point, and adds the operations that
//! make it a system: read-a-file-without-cloning, fork, an event stream, notes,
//! reachability GC, and scoped-token authorization. State is file-backed here;
//! a production deployment reimplements it over a partitioned SQL/KV store.

use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use jj_lib::backend::CommitId;
use jj_lib::object_id::ObjectId;

use proxis_backend::read as objread;
use proxis_store::{Cas, RefStore};

pub use proxis_backend::read::{Change, ChangeKind, Entry, Kind};

const REF_SEP: char = '\n';

fn ioerr(kind: io::ErrorKind, msg: impl Into<String>) -> io::Error {
    io::Error::new(kind, msg.into())
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

// --- data records -----------------------------------------------------------

/// An environment: a named unit Proxis versions.
#[derive(Debug, Clone)]
pub struct EnvInfo {
    pub name: String,
    pub forked_from: Option<String>,
    pub created_at: u64,
    /// Set on ephemeral A/B branches; `None` is permanent.
    pub expires_at: Option<u64>,
}

/// One entry in the append-only push log.
#[derive(Debug, Clone)]
pub struct Event {
    pub id: u64,
    pub ts: u64,
    pub env: String,
    pub kind: String,
    pub reff: String,
    pub old: String,
    pub new: String,
    pub token: String,
}

/// A readable snapshot of the store (see `Control::stats`).
#[derive(Debug, Clone)]
pub struct Stats {
    pub environments: usize,
    pub refs: usize,
    pub objects: usize,
    pub physical_bytes: u64,
    pub logical_bytes: u64,
}

/// A resolved token and the operations it may perform where.
#[derive(Debug, Clone)]
pub struct Principal {
    pub id: String,
    pub name: String,
    pub scopes: Vec<(String, Vec<String>)>,
}

impl Principal {
    pub fn allows(&self, env: &str, op: &str) -> bool {
        self.scopes.iter().any(|(glob, ops)| {
            (ops.iter().any(|o| o == op) || ops.iter().any(|o| o == "admin"))
                && glob_match(glob, env)
        })
    }
}

// --- the control plane ------------------------------------------------------

pub struct Control {
    root: PathBuf,
    refs: RefStore,
    cas: Cas,
}

impl Control {
    /// Open (creating if needed) a control plane at `root`, over the shared
    /// content store at `cas_root`.
    pub fn open(root: impl AsRef<Path>, cas_root: impl AsRef<Path>) -> io::Result<Self> {
        let root = root.as_ref().to_path_buf();
        fs::create_dir_all(root.join("envs"))?;
        fs::create_dir_all(root.join("tokens"))?;
        fs::create_dir_all(root.join("notes"))?;
        fs::create_dir_all(root.join("idem"))?;
        let refs = RefStore::open(&root)?;
        let cas = Cas::open(cas_root)?;
        Ok(Self { root, refs, cas })
    }

    // -- environments --------------------------------------------------------

    fn env_path(&self, name: &str) -> PathBuf {
        self.root.join("envs").join(hex::encode(name.as_bytes()))
    }

    pub fn env_exists(&self, name: &str) -> bool {
        self.env_path(name).exists()
    }

    pub fn env_create(
        &self,
        name: &str,
        forked_from: Option<&str>,
        expires_at: Option<u64>,
    ) -> io::Result<()> {
        if self.env_exists(name) {
            return Err(ioerr(io::ErrorKind::AlreadyExists, format!("env '{name}' exists")));
        }
        let line = format!(
            "{}\t{}\t{}",
            forked_from.unwrap_or(""),
            now_secs(),
            expires_at.map(|e| e.to_string()).unwrap_or_default(),
        );
        fs::write(self.env_path(name), line)
    }

    pub fn env_get(&self, name: &str) -> io::Result<EnvInfo> {
        let text = fs::read_to_string(self.env_path(name))
            .map_err(|_| ioerr(io::ErrorKind::NotFound, format!("no env '{name}'")))?;
        let parts: Vec<&str> = text.split('\t').collect();
        Ok(EnvInfo {
            name: name.to_string(),
            forked_from: parts.first().filter(|s| !s.is_empty()).map(|s| s.to_string()),
            created_at: parts.get(1).and_then(|s| s.parse().ok()).unwrap_or(0),
            expires_at: parts.get(2).and_then(|s| s.parse().ok()),
        })
    }

    pub fn env_list(&self) -> io::Result<Vec<EnvInfo>> {
        let mut out = Vec::new();
        for entry in fs::read_dir(self.root.join("envs"))? {
            let entry = entry?;
            if let Some(name) = hex::decode(entry.file_name().to_string_lossy().as_bytes())
                .ok()
                .and_then(|b| String::from_utf8(b).ok())
            {
                if let Ok(info) = self.env_get(&name) {
                    out.push(info);
                }
            }
        }
        out.sort_by(|a, b| a.name.cmp(&b.name));
        Ok(out)
    }

    fn env_delete(&self, name: &str) -> io::Result<()> {
        for (refname, val) in self.ref_list(name)? {
            let _ = self.refs.delete(&ref_key(name, &refname), val.generation);
        }
        fs::remove_file(self.env_path(name))
    }

    // -- refs ----------------------------------------------------------------

    pub fn ref_get(&self, env: &str, refname: &str) -> io::Result<Option<proxis_store::RefVal>> {
        self.refs.get(&ref_key(env, refname))
    }

    pub fn ref_list(&self, env: &str) -> io::Result<Vec<(String, proxis_store::RefVal)>> {
        let prefix = format!("{env}{REF_SEP}");
        let mut out = Vec::new();
        for (key, val) in self.refs.list()? {
            if let Some(rest) = key.strip_prefix(&prefix) {
                out.push((rest.to_string(), val));
            }
        }
        Ok(out)
    }

    /// Point a ref at a commit (creating it if new); the commit must exist in the
    /// store. `expected_generation` makes it a compare-and-swap (a stale racing
    /// writer gets a conflict); `idempotency_key` makes a retried request a no-op.
    pub fn ref_set(
        &self,
        env: &str,
        refname: &str,
        commit_hex: &str,
        token: &str,
        expected_generation: Option<u64>,
        idempotency_key: Option<&str>,
    ) -> io::Result<u64> {
        self.set_ref(env, refname, commit_hex, token, expected_generation, idempotency_key, None)
    }

    /// Move a ref back to an earlier commit. Because every commit is a complete
    /// snapshot, going back is a pointer assignment -- no content moves.
    pub fn revert(&self, env: &str, refname: &str, commit_hex: &str, token: &str) -> io::Result<u64> {
        self.set_ref(env, refname, commit_hex, token, None, None, Some("revert"))
    }

    fn set_ref(
        &self,
        env: &str,
        refname: &str,
        commit_hex: &str,
        token: &str,
        expected_generation: Option<u64>,
        idempotency_key: Option<&str>,
        kind_override: Option<&str>,
    ) -> io::Result<u64> {
        if let Some(key) = idempotency_key {
            if let Some(prior) = self.idem_lookup(key)? {
                return Ok(prior); // a retry: return the original result, no new effect
            }
        }
        if !self.env_exists(env) {
            return Err(ioerr(io::ErrorKind::NotFound, format!("no env '{env}'")));
        }
        let commit = parse_commit(commit_hex)?;
        // The commit must be readable in the shared store before a ref may name
        // it -- never advertise an object we do not hold.
        objread::commit_summary(&self.cas, &commit)
            .map_err(|e| ioerr(io::ErrorKind::NotFound, format!("commit not in store: {e}")))?;

        let key = ref_key(env, refname);
        let previous = self.refs.get(&key)?;
        let old = previous.as_ref().map(|v| v.target.clone()).unwrap_or_default();
        let (gen, default_kind) = match (expected_generation, &previous) {
            (Some(g), _) => (self.refs.compare_and_set(&key, g, commit_hex).map_err(refio)?, "push"),
            (None, None) => (self.refs.create(&key, commit_hex).map_err(refio)?, "branch_create"),
            (None, Some(val)) => (
                self.refs.compare_and_set(&key, val.generation, commit_hex).map_err(refio)?,
                "push",
            ),
        };
        self.append_event(env, kind_override.unwrap_or(default_kind), refname, &old, commit_hex, token)?;
        if let Some(key) = idempotency_key {
            self.idem_store(key, gen)?;
        }
        Ok(gen)
    }

    fn idem_path(&self, key: &str) -> PathBuf {
        self.root
            .join("idem")
            .join(hex::encode(blake3::hash(key.as_bytes()).as_bytes()))
    }

    fn idem_lookup(&self, key: &str) -> io::Result<Option<u64>> {
        match fs::read_to_string(self.idem_path(key)) {
            Ok(s) => Ok(s.trim().parse().ok()),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e),
        }
    }

    fn idem_store(&self, key: &str, gen: u64) -> io::Result<()> {
        fs::write(self.idem_path(key), gen.to_string())
    }

    // -- fork ----------------------------------------------------------------

    /// Fork `src` into `dst`: a new environment whose refs point at the same
    /// commits. Copies ref rows and no objects.
    pub fn fork(
        &self,
        src: &str,
        dst: &str,
        expires_at: Option<u64>,
        token: &str,
    ) -> io::Result<()> {
        if !self.env_exists(src) {
            return Err(ioerr(io::ErrorKind::NotFound, format!("no env '{src}'")));
        }
        self.env_create(dst, Some(src), expires_at)?;
        for (refname, val) in self.ref_list(src)? {
            self.refs
                .create(&ref_key(dst, &refname), &val.target)
                .map_err(refio)?;
        }
        self.append_event(dst, "fork", "", "", src, token)?;
        Ok(())
    }

    /// Delete ephemeral environments whose TTL has passed. Returns their names.
    pub fn expire(&self, now: u64) -> io::Result<Vec<String>> {
        let mut expired = Vec::new();
        for info in self.env_list()? {
            if info.expires_at.is_some_and(|e| e <= now) {
                self.env_delete(&info.name)?;
                expired.push(info.name);
            }
        }
        Ok(expired)
    }

    // -- read at scale -------------------------------------------------------

    /// Resolve a spec to a commit: either a raw 64-hex commit id, or a ref name
    /// in `env`. Letting reads name a commit directly is what makes diffing two
    /// arbitrary versions and reverting to an old one straightforward.
    /// Every commit reachable from `env`'s refs, or from the refs of any
    /// environment it was forked from. A fork inherits its parent's history, so
    /// its lineage is legitimately visible to it; anything else is not.
    fn reachable_for_env(&self, env: &str, target: &CommitId) -> io::Result<bool> {
        let mut roots: Vec<CommitId> = Vec::new();
        let mut lineage = Some(env.to_string());
        let mut hops = 0;
        while let Some(name) = lineage.take() {
            for (_, val) in self.ref_list(&name).unwrap_or_default() {
                if let Ok(c) = parse_commit(&val.target) {
                    roots.push(c);
                }
            }
            hops += 1;
            if hops > 64 {
                break; // defensive: never loop on a malformed fork chain
            }
            lineage = self.env_get(&name).ok().and_then(|e| e.forked_from);
        }

        let mut seen: std::collections::HashSet<Vec<u8>> = std::collections::HashSet::new();
        while let Some(commit) = roots.pop() {
            if &commit == target {
                return Ok(true);
            }
            if !seen.insert(commit.as_bytes().to_vec()) {
                continue;
            }
            if let Ok(summary) = objread::commit_summary(&self.cas, &commit) {
                roots.extend(summary.parents);
            }
        }
        Ok(false)
    }

    fn resolve_spec(&self, env: &str, spec: &str) -> io::Result<CommitId> {
        if spec.len() == 64 && spec.bytes().all(|b| b.is_ascii_hexdigit()) {
            let commit = parse_commit(spec)?;
            objread::commit_summary(&self.cas, &commit)
                .map_err(|_| ioerr(io::ErrorKind::NotFound, format!("no commit {spec} in store")))?;
            // Existing in the store is not enough. Without this check a caller
            // authorized for one environment could read any other environment's
            // content just by naming its commit hash.
            if !self.reachable_for_env(env, &commit)? {
                return Err(ioerr(
                    io::ErrorKind::PermissionDenied,
                    format!("commit {spec} is not reachable from '{env}'"),
                ));
            }
            return Ok(commit);
        }
        let val = self
            .ref_get(env, spec)?
            .ok_or_else(|| ioerr(io::ErrorKind::NotFound, format!("no ref '{spec}' in '{env}'")))?;
        parse_commit(&val.target)
    }

    /// Read one file at `path` in `env`'s `spec` (ref or commit) -- no clone.
    pub fn read_file(&self, env: &str, spec: &str, path: &str) -> io::Result<Vec<u8>> {
        let commit = self.resolve_spec(env, spec)?;
        objread::read_file_at(&self.cas, &commit, path)
            .map_err(|e| ioerr(io::ErrorKind::Other, e.to_string()))
    }

    /// List a directory at `env`'s `spec`.
    pub fn list_dir(&self, env: &str, spec: &str, path: &str) -> io::Result<Vec<Entry>> {
        let commit = self.resolve_spec(env, spec)?;
        objread::list_dir_at(&self.cas, &commit, path)
            .map_err(|e| ioerr(io::ErrorKind::Other, e.to_string()))
    }

    /// Compare two versions (each a ref or commit) and return the changed paths.
    pub fn diff(&self, env: &str, from: &str, to: &str) -> io::Result<Vec<objread::Change>> {
        let a = self.resolve_spec(env, from)?;
        let b = self.resolve_spec(env, to)?;
        objread::diff(&self.cas, &a, &b).map_err(|e| ioerr(io::ErrorKind::Other, e.to_string()))
    }

    /// Walk a ref's history (newest first): (commit_hex, description).
    pub fn log(&self, env: &str, refname: &str, limit: usize) -> io::Result<Vec<(String, String)>> {
        let mut out = Vec::new();
        let mut stack = vec![self.resolve_spec(env, refname)?];
        let zero = [0u8; 32];
        let mut seen = std::collections::HashSet::new();
        while let Some(commit) = stack.pop() {
            if out.len() >= limit {
                break;
            }
            if commit.as_bytes() == zero || !seen.insert(commit.hex()) {
                continue;
            }
            let summary = objread::commit_summary(&self.cas, &commit)
                .map_err(|e| ioerr(io::ErrorKind::Other, e.to_string()))?;
            out.push((commit.hex(), summary.description));
            stack.extend(summary.parents);
        }
        Ok(out)
    }

    // -- events --------------------------------------------------------------

    fn append_event(
        &self,
        env: &str,
        kind: &str,
        reff: &str,
        old: &str,
        new: &str,
        token: &str,
    ) -> io::Result<()> {
        let seq_path = self.root.join("events.seq");
        let id = fs::read_to_string(&seq_path)
            .ok()
            .and_then(|s| s.trim().parse::<u64>().ok())
            .unwrap_or(0)
            + 1;
        fs::write(&seq_path, id.to_string())?;
        let line = format!(
            "{id}\t{}\t{env}\t{kind}\t{reff}\t{old}\t{new}\t{token}\n",
            now_secs()
        );
        let mut file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.root.join("events.log"))?;
        file.write_all(line.as_bytes())
    }

    pub fn events(&self, since: u64) -> io::Result<Vec<Event>> {
        let text = match fs::read_to_string(self.root.join("events.log")) {
            Ok(t) => t,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(vec![]),
            Err(e) => return Err(e),
        };
        let mut out = Vec::new();
        for line in text.lines() {
            let f: Vec<&str> = line.split('\t').collect();
            if f.len() < 8 {
                continue;
            }
            let id = f[0].parse().unwrap_or(0);
            if id <= since {
                continue;
            }
            out.push(Event {
                id,
                ts: f[1].parse().unwrap_or(0),
                env: f[2].into(),
                kind: f[3].into(),
                reff: f[4].into(),
                old: f[5].into(),
                new: f[6].into(),
                token: f[7].into(),
            });
        }
        Ok(out)
    }

    // -- notes: facts about a commit, without rewriting it -------------------

    fn notes_dir(&self, commit_hex: &str) -> PathBuf {
        self.root.join("notes").join(commit_hex)
    }

    /// Attach a namespaced note (build result, QA verdict, sync record) to the
    /// commit `env`'s `spec` resolves to. Notes live outside the commit, since a
    /// commit's identity is its content hash.
    pub fn note_put(&self, env: &str, spec: &str, namespace: &str, payload: &str) -> io::Result<String> {
        let commit = self.resolve_spec(env, spec)?.hex();
        let dir = self.notes_dir(&commit);
        fs::create_dir_all(&dir)?;
        fs::write(dir.join(hex::encode(namespace.as_bytes())), payload)?;
        Ok(commit)
    }

    fn note_get(&self, commit_hex: &str, namespace: &str) -> io::Result<Option<String>> {
        match fs::read_to_string(self.notes_dir(commit_hex).join(hex::encode(namespace.as_bytes()))) {
            Ok(s) => Ok(Some(s)),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e),
        }
    }

    /// All notes on the commit `env`'s `spec` resolves to: (namespace, payload).
    pub fn notes_at(&self, env: &str, spec: &str) -> io::Result<Vec<(String, String)>> {
        let commit = self.resolve_spec(env, spec)?.hex();
        let mut out = Vec::new();
        if let Ok(entries) = fs::read_dir(self.notes_dir(&commit)) {
            for entry in entries.flatten() {
                if let Some(ns) = hex::decode(entry.file_name().to_string_lossy().as_bytes())
                    .ok()
                    .and_then(|b| String::from_utf8(b).ok())
                {
                    if let Ok(payload) = fs::read_to_string(entry.path()) {
                        out.push((ns, payload));
                    }
                }
            }
        }
        out.sort();
        Ok(out)
    }

    // -- build & sync: one pipeline, driven by events ------------------------

    /// One pass of the build-and-sync worker: consume push events since the last
    /// cursor, materialize each new commit, and record `build`/`sync` notes.
    /// Keyed by commit, so an already-built commit is skipped (effectively
    /// exactly-once). Returns `(env, commit, built_now)` per event.
    pub fn build_pass(&self) -> io::Result<Vec<(String, String, bool)>> {
        let cursor_path = self.root.join("build.cursor");
        let cursor = fs::read_to_string(&cursor_path)
            .ok()
            .and_then(|s| s.trim().parse().ok())
            .unwrap_or(0u64);

        let mut results = Vec::new();
        let mut max = cursor;
        for event in self.events(cursor)? {
            max = event.id;
            if event.kind != "push" && event.kind != "branch_create" {
                continue;
            }
            let commit = event.new.clone();
            if self.note_get(&commit, "build")?.is_some() {
                results.push((event.env, commit, false)); // already built for this commit
                continue;
            }
            // "Build": materialize the version (proves it is readable from the
            // store) then record the outcome. A real worker builds the images
            // and syncs artifacts here; the trigger and bookkeeping are the part
            // Proxis owns.
            let parsed = parse_commit(&commit)?;
            objread::list_dir_at(&self.cas, &parsed, "")
                .map_err(|e| ioerr(io::ErrorKind::Other, e.to_string()))?;
            let ts = now_secs();
            self.note_put_raw(&commit, "build", &format!("{{\"status\":\"ok\",\"built_at\":{ts}}}"))?;
            self.note_put_raw(
                &commit,
                "sync",
                &format!("{{\"platform_id\":\"env-{}\",\"synced_at\":{ts}}}", &commit[..8]),
            )?;
            results.push((event.env, commit, true));
        }
        fs::write(&cursor_path, max.to_string())?;
        Ok(results)
    }

    fn note_put_raw(&self, commit_hex: &str, namespace: &str, payload: &str) -> io::Result<()> {
        let dir = self.notes_dir(commit_hex);
        fs::create_dir_all(&dir)?;
        fs::write(dir.join(hex::encode(namespace.as_bytes())), payload)
    }

    // -- aggregate stats (human-readable) ------------------------------------

    /// A snapshot of the store, for a readable overview instead of raw files.
    pub fn stats(&self) -> io::Result<Stats> {
        let environments = self.env_list()?.len();
        let refs = self.refs.list()?;
        let mut logical = 0u64;
        for (_key, val) in &refs {
            if let Ok(commit) = parse_commit(&val.target) {
                logical += objread::total_file_bytes(&self.cas, &commit).unwrap_or(0);
            }
        }
        Ok(Stats {
            environments,
            refs: refs.len(),
            objects: self.cas.object_count(),
            physical_bytes: self.cas.total_bytes(),
            logical_bytes: logical,
        })
    }

    // -- garbage collection --------------------------------------------------

    /// Collect everything not reachable from the union of all live refs.
    pub fn gc(&self, keep_newer: SystemTime) -> io::Result<proxis_backend::gc::GcStats> {
        let mut roots = Vec::new();
        for (_key, val) in self.refs.list()? {
            if let Ok(commit) = parse_commit(&val.target) {
                roots.push(commit);
            }
        }
        proxis_backend::gc::collect_garbage(&self.cas, &roots, keep_newer)
            .map_err(|e| ioerr(io::ErrorKind::Other, e.to_string()))
    }

    // -- authorization -------------------------------------------------------

    fn token_path(&self, hash: &str) -> PathBuf {
        self.root.join("tokens").join(hash)
    }

    /// Mint a token with the given scopes; returns the raw token (shown once).
    pub fn token_mint(&self, name: &str, scopes: &[(String, Vec<String>)]) -> io::Result<String> {
        let mut raw_bytes = [0u8; 24];
        fs::File::open("/dev/urandom")?.read_exact(&mut raw_bytes)?;
        let raw = format!("prx_{}", hex::encode(raw_bytes));
        let hash = hex::encode(blake3::hash(raw.as_bytes()).as_bytes());
        let mut body = format!("{name}\n");
        for (glob, ops) in scopes {
            body.push_str(&format!("{glob} {}\n", ops.join(",")));
        }
        fs::write(self.token_path(&hash), body)?;
        Ok(raw)
    }

    pub fn resolve_token(&self, raw: &str) -> io::Result<Option<Principal>> {
        let hash = hex::encode(blake3::hash(raw.as_bytes()).as_bytes());
        let text = match fs::read_to_string(self.token_path(&hash)) {
            Ok(t) => t,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e),
        };
        let mut lines = text.lines();
        let name = lines.next().unwrap_or("").to_string();
        let mut scopes = Vec::new();
        for line in lines {
            if let Some((glob, ops)) = line.split_once(' ') {
                scopes.push((
                    glob.to_string(),
                    ops.split(',').map(|s| s.to_string()).collect(),
                ));
            }
        }
        Ok(Some(Principal { id: hash, name, scopes }))
    }

    fn any_tokens_exist(&self) -> bool {
        fs::read_dir(self.root.join("tokens"))
            .map(|mut d| d.next().is_some())
            .unwrap_or(false)
    }

    /// Authorize an operation. Returns the acting token id. Before any token is
    /// minted the system is open (bootstrap); after that, a valid, sufficiently
    /// scoped token is required.
    pub fn authorize(&self, raw: Option<&str>, env: &str, op: &str) -> io::Result<String> {
        match raw {
            Some(raw) => {
                let principal = self
                    .resolve_token(raw)?
                    .ok_or_else(|| ioerr(io::ErrorKind::PermissionDenied, "invalid token"))?;
                if principal.allows(env, op) {
                    Ok(principal.id)
                } else {
                    Err(ioerr(
                        io::ErrorKind::PermissionDenied,
                        format!("token '{}' lacks '{op}' on '{env}'", principal.name),
                    ))
                }
            }
            None if self.any_tokens_exist() => Err(ioerr(
                io::ErrorKind::PermissionDenied,
                "a token is required (PROXIS_TOKEN)",
            )),
            None => Ok("bootstrap".to_string()),
        }
    }
}

// --- helpers ----------------------------------------------------------------

fn ref_key(env: &str, refname: &str) -> String {
    format!("{env}{REF_SEP}{refname}")
}

fn parse_commit(hex_str: &str) -> io::Result<CommitId> {
    CommitId::try_from_hex(hex_str)
        .filter(|c| c.as_bytes().len() == 32)
        .ok_or_else(|| ioerr(io::ErrorKind::InvalidInput, format!("bad commit id '{hex_str}'")))
}

fn refio(err: proxis_store::RefError) -> io::Error {
    match err {
        proxis_store::RefError::Io(e) => e,
        proxis_store::RefError::Conflict { .. } => {
            ioerr(io::ErrorKind::Other, "ref update conflict; re-read and retry")
        }
    }
}

/// Minimal glob: `*` matches any run of characters (including `/`).
fn glob_match(pattern: &str, text: &str) -> bool {
    let parts: Vec<&str> = pattern.split('*').collect();
    if parts.len() == 1 {
        return pattern == text;
    }
    let mut pos = 0usize;
    for (i, part) in parts.iter().enumerate() {
        if part.is_empty() {
            continue;
        }
        if i == 0 {
            if !text[pos..].starts_with(part) {
                return false;
            }
            pos += part.len();
        } else if i == parts.len() - 1 {
            return text[pos..].ends_with(part);
        } else if let Some(idx) = text[pos..].find(part) {
            pos += idx + part.len();
        } else {
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    /// A commit hash must not be a back door: naming an unrelated environment's
    /// commit while authorized only for your own must be refused.
    #[test]
    fn a_commit_hash_cannot_read_across_environments() {
        use futures::io::Cursor;
        use jj_lib::backend::{Backend, ChangeId, Commit, CopyId, MillisSinceEpoch, Signature,
                              Timestamp, Tree, TreeValue};
        use jj_lib::merge::Merge;
        use jj_lib::repo_path::{RepoPath, RepoPathComponentBuf};
        use pollster::block_on;
        use proxis_backend::ProxisBackend;

        let dir = std::env::temp_dir().join(format!("proxis-xenv-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let cas_dir = dir.join("cas");
        // open_cas points at an exact directory, so this test is unaffected by a
        // PROXIS_CAS set in the environment.
        let backend = ProxisBackend::open_cas(&cas_dir).unwrap();

        // Build one commit holding a file with the given contents.
        let mut commit_with = |body: &str, seed: u8| -> String {
            let path = RepoPath::root();
            let file_id =
                block_on(backend.write_file(path, &mut Cursor::new(body.as_bytes().to_vec())))
                    .unwrap();
            let name = RepoPathComponentBuf::new("f.txt").unwrap();
            let tree = Tree::from_sorted_entries(vec![(
                name,
                TreeValue::File { id: file_id, executable: false, copy_id: CopyId::placeholder() },
            )]);
            let tree_id = block_on(backend.write_tree(path, &tree)).unwrap();
            let sig = Signature {
                name: "t".into(),
                email: "t@t".into(),
                timestamp: Timestamp { timestamp: MillisSinceEpoch(0), tz_offset: 0 },
            };
            let commit = Commit {
                parents: vec![backend.root_commit_id().clone()],
                predecessors: vec![],
                root_tree: Merge::resolved(tree_id),
                conflict_labels: Merge::resolved(String::new()),
                change_id: ChangeId::from_bytes(&[seed; 16]),
                description: "c".into(),
                author: sig.clone(),
                committer: sig,
                secure_sig: None,
            };
            let (id, _) = block_on(backend.write_commit(commit, None)).unwrap();
            id.hex()
        };
        let secret = commit_with("secret bytes", 1);
        let mine = commit_with("my bytes", 2);

        let control = Control::open(dir.join("control"), &cas_dir).unwrap();
        control.env_create("envs/theirs", None, None).unwrap();
        control.env_create("envs/mine", None, None).unwrap();
        control.ref_set("envs/theirs", "refs/heads/main", &secret, "t", None, None).unwrap();
        control.ref_set("envs/mine", "refs/heads/main", &mine, "t", None, None).unwrap();

        // My own environment, by hash: allowed.
        assert!(control.read_file("envs/mine", &mine, "f.txt").is_ok());

        // Another environment's commit, through mine: refused.
        let err = control
            .read_file("envs/mine", &secret, "f.txt")
            .expect_err("cross-environment read by commit hash must be refused");
        assert_eq!(err.kind(), io::ErrorKind::PermissionDenied, "{err}");

        let _ = fs::remove_dir_all(&dir);
    }
    use super::*;

    #[test]
    fn glob_matches() {
        assert!(glob_match("**", "envs/anything/here"));
        assert!(glob_match("envs/web-*", "envs/web-checkout"));
        assert!(!glob_match("envs/web-*", "envs/other"));
        assert!(glob_match("team-a/*", "team-a/secret"));
        assert!(!glob_match("team-a/*", "team-b/secret"));
        assert!(glob_match("exact", "exact"));
    }

    #[test]
    fn principal_respects_ops_and_scope() {
        let p = Principal {
            id: "x".into(),
            name: "qa".into(),
            scopes: vec![("envs/web-*".into(), vec!["read".into()])],
        };
        assert!(p.allows("envs/web-checkout", "read"));
        assert!(!p.allows("envs/web-checkout", "write"));
        assert!(!p.allows("envs/other", "read"));
    }
}
