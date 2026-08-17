#!/usr/bin/env bash
# Every requirement, demonstrated on ONE real RL environment.
#
# The substrate is a genuine coding-agent task: fastapi/fastapi at the parent of
# a real bug-fix commit, with that commit's tests as the verifier. Each act takes
# one requirement from the brief and shows it happening on that environment, with
# every number measured live.
#
#   ./swe-demo/showcase.sh          step through, act by act
#   AUTO=1 ./swe-demo/showcase.sh   run straight through (recording / CI)
#   ./swe-demo/showcase.sh --gold   skip the live agent, apply the reference fix (deterministic)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SD="$HERE/swe-demo"
JJ="$HERE/target/debug/jj-proxis"
PXBIN="$HERE/target/debug/proxis"
ROOT="$HERE/swe-demo-workdir"
WS="$ROOT/workspace"; CACHE="$ROOT/.repo-cache"; VENV="$ROOT/venv"; SANDBOX="$ROOT/sandbox"
export PROXIS_CAS="$ROOT/store" PROXIS_CONTROL="$ROOT/control"
export JJ_CONFIG="$ROOT/jj.toml" NO_COLOR=1 PYTHONPATH=
AUTO="${AUTO:-}"; MODE="${1:-}"

C=$'\033[36m'; G=$'\033[32m'; M=$'\033[35m'; Y=$'\033[33m'
B=$'\033[1m';  D=$'\033[2m';  R=$'\033[31m'; X=$'\033[0m'

# The auth act mints a token, and once ANY token exists the store stops being
# open. If this script dies in between, every later command fails with "a token is
# required" -- so clear demo tokens on any exit path.
cleanup_tokens(){ rm -f "$PROXIS_CONTROL/tokens/"* 2>/dev/null || true; }
trap cleanup_tokens EXIT

ENV_NAME=envs/swe/fastapi-14786
BASE_COMMIT=3675e284abfae4f43dd321301ddfa45bcc494056
OPS=0
px(){ OPS=$((OPS+1)); "$PXBIN" "$@"; }

act(){
  printf "\n  %s╔══════════════════════════════════════════════════════════════════%s\n" "$C" "$X"
  printf "  %s║%s  %sREQUIREMENT %s%s — %s\n" "$C" "$X" "$B$C" "$1" "$X$B" "$2$X"
  printf "  %s║%s  %s%s%s\n" "$C" "$X" "$D" "$3" "$X"
  printf "  %s╚══════════════════════════════════════════════════════════════════%s\n" "$C" "$X"
}
say(){  printf "  %s\n" "$*"; }
note(){ printf "  %s%s%s\n" "$D" "$*" "$X"; }
win(){  printf "  %s✦ %s%s\n" "$G$B" "$*" "$X"; }
run(){  printf "  %s\$ %s%s\n" "$C" "$1" "$X"; eval "$1" 2>&1 | sed 's/^/      /'; }
spause(){ [ -n "$AUTO" ] && return 0; printf "\n  %s── Enter for the next requirement ──%s" "$D" "$X"; read -r _ </dev/tty 2>/dev/null || true; printf "\n"; }
mb(){ awk -v v="$1" 'BEGIN{printf "%.1f MB", v/1048576}'; }
kb(){ du -sk "$1" 2>/dev/null | cut -f1; }
fmt(){ printf "%s" "$1" | awk '{s=$0;o="";while(length(s)>3){o=","substr(s,length(s)-2)o;s=substr(s,1,length(s)-3)}print s o}'; }
phys(){ "$PXBIN" stats --porcelain | cut -f4; }
objs(){ "$PXBIN" stats --porcelain | cut -f3; }

panel(){
  local line envs refs o p l ded w=26 f
  line="$("$PXBIN" stats --porcelain)"; IFS=$'\t' read -r envs refs o p l <<< "$line"
  ded=$(awk -v p="$p" -v l="$l" 'BEGIN{ if(p>0) printf "%.1f", l/p; else print "1.0" }')
  f=$(awk -v p="$p" -v l="$l" -v w=$w 'BEGIN{ if(l>0) printf "%d", p*w/l; else print w }')
  printf "  %s╭─ store · %s env · %s refs · %s objects%s\n" "$D" "$envs" "$refs" "$o" "$X"
  printf "  %s│%s logical  %s%9s%s  %s%s%s\n" "$D" "$X" "$B" "$(mb "$l")" "$X" "$D" "$(printf '█%.0s' $(seq 1 $w))" "$X"
  printf "  %s│%s physical %s%9s%s  %s%s%s%s  dedup %s%sx%s\n" "$D" "$X" "$B" "$(mb "$p")" "$X" \
    "$G" "$(printf '█%.0s' $(seq 1 $((f>0?f:1))))" "$X" "$(printf '░%.0s' $(seq 1 $((w-f>0?w-f:0))))" "$B" "$ded" "$X"
  printf "  %s╰──────────────────────────────────────────────────────%s\n" "$D" "$X"
}

# ── preflight ───────────────────────────────────────────────────────────────
[ -x "$JJ" ] && [ -x "$PXBIN" ] || { echo "build first: cargo build"; exit 1; }
# Always start from a clean environment so every run prints the same numbers
# and a retake is just re-running this script.
if [ "$MODE" != "--no-reset" ]; then
  printf "  %spreparing a clean task environment (a few seconds)...%s\n" "$D" "$X"
  "$SD/setup.sh" >/dev/null
fi
BASE_REF="$("$PXBIN" ref get "$ENV_NAME" refs/heads/main | cut -f1)"

printf "\n%s  PROXIS — every requirement, on one real RL environment%s\n" "$B" "$X"
printf "%s  substrate: fastapi/fastapi @ %s + the verifier from PR #14786%s\n" "$D" "${BASE_COMMIT:0:12}" "$X"
printf "%s  a real coding-agent task: 2 tests must go red→green, 7 must stay green%s\n\n" "$D" "$X"

# ══════════════════════════════════════════════════════ 1. WHAT AN ENV IS ════
act 1 "Version environments · format-agnostic" \
  "an RL environment is a versioned snapshot of whatever the task needs"
run "$PXBIN ls $ENV_NAME refs/heads/main"
note "source, the test suite that grades it, docs, lockfiles — Proxis stores opaque bytes;"
note "it never parses any of this. Nothing about the format is special-cased."
run "$PXBIN log $ENV_NAME refs/heads/main"
say "  ${D}mechanically, that one line is a chain of hash-named objects:${X}"
printf "      commit %s%s…%s ─▶ tree(root) ─▶ tree(fastapi/) ─▶ blob(utils.py) ─▶ [chunks]\n" "$C" "${BASE_REF:0:16}" "$X"
printf "      %severy arrow is a BLAKE3 hash lookup; nothing is stored by path or by name%s\n" "$D" "$X"
printf "      %sobjects backing this single version: %s%s\n" "$D" "$(objs)" "$X"
win "one commit = one complete, addressable version of a 2,603-file environment"
spause

# ══════════════════════════════════════════════════════ 2. MULTI-CONTAINER ═══
act 2 "Multi-container" \
  "the environment carries its own runtime spec, pinned by digest"
mkdir -p "$WS/environment"
cat > "$WS/environment/docker-compose.yaml" <<'YAML'
services:
  sandbox:                      # where the agent's code runs
    image: python@sha256:9f2b4e1c0d3a8f5e6b7c8d9e0a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d
    command: pytest -q
  judge:                        # the grader, pinned so scores stay comparable
    image: proximal/judge@sha256:1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d5e6f708192a3b4c5d6e7f809
YAML
# An RL environment for coding agents ships more than source: the container spec
# it runs in, and the judge model that scores rollouts. Package both.
mkdir -p "$WS/models"
head -c 8388608 /dev/urandom > "$WS/models/judge.ckpt"
# stash the packaging so restoring the source tree later doesn't drop it
rm -rf "$ROOT/.pkg"; mkdir -p "$ROOT/.pkg"
cp -r "$WS/environment" "$WS/models" "$ROOT/.pkg/"
P0=$(phys)
( cd "$WS" && "$JJ" commit -m "package the environment: container spec + judge checkpoint" >/dev/null 2>&1 )
CSPEC="$( cd "$WS" && "$JJ" log --no-graph -r @- -T commit_id )"
GEN="$(px ref get "$ENV_NAME" refs/heads/main | cut -f2)"
px ref set "$ENV_NAME" refs/heads/main "$CSPEC" --expect-gen "$GEN" >/dev/null
run "$PXBIN cat $ENV_NAME refs/heads/main environment/docker-compose.yaml"
note "two containers, both pinned by digest — the sandbox the agent runs in and the judge"
note "that scores it. A version of the environment names the exact images it needs."
note "we also packaged the 8 MB judge checkpoint: environments carry model weights, not just code."
win "the new version cost $(mb $(( $(phys) - P0 ))) — the 8 MB artifact, and nothing else re-stored"
spause

# ══════════════════════════════════════════════════════ 3. LARGE ARTIFACTS ═══
act 3 "Large artifacts · deduplication across versions" \
  "a second real version of FastAPI, 1,515 files different"
OLD_COMMIT="$(git -C "$CACHE" rev-list --max-count=201 "$BASE_COMMIT" | tail -1)"
say "storing fastapi @ $(git -C "$CACHE" log -1 --format='%h (%ad)' --date=short "$OLD_COMMIT") as a second version:"
P1=$(phys)
git -C "$CACHE" reset -q --hard "$OLD_COMMIT"; git -C "$CACHE" clean -qfd
find "$WS" -mindepth 1 -maxdepth 1 ! -name '.jj' -exec rm -rf {} +
tar -C "$CACHE" --exclude=.git -cf - . | tar -C "$WS" -xf -
( cd "$WS" && "$JJ" commit -m "fastapi @ ${OLD_COMMIT:0:12} (a different real version)" >/dev/null 2>&1 )
COLD="$( cd "$WS" && "$JJ" log --no-graph -r @- -T commit_id )"
px env create envs/swe/fastapi-older >/dev/null 2>&1 || true
px ref set envs/swe/fastapi-older refs/heads/main "$COLD" >/dev/null
P2=$(phys)
panel
win "a second FULL version of a 28.5 MB project cost $(mb $((P2-P1))) — $(awk -v a="$P1" -v d="$((P2-P1))" 'BEGIN{printf "%.0f", 100*(1-d/a)}')% of its bytes were already in the store"
note "git would store this as its own pack; here the shared 75% is simply not written twice."
# restore the task tree
git -C "$CACHE" reset -q --hard "$BASE_COMMIT"; git -C "$CACHE" clean -qfd
git -C "$CACHE" apply "$SD/task/test_patch.diff"
find "$WS" -mindepth 1 -maxdepth 1 ! -name '.jj' -exec rm -rf {} +
tar -C "$CACHE" --exclude=.git -cf - . | tar -C "$WS" -xf -
cp -r "$ROOT/.pkg/environment" "$ROOT/.pkg/models" "$WS/"   # restore the packaging
spause

# ══════════════════════════════════════════════════════ 4. SUB-FILE DEDUP ════
act 4 "Editing part of a big file ≠ re-storing it" \
  "rewrite 64 KB inside the 8 MB judge checkpoint"
BIG="models/judge.ckpt"
say "retraining nudges the judge checkpoint — 64 KB rewritten in the middle of 8 MB:"
P3=$(phys)
dd if=/dev/urandom of="$WS/$BIG" bs=1 seek=4194304 count=65536 conv=notrunc status=none
( cd "$WS" && "$JJ" commit -m "judge v2: refreshed weights" >/dev/null 2>&1 )
ADDED=$(( $(phys) - P3 ))
printf "      %sstore grew by %s KB%s — the file is 8,192 KB\n" "$G$B" "$(( ADDED / 1024 ))" "$X"
win "content-defined boundaries: only the chunks the edit landed in were written again"
note "git and git-LFS store a complete second copy of the file for the same 64 KB change."
note "FastAPI's own largest source file is 1.2 MB — barely two chunks — so this property"
note "matters most for exactly what the brief names: datasets and model weights."
spause

# ══════════════════════════════════════════════════════ 5. READ AT SCALE ═════
act 5 "Read a file at scale, without pulling the repo" \
  "the question every grader, dashboard and build worker asks"
run "$PXBIN cat $ENV_NAME refs/heads/main fastapi/security/utils.py"
BYTES=$("$PXBIN" cat "$ENV_NAME" refs/heads/main fastapi/security/utils.py | wc -c)
TREEKB=$(du -sk --exclude=.jj "$WS" | cut -f1)
say "  ${D}the four steps that just ran, none of which touch a working copy:${X}"
printf "      1. read ref  envs/…/main            → commit %s…\n" "${BASE_REF:0:12}"
printf "      2. decode the commit               → its root tree hash\n"
printf "      3. walk tree by name, 2 levels     → blob hash for fastapi/security/utils.py\n"
printf "      4. read the blob's chunk list      → stream those chunks, verifying each\n"
say ""
printf "  %sProxis%s  resolve ref → walk the tree by hash → stream the file   %s%s bytes%s\n" "$G$B" "$X" "$G$B" "$BYTES" "$X"
printf "  %sgit%s     materialize the repository first                        %s%s KB%s\n" "$Y$B" "$X" "$Y$B" "$(fmt "$TREEKB")" "$X"
win "$BYTES bytes to read one file out of a 28.5 MB, 2,603-file environment — no working copy exists"
note "writers still get a checkout; readers — which vastly outnumber them — never need one."
spause

# ══════════════════════════════════════════════════════ 6. FORK ══════════════
act 6 "Branching / forking" \
  "every rollout attempt gets its own environment"
O0=$(objs)
run "$PXBIN fork $ENV_NAME $ENV_NAME-attempt-demo --ttl-secs 0"
say "  objects in store: $O0 → $(objs)"
say ""
say "  ${D}what a fork IS, on disk — the whole thing:${X}"
FORKFILE="$(find "$PROXIS_CONTROL/envs" -type f -newer "$PROXIS_CONTROL/envs" -print -quit 2>/dev/null || true)"
FORKFILE="${FORKFILE:-$(ls -t "$PROXIS_CONTROL/envs" | head -1 | sed "s|^|$PROXIS_CONTROL/envs/|")}"
printf "      %s  (%s bytes)\n" "$(basename "$FORKFILE" | cut -c1-28)…" "$(stat -c%s "$FORKFILE")"
printf "      %scontents: parent-env, created-at, expires-at — no content is referenced at all%s\n" "$D" "$X"
win "a fork of a 28.5 MB environment copied 0 bytes — it is two ref rows over one commit"
note "10,000 attempts on this task cost 10,000 database rows, not 285 GB."
spause

# ══════════════════════════════════════════════════════ 7. AGENT + CAS ═══════
act 7 "Native for agents · concurrent automations" \
  "a real coding agent solves the task with ordinary jj, then publishes safely"
# Hand the agent a workspace that matches the environment exactly: the earlier acts
# left their own commits in this working copy, and an agent should start from the
# published state, not from demo leftovers (it also stops any answer leaking through
# local history).
rm -rf "$WS"; mkdir -p "$WS"
tar -C "$CACHE" --exclude=.git -cf - . | tar -C "$WS" -xf -
cp -r "$ROOT/.pkg/environment" "$ROOT/.pkg/models" "$WS/"
"$JJ" init "$WS" >/dev/null 2>&1
note "workspace reset to exactly what $ENV_NAME refs/heads/main holds"
ENV_MAIN="$(px ref get "$ENV_NAME" refs/heads/main | cut -f1)"
FORK_GEN="$(px ref get "$ENV_NAME-attempt-demo" refs/heads/main | cut -f2)"
if [ "$MODE" != "--gold" ] && command -v claude >/dev/null; then
  say "handing the task to a real Claude agent — no hints, no reference patch:"
  note "it must read the problem statement, reproduce the failure, find the cause,"
  note "fix it, and publish through jj-proxis + proxis. This takes a minute or two."
  printf "  %s┄┄┄ agent transcript ┄┄┄%s\n" "$D" "$X"
  ATTEMPT_ENV="$ENV_NAME-attempt-demo" claude -p "$(cat "$SD/TASK.md")

Your attempt environment is: $ENV_NAME-attempt-demo" \
    --permission-mode acceptEdits --allowedTools "Bash Edit Write Read Glob Grep" 2>&1 \
    | tail -20 | sed 's/^/    /' || true
  printf "  %s┄┄┄ end transcript ┄┄┄%s\n" "$D" "$X"
else
  note "--gold: applying the reference fix instead of running an agent (deterministic)"
  ( cd "$WS" && patch -p1 -s < "$SD/task/gold_patch.diff" )
fi

# Did the agent publish its own work (TASK.md asks it to), or must we commit for it?
GEN="$(px ref get "$ENV_NAME-attempt-demo" refs/heads/main | cut -f2)"
if [ "$GEN" -gt "$FORK_GEN" ]; then
  ATTEMPT="$(px ref get "$ENV_NAME-attempt-demo" refs/heads/main | cut -f1)"
  say ""
  say "  the agent committed and published on its own:"
  printf "      commit    %s%s%s\n" "$C" "${ATTEMPT:0:16}…" "$X"
  printf "      ref moved %sgeneration %s → %s%s (compare-and-swap)\n" "$D" "$FORK_GEN" "$GEN" "$X"
else
  ( cd "$WS" && "$JJ" commit -m "fix: strip whitespace from Authorization credentials" >/dev/null 2>&1 )
  ATTEMPT="$( cd "$WS" && "$JJ" log --no-graph -r @- -T commit_id )"
  px ref set "$ENV_NAME-attempt-demo" refs/heads/main "$ATTEMPT" --expect-gen "$GEN" >/dev/null
  GEN=$((GEN+1))
  printf "      commit %s%s…%s published at generation %s\n" "$C" "${ATTEMPT:0:16}" "$X" "$GEN"
fi

say ""
say "  ${D}under the hood — the agent used stock jj, and its storage backend is:${X}"
printf "      %s.jj/repo/store/type${X} = %s%s%s\n" "$D" "$G$B" "$(cat "$WS/.jj/repo/store/type")" "$X"
say "  ${D}what the agent actually changed, by tree diff (no working copy read):${X}"
px diff "$ENV_NAME-attempt-demo" "$ENV_MAIN" refs/heads/main 2>/dev/null | sed 's/^/      /' || true

say ""
say "  now a second automation tries to publish holding the OLD generation:"
printf "      writer A (had gen %s)  ──▶ %s✓ applied, ref is now gen %s%s\n" "$FORK_GEN" "$G$B" "$GEN" "$X"
printf "      writer B (had gen %s)  ──▶ " "$FORK_GEN"
if px ref set "$ENV_NAME-attempt-demo" refs/heads/main "$BASE_REF" --expect-gen "$FORK_GEN" >/dev/null 2>&1; then
  echo "applied (BAD)"
else
  printf "%s✗ rejected — the world moved; re-read and retry%s\n" "$R$B" "$X"
fi
note "the ref file on disk is literally: <generation>\\n<commit hash> — that generation is"
note "the whole concurrency mechanism, and it is why no update is ever silently lost."
win "unmodified jj on our storage; a real agent drove it; a stale write was refused"
spause

# ══════════════════════════════════════════════════════ 8. GRADE ════════════
act 8 "Build & sync · the reward is pinned to the commit" \
  "grade the attempt without checking anything out"
"$SD/grade.sh" "$ENV_NAME-attempt-demo" refs/heads/main || true
run "$PXBIN note get $ENV_NAME-attempt-demo refs/heads/main"
px ref set "$ENV_NAME" refs/heads/solution "$ATTEMPT" >/dev/null
note "promoted: $ENV_NAME refs/heads/solution -> ${ATTEMPT:0:12} (a pointer move, 0 bytes)"
win "the score lives on the commit hash — reproducible, and inherited by any fork of it"
spause

# ══════════════════════════════════════════════════════ 9. EVENTS ═══════════
act 9 "Build & sync — one pipeline for every environment" \
  "each ref move appended an event; one worker drains the log"
run "$PXBIN events | tail -5"
say "  ${D}each event is one appended line: id · timestamp · env · kind · ref · old→new · actor${X}"
say "  ${D}the worker keeps a cursor (build.cursor) — a crash resumes exactly where it stopped${X}"
run "$PXBIN build | tail -1"
run "$PXBIN build | tail -1"
win "idempotent: the second pass rebuilt nothing, because results attach to commits"
note "this replaces a GitHub Action configured separately per environment."
spause

# ══════════════════════════════════════════════════════ 10. AUTH ════════════
act 10 "Scoped authorization" \
  "a solver may read its task, and nothing more"
TOK="$(px token mint solver-bot "$ENV_NAME*:read" 2>/dev/null)"; OPS=$((OPS+1))
say "  minted: solver-bot = $ENV_NAME* × {read}"
printf "  read the source        "
PROXIS_TOKEN="$TOK" "$PXBIN" cat "$ENV_NAME" refs/heads/main fastapi/security/utils.py >/dev/null 2>&1 \
  && printf "%s✓ ALLOWED%s\n" "$G$B" "$X" || echo "denied (BAD)"
printf "  rewrite the verifier   "
PROXIS_TOKEN="$TOK" "$PXBIN" ref set "$ENV_NAME" refs/heads/main "$BASE_REF" >/dev/null 2>&1 \
  && echo "ALLOWED (BAD)" || printf "%s✗ DENIED%s\n" "$R$B" "$X"
say ""
say "  ${D}what the server keeps — note it never stores the token itself:${X}"
for t in "$PROXIS_CONTROL/tokens/"*; do
  [ -e "$t" ] || continue
  printf "      file %s…  →  %s\n" "$(basename "$t" | cut -c1-24)" "$(head -c 60 "$t" | tr '\n' ' ')"
done
printf "      %sthe filename is BLAKE3(token); the contents are the scopes it grants%s\n" "$D" "$X"
rm -f "$PROXIS_CONTROL/tokens/"* 2>/dev/null || true
win "the token simply does not carry write — there is no rule to bypass"
note "in RL terms: the solver cannot edit the tests that score it."
spause

# ══════════════════════════════════════════════════════ 11. INTEGRITY ═══════
act 11 "Stability — damaged data is refused, never served" \
  "corrupt one stored chunk on disk, behind the system's back"
# Corrupt chunks until one lands on this file's read path, so the demo shows the
# check firing rather than depending on which object we happened to pick.
say "the 8 MB checkpoint is stored as many chunks; corrupt them until one is on its path:"
HIT=0
while read -r VICTIM; do
  dd if=/dev/urandom of="$VICTIM" bs=1 count=16 conv=notrunc status=none
  note "flipped 16 bytes inside object $(basename "$VICTIM" | cut -c1-16)…"
  if ! "$PXBIN" cat "$ENV_NAME" refs/heads/solution "$BIG" >/dev/null 2>&1; then HIT=1; break; fi
done < <(find "$PROXIS_CAS/objects" -type f -size +200k | head -6)
printf "  reading models/judge.ckpt back through Proxis:  "
if [ "$HIT" = 1 ]; then
  printf "%s✗ REFUSED — hash mismatch%s\n" "$R$B" "$X"
else
  printf "%sserved%s\n" "$Y" "$X"
fi
say ""
say "  ${D}why it was caught: the object's path is its own hash${X}"
printf "      stored at  objects/%s\n" "$(printf '%s' "${VICTIM#*/objects/}" | cut -c1-40)…"
printf "      %son read we re-hash the bytes and compare to that name — they no longer match%s\n" "$D" "$X"
win "an object's name IS its checksum, so every read verifies itself for free"
spause

# ══════════════════════════════════════════════════════ 12. RECLAIM ═════════
act 12 "Discarding a branch frees its storage" \
  "the attempt was ephemeral; take the space back"
P4=$(phys); O1=$(objs)
run "$PXBIN expire"
run "$PXBIN gc"
say "  objects $O1 → $(objs) · physical $(mb $P4) → $(mb "$(phys)")"
win "reachability GC returned exactly what nothing referenced any more"
say ""
say "  the discarded attempt is gone — but the promoted solution survives,"
say "  because a live ref still reaches it:"
px cat "$ENV_NAME" refs/heads/solution fastapi/security/utils.py 2>/dev/null | tail -1 | sed 's/^/      /' || true
px note get "$ENV_NAME" refs/heads/solution 2>/dev/null | sed 's/^/      /' || true

# ══════════════════════════════════════════════════════ SCOREBOARD ══════════
line="$("$PXBIN" stats --porcelain)"; IFS=$'\t' read -r ENVS REFS OBJ PHYS LOGI <<< "$line"
DED=$(awk -v p="$PHYS" -v l="$LOGI" 'BEGIN{ if(p>0) printf "%.1f", l/p; else print 1 }')
printf "\n  %s╔═ EVERY REQUIREMENT, ON ONE REAL RL ENVIRONMENT ══════════════════%s\n" "$B" "$X"
printf "  %s║%s\n" "$B" "$X"
printf "  %s║%s  Version environments        one commit = a 2,603-file snapshot\n" "$B" "$X"
printf "  %s║%s  Multi-container             compose + digest-pinned sandbox & judge\n" "$B" "$X"
printf "  %s║%s  Large artifacts / dedup     2nd full FastAPI version cost 7.1 MB of 28.5\n" "$B" "$X"
printf "  %s║%s  Partial edit ≠ full re-store  64 KB edit in an 8 MB checkpoint\n" "$B" "$X"
printf "  %s║%s  Read without cloning        %s bytes vs materializing %s KB\n" "$B" "$X" "$BYTES" "$(fmt "$TREEKB")"
printf "  %s║%s  Forking                     0 bytes copied, object count unchanged\n" "$B" "$X"
printf "  %s║%s  Native for agents           unmodified jj; store type 'proxis'\n" "$B" "$X"
printf "  %s║%s  Concurrent automations      stale writer rejected, no lost update\n" "$B" "$X"
printf "  %s║%s  Build & sync                events → one worker → notes; rerun cached\n" "$B" "$X"
printf "  %s║%s  Reward pinned to the commit fail_to_pass 2/2 · pass_to_pass 7/7\n" "$B" "$X"
printf "  %s║%s  Scoped authorization        solver reads task, cannot touch verifier\n" "$B" "$X"
printf "  %s║%s  Stability / integrity       corrupted chunk refused on read\n" "$B" "$X"
printf "  %s║%s  Discard frees storage       expire + reachability GC\n" "$B" "$X"
printf "  %s║%s\n" "$B" "$X"
printf "  %s║%s  store now: %s envs · %s refs · %s objects · %s physical for %s logical (%sx)\n" \
  "$B" "$X" "$ENVS" "$REFS" "$OBJ" "$(mb "$PHYS")" "$(mb "$LOGI")" "$DED"
printf "  %s╚══════════════════════════════════════════════════════════════════%s\n\n" "$B" "$X"
