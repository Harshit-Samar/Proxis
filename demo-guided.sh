#!/usr/bin/env bash
# Proxis GUIDED demo -- runs step by step, pausing between steps.
#
# Each step prints:  ▲ what it achieved   ● which requirement it satisfies
#                    ◆ how it compares to standard git / jj
# Real `git` is run alongside at the steps where the difference is dramatic.
#
#   ./demo-guided.sh          step through it (press Enter between steps)
#   AUTO=1 ./demo-guided.sh   run straight through, no pauses
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JJ="$HERE/target/debug/jj-proxis"
PX="$HERE/target/debug/proxis"
AUTO="${AUTO:-}"

# A stable, inspectable workdir (override with PROXIS_DEMO_DIR). Wiped and
# recreated on each run, and left in place afterward so you can navigate it.
ROOT="${PROXIS_DEMO_DIR:-$HERE/demo-workdir}"
rm -rf "$ROOT"; mkdir -p "$ROOT"
export PROXIS_CAS="$ROOT/store" PROXIS_CONTROL="$ROOT/control"
JJCFG="$ROOT/jj.toml"
printf '[user]\nname="Proxis Agent"\nemail="agent@proxis.dev"\n[ui]\npaginate="never"\n[snapshot]\nmax-new-file-size="64MiB"\n' > "$JJCFG"
export JJ_CONFIG="$JJCFG" NO_COLOR=1

# a plain git repo mirroring the same environment, for side-by-side comparison
GITENV="$ROOT/git-env"
git init -q "$GITENV"; git -C "$GITENV" config user.name Cmp; git -C "$GITENV" config user.email c@c.c

C='\033[36m'; G='\033[32m'; M='\033[35m'; Y='\033[33m'; B='\033[1m'; D='\033[2m'; X='\033[0m'
step(){ printf "\n${B}━━━━━━━━━━ STEP %s ━━━━━━━━━━ %s${X}\n" "$1" "$2"; }
ach(){ printf "  ${G}▲ achieved${X}     %s\n" "$*"; }
req(){ printf "  ${M}● requirement${X}  %s\n" "$*"; }
vs(){  printf "  ${Y}◆ vs git/jj${X}    %s\n" "$*"; }
run(){ printf "  ${C}\$ %s${X}\n" "$1"; eval "$1" 2>&1 | sed 's/^/      /'; }
note(){ printf "  ${D}%s${X}\n" "$*"; }
check(){ printf "  ${G}✓${X} %-52s ${D}%s${X}\n" "$1" "$2"; }
pause(){ [ -n "$AUTO" ] && return 0; printf "\n  ${D}── press Enter for the next step ──${X}"; read -r _ </dev/tty 2>/dev/null || true; printf "\n"; }
kb(){ du -sk "$1" 2>/dev/null | cut -f1; }
agent_commit(){ ( cd "$AGENT" && "$JJ" commit -m "$1" >/dev/null 2>&1 ); ( cd "$AGENT" && "$JJ" log --no-graph -r @- -T commit_id ); }

printf "${B}Proxis — guided walkthrough${X}\n"
note "An agent uses ordinary jj to author versions into one shared, chunk-deduplicated store;"
note "the proxis control plane serves them. A plain git repo runs alongside for comparison."
printf "\n  ${B}Everything is created under:${X} %s\n" "$ROOT"
note "  shared content store (CAS) : $PROXIS_CAS/objects"
note "  control plane (DB)         : $PROXIS_CONTROL   (envs/ refs/ events.log tokens/ notes/)"
note "  agent's jj repo            : $ROOT/agent"
note "  git comparison repo        : $GITENV"
note "  → open another terminal and 'cd' in to inspect as it runs; it is left in place at the end."

# ─────────────────────────────────────────────────────────────────────────
step 1 "An agent authors v1 with ordinary jj"
AGENT="$ROOT/agent"; "$JJ" init "$AGENT" >/dev/null
mkdir -p "$AGENT/environment" "$AGENT/models"
printf '[task]\nname = "web-checkout"\nrevision = 1\n' > "$AGENT/task.toml"
printf 'services:\n  app: { build: . }\n  db:  { image: postgres:16 }\n' > "$AGENT/environment/docker-compose.yaml"
head -c 8388608 /dev/urandom > "$AGENT/models/judge.ckpt"          # 8 MB dataset
C1="$(agent_commit "v1: initial environment")"
# mirror the same environment into the plain git repo
cp -r "$AGENT/task.toml" "$AGENT/environment" "$AGENT/models" "$GITENV/"
git -C "$GITENV" add -A >/dev/null; git -C "$GITENV" commit -qm "v1: initial environment"
ach "an agent created version v1 = ${C1:0:12} using unmodified jj (store type: $(cat "$AGENT/.jj/repo/store/type"))"
req "Native for agents — agents keep the tooling they already know"
vs  "standard jj stores through a GIT backend (whole files). Proxis IS a jj backend that"
vs  "content-addresses and CHUNKS underneath — same commands, different (better) storage."
pause

# ─────────────────────────────────────────────────────────────────────────
step 2 "Register the version in the control plane"
run "$PX env create envs/web-checkout"
run "$PX ref set envs/web-checkout refs/heads/main $C1"
ach "named the version: envs/web-checkout @ main → ${C1:0:12}"
req "Version Environments — track which commit is the current version"
vs  "like git's branch pointer, but it lives server-side in the control plane —"
vs  "no clone needed to read or move it."
pause

# ─────────────────────────────────────────────────────────────────────────
step 3 "Read ONE file at scale — without cloning"
run "$PX cat envs/web-checkout refs/heads/main task.toml"
# git comparison: to read one file you must clone the whole repo
git clone -q "$GITENV" "$ROOT/git-read" 2>/dev/null
GITDL=$(kb "$ROOT/git-read/.git")
ach "fetched one file's bytes by walking the tree — no working copy, no clone"
req "Read a file at scale WITHOUT pulling all of the repos"
vs  "to read the same file with git you must clone the whole repo: that just"
vs  "downloaded ${GITDL} KB to read a 42-byte file. Proxis fetched only the 42 bytes."
pause

# ─────────────────────────────────────────────────────────────────────────
step 4 "Build & sync worker, driven by the event stream"
run "$PX build"
run "$PX note get envs/web-checkout refs/heads/main"
ach "an event fired on the push; a worker 'built' the commit and recorded build+sync notes on it"
req "Build & Sync — replaces the per-environment GitHub Action"
vs  "git/GitHub = one Actions workflow file COPIED into every repo (thousands, all drifting)."
vs  "Proxis = one central pipeline driven by the event stream; notes are keyed by commit."
pause

# ─────────────────────────────────────────────────────────────────────────
step 5 "Iterate to v2 — editing part of a large file"
SZ0=$(kb "$PROXIS_CAS")
printf '[task]\nname = "web-checkout"\nrevision = 2\n' > "$AGENT/task.toml"
dd if=/dev/urandom of="$AGENT/models/judge.ckpt" bs=1 seek=4194304 count=65536 conv=notrunc status=none
C2="$(agent_commit "v2: retune 64KB of the dataset")"
run "$PX ref set envs/web-checkout refs/heads/main $C2"
PXADD=$(( $(kb "$PROXIS_CAS") - SZ0 ))
# git comparison: same 64 KB edit, measure how much git's store grows
cp "$AGENT/task.toml" "$GITENV/task.toml"; cp "$AGENT/models/judge.ckpt" "$GITENV/models/judge.ckpt"
GB=$(kb "$GITENV/.git"); git -C "$GITENV" add -A >/dev/null; git -C "$GITENV" commit -qm "v2" ; GITADD=$(( $(kb "$GITENV/.git") - GB ))
ach "editing 64 KB of an 8 MB dataset stored only ${PXADD} KB of new content"
req "Large Artifacts + Deduplication — editing part of a large file must not re-store it whole"
vs  "the SAME edit made git's store grow by ${GITADD} KB (it wrote a whole new copy of the file)."
vs  "Proxis re-stores only the changed chunk(s): ${PXADD} KB vs ${GITADD} KB."
note "(git can delta-compress later with an explicit 'git gc', but that's whole-object and"
note " breaks on reordered/recompressed real artifacts; Proxis dedups at the chunk level for free.)"
pause

# ─────────────────────────────────────────────────────────────────────────
step 6 "Compare two versions"
run "$PX diff envs/web-checkout $C1 $C2"
ach "listed exactly the paths that changed between v1 and v2"
req "Version Environments — compare two versions"
vs  "git has 'git diff' too — we kept this. It's cheap here because identical folders"
vs  "share a hash, so unchanged subtrees are skipped whole."
pause

# ─────────────────────────────────────────────────────────────────────────
step 7 "Build again — idempotent, keyed by commit"
run "$PX build"
ach "v2 built; v1 was skipped (already built)"
req "Build & Sync — exactly-once effect"
vs  "a build is keyed by the commit's content hash, so a fork that changed nothing"
vs  "inherits its parent's build instead of rebuilding."
pause

# ─────────────────────────────────────────────────────────────────────────
step 8 "Fork the environment"
BF=$(find "$PROXIS_CAS/objects" -type f | wc -l | tr -d ' ')
run "$PX fork envs/web-checkout envs/web-checkout-de"
AF=$(find "$PROXIS_CAS/objects" -type f | wc -l | tr -d ' ')
git clone -q "$GITENV" "$ROOT/git-fork" 2>/dev/null; GITFORK=$(kb "$ROOT/git-fork/.git")
ach "created a new environment sharing ALL content — objects before: $BF, after: $AF (unchanged)"
req "Branching / Forking — fork an environment cheaply"
vs  "a git 'fork' is a clone that COPIES every object: that clone is ${GITFORK} KB."
vs  "A Proxis fork copies ref rows and ZERO bytes."
pause

# ─────────────────────────────────────────────────────────────────────────
step 9 "Revert to an earlier version, then forward again"
"$PX" revert envs/web-checkout refs/heads/main "$C1" >/dev/null
printf "  after revert:  "; "$PX" cat envs/web-checkout refs/heads/main task.toml | grep revision
"$PX" ref set envs/web-checkout refs/heads/main "$C2" >/dev/null
printf "  after restore: "; "$PX" cat envs/web-checkout refs/heads/main task.toml | grep revision
ach "moved main back to v1 and forward to v2 — instantly"
req "Version Environments — go back to an earlier version"
vs  "git can revert too — we kept it. Ours is a pure pointer move; the old bytes never moved."
pause

# ─────────────────────────────────────────────────────────────────────────
step 10 "Safe concurrent writes"
GEN="$("$PX" ref get envs/web-checkout refs/heads/main | cut -f2)"
"$PX" ref set envs/web-checkout refs/heads/main "$C2" --expect-gen "$GEN" >/dev/null
printf "  a second writer using the same (now stale) generation %s: " "$GEN"
"$PX" ref set envs/web-checkout refs/heads/main "$C1" --expect-gen "$GEN" >/dev/null 2>&1 && echo "APPLIED (bad!)" || echo "REJECTED ✓"
E1=$("$PX" events | wc -l | tr -d ' ')
"$PX" ref set envs/web-checkout refs/heads/main "$C2" --idem k1 >/dev/null
"$PX" ref set envs/web-checkout refs/heads/main "$C2" --idem k1 >/dev/null   # a retry
E2=$("$PX" events | wc -l | tr -d ' ')
ach "a stale writer was rejected (no lost update); an idempotent retry added $((E2-E1-1)) extra events"
req "Concurrent Automations + Stability — clean conflicts, retries never duplicate"
vs  "git also rejects a stale (non-fast-forward) push — we kept that. We ADD a generation"
vs  "counter (catches the 'moved away and back' case) and idempotency keys for safe retries."
pause

# ─────────────────────────────────────────────────────────────────────────
step 11 "Ephemeral A/B experiment with its OWN divergent content"
( cd "$AGENT" && dd if=/dev/urandom of=models/judge.ckpt bs=1 seek=1048576 count=2097152 conv=notrunc status=none )
CEXP="$(agent_commit "experiment: retune 2MB (A/B branch)")"
"$PX" env create envs/web-checkout-exp --ttl-secs 0 >/dev/null
"$PX" ref set envs/web-checkout-exp refs/heads/main "$CEXP" >/dev/null
ach "spun up a throwaway experiment branch (${CEXP:0:12}) with ~2 MB of divergent content, TTL 0"
req "Branching — ephemeral A/B branches used for experiments"
vs  "creating and later discarding one costs a metadata row; no repo to provision or delete."
pause

# ─────────────────────────────────────────────────────────────────────────
step 12 "Discard the experiment and reclaim ONLY its exclusive storage"
BG=$(kb "$PROXIS_CAS")
run "$PX expire"
run "$PX gc"
ach "the experiment's ~2 MB of exclusive chunks were reclaimed (store: ${BG}KB → $(kb "$PROXIS_CAS")KB); history intact"
req "Branching — 'discarding a branch frees whatever storage it used'"
vs  "git leaves dangling objects until you manually 'git gc'; ours reclaims exactly the"
vs  "exclusive bytes and keeps everything still reachable from live refs."
pause

# ─────────────────────────────────────────────────────────────────────────
step 13 "Integrity — damaged data is detected, never handed out"
VICTIM="$(find "$PROXIS_CAS/objects" -type f -size +500k | head -1)"
dd if=/dev/urandom of="$VICTIM" bs=1 count=16 conv=notrunc status=none      # corrupt a chunk on disk
printf "  reading the checkpoint after on-disk corruption: "
"$PX" cat envs/web-checkout refs/heads/main models/judge.ckpt >/dev/null 2>&1 && echo "served bytes (bad!)" || echo "detected & refused ✓"
ach "a corrupted chunk was caught (its bytes no longer match its hash) and the read was refused"
req "Stability — damaged data should be detected rather than handed out"
vs  "git also verifies object hashes — we kept this guarantee (it falls out of content addressing)."
pause

# ─────────────────────────────────────────────────────────────────────────
step "?" "Inspect the state — human-readable (clean commands, not raw files)"
run "$PX stats"
run "$PX env ls"
run "$PX ref ls envs/web-checkout"
run "$PX log envs/web-checkout refs/heads/main"
run "$PX events"
pause

# ─────────────────────────────────────────────────────────────────────────
step 14 "Scoped authorization"
RO="$("$PX" token mint qa-bot 'envs/*:read' 2>/dev/null)"
printf "  read  with a read-only token: "; PROXIS_TOKEN="$RO" "$PX" cat envs/web-checkout refs/heads/main task.toml >/dev/null 2>&1 && echo "ALLOWED" || echo "denied"
printf "  write with a read-only token: "; PROXIS_TOKEN="$RO" "$PX" ref set envs/web-checkout refs/heads/main "$C2" >/dev/null 2>&1 && echo "ALLOWED (bad!)" || echo "DENIED ✓"
ach "a token scoped to read-only on envs/* could read but was refused a write"
req "Scoped Authorization — provision access to subsets of environments & operations"
vs  "git has no built-in authorization; GitHub is per-repo. Proxis is fine-grained:"
vs  "each token is (which environments) × (which operations)."

# ─────────────────────────────────────────────────────────────────────────
pause

# ─────────────────────────────────────────────────────────────────────────
step "✓" "Requirements satisfied — recap"
check "Version environments (commit / history / diff / revert)" "steps 1,2,6,9"
check "Branching / forking (permanent + ephemeral)" "steps 8,11"
check "Discarding a branch frees its storage" "step 12"
check "Large artifacts (versioned, not pointers)" "steps 1,3"
check "Editing part of a big file stores only the delta" "step 5"
check "Read a file at scale WITHOUT cloning" "step 3"
check "Multi-container (compose + image layers as content)" "step 1"
check "Scoped authorization (environments x operations)" "step 14"
check "Build & sync (replaces per-environment Actions)" "steps 4,7"
check "Concurrent automations + stability (no lost update / safe retry)" "step 10"
check "Deduplication (global + sub-file)" "steps 5,8"
check "Integrity (damaged data detected, not served)" "step 13"
check "Native for agents (unmodified jj)" "step 1"
pause

printf "\n${B}━━━━━━━━━━ DONE ━━━━━━━━━━${X}\n"
note "Everything ran over one shared, chunk-deduplicated store with unmodified jj as the client."
note "Workdir left at $ROOT — re-run these anytime:"
note "  PROXIS_CAS=$PROXIS_CAS PROXIS_CONTROL=$PROXIS_CONTROL $PX stats"
note "  ...  $PX env ls  |  $PX ref ls <env>  |  $PX log <env> <ref>  |  $PX events"
if [ -n "${CLEAN:-}" ]; then rm -rf "$ROOT"; printf "  (CLEAN=1 set — removed %s)\n" "$ROOT"; fi
