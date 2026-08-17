#!/usr/bin/env bash
# One RL rollout on a real SWE task, end to end on Proxis.
#
#   ./swe-demo/rollout.sh            fork an attempt, run a Claude agent, grade, promote
#   ./swe-demo/rollout.sh --manual   fork an attempt and stop, so you can drive the agent yourself
#   ./swe-demo/rollout.sh --gold     fork an attempt and apply the reference fix (deterministic)
#   ./swe-demo/rollout.sh --lazy     fork an attempt and submit a plausible-but-wrong fix
#   ./swe-demo/rollout.sh --cleanup  expire the attempt environments and reclaim their storage
#
# An attempt is an ephemeral fork of the task environment: it costs zero bytes to
# create, carries a TTL, and when discarded the store gives its exclusive bytes back.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SD="$HERE/swe-demo"
JJ="$HERE/target/debug/jj-proxis"
PX="$HERE/target/debug/proxis"
ROOT="$HERE/swe-demo-workdir"
WS="$ROOT/workspace"; CACHE="$ROOT/.repo-cache"; VENV="$ROOT/venv"
export PROXIS_CAS="$ROOT/store" PROXIS_CONTROL="$ROOT/control"
export JJ_CONFIG="$ROOT/jj.toml" NO_COLOR=1 PYTHONPATH=

B=$'\033[1m'; D=$'\033[2m'; G=$'\033[32m'; R=$'\033[31m'; C=$'\033[36m'; Y=$'\033[33m'; X=$'\033[0m'
step(){ printf "\n%s▸ %s%s\n" "$B$C" "$*" "$X"; }
ok(){   printf "  %s✓ %s%s\n" "$G" "$*" "$X"; }
note(){ printf "  %s%s%s\n" "$D" "$*" "$X"; }

ENV_NAME="$(python3 -c "import json;print(json.load(open('$SD/task/task.json'))['env'])")"
[ -d "$ROOT/store" ] || { echo "run ./swe-demo/setup.sh first"; exit 1; }

MODE="${1:-agent}"

# ── cleanup mode: the "discarding a branch frees its storage" beat ───────────
if [ "$MODE" = "--cleanup" ]; then
  step "discard the attempt environments and reclaim their storage"
  BEFORE_OBJ=$("$PX" stats --porcelain | cut -f3)
  printf "  before:\n"; "$PX" stats | sed 's/^/    /'
  "$PX" expire | sed 's/^/  /'
  GC_OUT="$("$PX" gc)"; printf "  %s\n" "$GC_OUT"
  AFTER_OBJ=$("$PX" stats --porcelain | cut -f3)
  printf "  after:\n"; "$PX" stats | sed 's/^/    /'
  ok "objects $BEFORE_OBJ → $AFTER_OBJ — only the discarded attempts' exclusive chunks were freed"
  # The winner was promoted to a live ref, so reachability GC must have kept it.
  if "$PX" ref get "$ENV_NAME" refs/heads/solution >/dev/null 2>&1; then
    printf "\n  %sthe promoted solution survived the sweep (a live ref reaches it):%s\n" "$D" "$X"
    "$PX" cat "$ENV_NAME" refs/heads/solution fastapi/security/utils.py | tail -3 | sed 's/^/    /'
    "$PX" note get "$ENV_NAME" refs/heads/solution | sed 's/^/    /'
  fi
  exit 0
fi

# ── fork an ephemeral attempt environment ───────────────────────────────────
N=1
while "$PX" ref get "$ENV_NAME-attempt-$N" refs/heads/main >/dev/null 2>&1; do N=$((N+1)); done
ATTEMPT="$ENV_NAME-attempt-$N"

step "1/4  fork an ephemeral attempt environment"
OBJ_BEFORE=$("$PX" stats --porcelain | cut -f3)
"$PX" fork "$ENV_NAME" "$ATTEMPT" --ttl-secs 0 | sed 's/^/  /'
OBJ_AFTER=$("$PX" stats --porcelain | cut -f3)
ok "$ATTEMPT — objects in store: $OBJ_BEFORE → $OBJ_AFTER (a fork copies pointers, not bytes)"
FORK_GEN="$("$PX" ref get "$ATTEMPT" refs/heads/main | cut -f2)"

# Reset the working copy to the task baseline so each attempt starts clean.
# The .jj directory goes too: keeping it would let attempt N read attempt N-1's
# solution straight out of the local history (`jj diff -r @-`), which would make
# rollouts leak answers into each other. Grading compares trees, not ancestry,
# so a parentless commit grades identically.
rm -rf "$WS"; mkdir -p "$WS"
tar -C "$CACHE" --exclude=.git -cf - . | tar -C "$WS" -xf -
"$JJ" init "$WS" >/dev/null 2>&1

step "2/4  the agent attempts the task"
case "$MODE" in
  --manual)
    cat <<EOF
  Run the agent yourself, then grade:

    ${C}export ATTEMPT_ENV=$ATTEMPT${X}
    ${C}claude -p "\$(cat swe-demo/TASK.md)"${X}
    ${C}./swe-demo/grade.sh $ATTEMPT refs/heads/main${X}
EOF
    exit 0 ;;
  --gold)
    note "applying the reference fix (deterministic stand-in for the agent)"
    ( cd "$WS" && patch -p1 -s < "$SD/task/gold_patch.diff" )
    ok "patched fastapi/security/utils.py" ;;
  --lazy)
    note "submitting a plausible-but-wrong fix (strips the scheme, not the credentials)"
    python3 - "$WS/fastapi/security/utils.py" <<'PY'
import sys, pathlib
p = pathlib.Path(sys.argv[1]); s = p.read_text()
p.write_text(s.replace("return scheme, param", "return scheme.strip(), param"))
PY
    ok "patched fastapi/security/utils.py (incorrectly)" ;;
  *)
    command -v claude >/dev/null || { echo "  claude CLI not found — use --manual, --gold or --lazy"; exit 1; }
    # Headless agents get NO tool permissions by default, so every edit and every
    # command is denied and the attempt silently does nothing. Grant exactly the
    # tools the task needs. Override with PROXIS_CLAUDE_FLAGS if you prefer
    # (e.g. --permission-mode bypassPermissions).
    CLAUDE_FLAGS="${PROXIS_CLAUDE_FLAGS:---permission-mode acceptEdits --allowedTools "Bash Edit Write Read Glob Grep"}"
    note "handing swe-demo/TASK.md to a Claude agent (this takes a couple of minutes)"
    note "tools granted: $CLAUDE_FLAGS"
    ATTEMPT_ENV="$ATTEMPT" claude -p "$(cat "$SD/TASK.md")

Your attempt environment is: $ATTEMPT" $CLAUDE_FLAGS || true ;;
esac

# Did the attempt actually change anything? An agent that was denied permission
# (or that gave up) leaves the tree untouched; committing that would publish an
# empty version and grade it as if it were a real attempt.
if diff -rq --exclude=.jj --exclude=.git "$CACHE" "$WS" >/dev/null 2>&1; then
  printf "\n  %s✗ the attempt changed nothing — not publishing an empty version%s\n" "$R$B" "$X"
  case "$MODE" in
    --gold|--lazy) note "unexpected: the patch did not apply" ;;
    *) cat <<EOF
  ${D}Most likely the agent was denied tool permissions. A headless \`claude -p\`
  starts with no permissions, so its edits and commands are refused and it
  reports the fix instead of applying it.${X}

  This script now passes:  ${C}$CLAUDE_FLAGS${X}
  If your Claude version still refuses, retry with:
    ${C}PROXIS_CLAUDE_FLAGS="--permission-mode bypassPermissions" ./swe-demo/rollout.sh${X}
  Or use a deterministic attempt:
    ${C}./swe-demo/rollout.sh --gold${X}
EOF
    ;;
  esac
  exit 1
fi

step "3/4  publish the attempt (safe compare-and-swap)"
GEN="$("$PX" ref get "$ATTEMPT" refs/heads/main | cut -f2)"
if [ "$GEN" -gt "$FORK_GEN" ]; then
  # TASK.md asks the agent to publish its own work; when it does, don't publish
  # on top of it -- just report what it landed.
  COMMIT="$("$PX" ref get "$ATTEMPT" refs/heads/main | cut -f1)"
  ok "the agent published ${COMMIT:0:12} itself (generation $FORK_GEN → $GEN)"
else
  ( cd "$WS" && "$JJ" commit -m "attempt $N: fix Authorization header credential parsing" >/dev/null 2>&1 )
  COMMIT="$( cd "$WS" && "$JJ" log --no-graph -r @- -T commit_id )"
  "$PX" ref set "$ATTEMPT" refs/heads/main "$COMMIT" --expect-gen "$GEN" | sed 's/^/  /'
  ok "published ${COMMIT:0:12} to $ATTEMPT (generation $GEN → $((GEN+1)))"
fi

step "4/4  grade the attempt"
if "$SD/grade.sh" "$ATTEMPT" refs/heads/main; then
  step "promote: this version becomes the environment's solution"
  "$PX" ref set "$ENV_NAME" refs/heads/solution "$COMMIT" >/dev/null
  ok "$ENV_NAME refs/heads/solution -> ${COMMIT:0:12}"
  printf "\n  %sthe grade travels with the commit:%s\n" "$D" "$X"
  "$PX" note get "$ENV_NAME" refs/heads/solution | sed 's/^/    /'
else
  printf "\n  %sattempt %s scored 0 — it stays an ephemeral branch and will be reclaimed%s\n" "$Y" "$N" "$X"
  printf "  %srun again for another attempt, or ./swe-demo/rollout.sh --cleanup to free its storage%s\n" "$D" "$X"
fi

OBJ_END=$("$PX" stats --porcelain | cut -f3)
printf "\n  %sstore after this rollout:%s\n" "$D" "$X"; "$PX" stats | sed 's/^/    /'
printf "  %sthis attempt cost the store %s new objects on a 28.5 MB environment%s\n" \
  "$D" "$((OBJ_END-OBJ_BEFORE))" "$X"
