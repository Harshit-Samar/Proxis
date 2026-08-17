//! `proxis` -- the control-plane CLI over the shared Proxis store.
//!
//! Env: PROXIS_CONTROL (control dir), PROXIS_CAS (content store), PROXIS_TOKEN.
//!
//! Provides what a local jj client cannot: read-a-file-without-cloning, fork, the
//! event stream that replaces per-repo CI, and corpus-wide reclamation.

use std::io::Write as _;
use std::process::ExitCode;
use std::time::{Duration, SystemTime};

use proxis_control::{ChangeKind, Control, Kind};

fn env_or(key: &str, default: &str) -> String {
    std::env::var(key).unwrap_or_else(|_| default.to_string())
}

fn main() -> ExitCode {
    // Restore the default SIGPIPE handler. Rust ignores SIGPIPE at startup, which
    // turns `proxis ls | head` into a panic on a broken pipe instead of a quiet
    // exit -- the behaviour every other command-line tool has.
    #[cfg(unix)]
    unsafe {
        libc::signal(libc::SIGPIPE, libc::SIG_DFL);
    }
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(err) => {
            eprintln!("proxis: {err}");
            ExitCode::FAILURE
        }
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.is_empty() {
        print_usage();
        return Ok(());
    }

    let control = Control::open(
        env_or("PROXIS_CONTROL", "./proxis-control"),
        env_or("PROXIS_CAS", "./proxis-cas"),
    )?;
    let token = std::env::var("PROXIS_TOKEN").ok();
    let tok = token.as_deref();

    let a: Vec<&str> = args.iter().map(String::as_str).collect();
    match a.as_slice() {
        ["env", "create", name, rest @ ..] => {
            control.authorize(tok, name, "write")?;
            let ttl = flag_u64(rest, "--ttl-secs");
            control.env_create(name, None, ttl.map(|t| now() + t))?;
            println!("created env {name}");
        }
        ["stats", "--porcelain"] => {
            let s = control.stats()?;
            // tab-separated raw numbers for scripts: envs refs objects physical logical
            println!(
                "{}\t{}\t{}\t{}\t{}",
                s.environments, s.refs, s.objects, s.physical_bytes, s.logical_bytes
            );
        }
        ["stats"] => {
            let s = control.stats()?;
            let mb = |b: u64| format!("{:.1} MB", b as f64 / 1_048_576.0);
            println!("environments : {}", s.environments);
            println!("refs         : {}", s.refs);
            println!("objects      : {}   (chunks · blobs · trees · commits, all content-addressed)", s.objects);
            println!("physical     : {}   (actual bytes on disk, after dedup)", mb(s.physical_bytes));
            println!("logical      : {}   (if every ref stored its files independently)", mb(s.logical_bytes));
            if s.physical_bytes > 0 {
                println!(
                    "dedup        : {:.1}x   (logical ÷ physical)",
                    s.logical_bytes as f64 / s.physical_bytes as f64
                );
            }
        }
        ["env", "ls"] => {
            for e in control.env_list()? {
                let lineage = e.forked_from.map(|f| format!("  (fork of {f})")).unwrap_or_default();
                let ttl = e
                    .expires_at
                    .map(|x| format!("  ephemeral, expires@{x}"))
                    .unwrap_or_default();
                let refs = control.ref_list(&e.name)?.len();
                println!("{}  [{refs} ref(s)]{lineage}{ttl}", e.name);
            }
        }
        ["fork", src, dst, rest @ ..] => {
            control.authorize(tok, src, "fork")?;
            control.authorize(tok, dst, "write")?;
            let ttl = flag_u64(rest, "--ttl-secs");
            control.fork(src, dst, ttl.map(|t| now() + t), acting(tok))?;
            println!("forked {src} -> {dst} (0 bytes copied)");
        }
        ["ref", "set", env, refname, commit, rest @ ..] => {
            control.authorize(tok, env, "write")?;
            let expect = flag_u64(rest, "--expect-gen");
            let idem = flag_str(rest, "--idem");
            let gen = control.ref_set(env, refname, commit, acting(tok), expect, idem.as_deref())?;
            println!("{env} {refname} -> {commit} (generation {gen})");
        }
        ["ref", "get", env, refname] => {
            control.authorize(tok, env, "read")?;
            match control.ref_get(env, refname)? {
                Some(v) => println!("{}\t{}", v.target, v.generation),
                None => return Err(format!("no ref '{refname}' in '{env}'").into()),
            }
        }
        ["ref", "ls", env] => {
            control.authorize(tok, env, "read")?;
            for (name, val) in control.ref_list(env)? {
                println!("{name}\t{}\t(gen {})", val.target, val.generation);
            }
        }
        ["revert", env, refname, commit] => {
            control.authorize(tok, env, "write")?;
            let gen = control.revert(env, refname, commit, acting(tok))?;
            println!("reverted {env} {refname} -> {commit} (generation {gen})");
        }
        ["diff", env, from, to] => {
            control.authorize(tok, env, "read")?;
            let changes = control.diff(env, from, to)?;
            if changes.is_empty() {
                println!("(no changes)");
            }
            for c in changes {
                let mark = match c.kind {
                    ChangeKind::Added => '+',
                    ChangeKind::Modified => '~',
                    ChangeKind::Deleted => '-',
                };
                println!("{mark} {}", c.path);
            }
        }
        ["note", "set", env, spec, ns, payload] => {
            control.authorize(tok, env, "write")?;
            let commit = control.note_put(env, spec, ns, payload)?;
            println!("note '{ns}' attached to {}", &commit[..commit.len().min(12)]);
        }
        ["note", "get", env, spec] => {
            control.authorize(tok, env, "read")?;
            for (ns, payload) in control.notes_at(env, spec)? {
                println!("{ns}\t{payload}");
            }
        }
        ["note", "get", env, spec, ns] => {
            control.authorize(tok, env, "read")?;
            for (name, payload) in control.notes_at(env, spec)? {
                if name == *ns {
                    println!("{payload}");
                }
            }
        }
        ["build"] => {
            control.authorize(tok, "**", "admin")?;
            let results = control.build_pass()?;
            let built = results.iter().filter(|(_, _, b)| *b).count();
            for (env, commit, b) in &results {
                println!(
                    "  {} {}  {env}",
                    if *b { "built " } else { "cached" },
                    &commit[..commit.len().min(12)]
                );
            }
            println!("build: {} event(s), {} newly built + synced", results.len(), built);
        }
        ["cat", env, refname, path] => {
            control.authorize(tok, env, "read")?;
            let bytes = control.read_file(env, refname, path)?;
            std::io::stdout().write_all(&bytes)?;
        }
        ["ls", env, refname] => list(&control, tok, env, refname, "")?,
        ["ls", env, refname, path] => list(&control, tok, env, refname, path)?,
        ["log", env, refname] => {
            control.authorize(tok, env, "read")?;
            for (commit, desc) in control.log(env, refname, 50)? {
                let short = &commit[..commit.len().min(12)];
                let desc = if desc.is_empty() { "(no description)" } else { desc.lines().next().unwrap_or("") };
                println!("{short}  {desc}");
            }
        }
        ["events", rest @ ..] => {
            let since = flag_u64(rest, "--since").unwrap_or(0);
            for e in control.events(since)? {
                println!(
                    "#{}  {}  {}  {} {}  {}->{}",
                    e.id,
                    e.ts,
                    e.env,
                    e.kind,
                    e.reff,
                    short(&e.old),
                    short(&e.new)
                );
            }
        }
        ["token", "mint", name, scopes @ ..] => {
            control.authorize(tok, "**", "admin")?;
            let parsed = parse_scopes(scopes)?;
            let raw = control.token_mint(name, &parsed)?;
            println!("{raw}");
            eprintln!("(shown once; store it in PROXIS_TOKEN)");
        }
        ["gc", rest @ ..] => {
            control.authorize(tok, "**", "admin")?;
            let grace = flag_u64(rest, "--keep-newer-secs").unwrap_or(0);
            // Objects newer than (now - grace) are preserved.
            let keep_newer = SystemTime::now() - Duration::from_secs(grace);
            let stats = control.gc(keep_newer)?;
            println!(
                "gc: kept {} reachable, deleted {} objects, freed {} bytes",
                stats.reachable_objects, stats.deleted_objects, stats.bytes_freed
            );
        }
        ["expire"] => {
            control.authorize(tok, "**", "admin")?;
            let gone = control.expire(now())?;
            println!("expired {} env(s): {}", gone.len(), gone.join(", "));
        }
        _ => {
            print_usage();
            return Err("unknown command".into());
        }
    }
    Ok(())
}

fn list(
    control: &Control,
    tok: Option<&str>,
    env: &str,
    refname: &str,
    path: &str,
) -> Result<(), Box<dyn std::error::Error>> {
    control.authorize(tok, env, "read")?;
    for entry in control.list_dir(env, refname, path)? {
        let (mark, size) = match entry.kind {
            Kind::Dir => ("/", String::new()),
            Kind::Symlink => ("@", String::new()),
            Kind::File => ("", entry.size.map(|s| format!("  {s} B")).unwrap_or_default()),
        };
        println!("{}{mark}{size}", entry.name);
    }
    Ok(())
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn acting(tok: Option<&str>) -> &str {
    tok.unwrap_or("bootstrap")
}

fn short(value: &str) -> String {
    if value.is_empty() {
        "0000".to_string()
    } else if value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit()) {
        value[..8].to_string() // a commit sha
    } else {
        value.to_string() // a name (e.g. a fork source)
    }
}

fn flag_u64(args: &[&str], name: &str) -> Option<u64> {
    flag_str(args, name).and_then(|v| v.parse().ok())
}

fn flag_str(args: &[&str], name: &str) -> Option<String> {
    args.iter()
        .position(|a| *a == name)
        .and_then(|i| args.get(i + 1))
        .map(|v| v.to_string())
}

fn parse_scopes(scopes: &[&str]) -> Result<Vec<(String, Vec<String>)>, Box<dyn std::error::Error>> {
    let mut out = Vec::new();
    for s in scopes {
        let (glob, ops) = s
            .split_once(':')
            .ok_or_else(|| format!("scope must be <glob>:<op,op>, got {s:?}"))?;
        out.push((glob.to_string(), ops.split(',').map(str::to_string).collect()));
    }
    Ok(out)
}

fn print_usage() {
    eprintln!(
        "proxis -- control plane over the shared Proxis store\n\
\n\
  env create <name> [--ttl-secs N]     create an environment\n\
  env ls                               list environments\n\
  stats                                store overview: objects, physical vs logical, dedup\n\
  fork <src> <dst> [--ttl-secs N]      fork an environment (0 bytes copied)\n\
  ref set <env> <ref> <commit> [--expect-gen N] [--idem KEY]   point a ref\n\
  ref get <env> <ref>                  print a ref's commit and generation\n\
  ref ls <env>                         list an environment's refs\n\
  revert <env> <ref> <commit>          move a ref back to an earlier version\n\
  diff <env> <from> <to>               compare two versions (ref or commit)\n\
  cat <env> <ref-or-commit> <path>     read a file WITHOUT cloning\n\
  ls  <env> <ref-or-commit> [path]     list a directory\n\
  log <env> <ref>                      walk a ref's history\n\
  note set <env> <ref> <ns> <payload>  attach a note to a version\n\
  note get <env> <ref> [ns]            read a version's notes\n\
  build                                run the build+sync worker over new events\n\
  events [--since ID]                  the push-event stream (replaces CI hooks)\n\
  token mint <name> <glob:ops>...      mint a scoped capability token\n\
  gc [--keep-newer-secs N]             reclaim unreachable objects corpus-wide\n\
  expire                               sweep expired ephemeral environments\n\
\n\
  env: PROXIS_CONTROL, PROXIS_CAS, PROXIS_TOKEN"
    );
}
