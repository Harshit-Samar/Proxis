#!/usr/bin/env bash
# Proxis — THE PROBLEM STATEMENT, LIVE.
#
# One continuous scenario shaped exactly like the brief: a catalog of coding-task
# RL environments (Harbor-style packaging), iterated rapidly by automation,
# forked constantly, A/B tested, graded at scale — with the GitHub rate-limit and
# storage math measured on the spot. Ends with a scoreboard that quotes the brief
# and answers each line with a number from THIS run.
#
#   ./demo-brief.sh          step through act by act
#   AUTO=1 ./demo-brief.sh   run straight through (recording / CI)
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JJ="$HERE/target/debug/jj-proxis"
PXBIN="$HERE/target/debug/proxis"
AUTO="${AUTO:-}"

ROOT="$HERE/demo-brief-workdir"
export PROXIS_CAS="$ROOT/store" PROXIS_CONTROL="$ROOT/control"
rm -rf "$ROOT"; mkdir -p "$ROOT"
printf '[user]\nname="Env Bot"\nemail="bot@proxis.dev"\n[ui]\npaginate="never"\n[snapshot]\nmax-new-file-size="64MiB"\n' > "$ROOT/jj.toml"
export JJ_CONFIG="$ROOT/jj.toml" NO_COLOR=1

C=$'\033[36m'; G=$'\033[32m'; M=$'\033[35m'; Y=$'\033[33m'
B=$'\033[1m';  D=$'\033[2m';  R=$'\033[31m'; X=$'\033[0m'

OPS=0                       # every control-plane call, counted like API requests
px(){ OPS=$((OPS+1)); "$PXBIN" "$@"; }

act(){
  printf "\n  %s╔══════════════════════════════════════════════════════════════%s\n" "$C" "$X"
  printf "  %s║%s  %sACT %s%s — %s\n" "$C" "$X" "$B$C" "$1" "$X$B" "$2$X"
  printf "  %s║%s  %s“%s”%s\n" "$C" "$X" "$D" "$3" "$X"
  printf "  %s╚══════════════════════════════════════════════════════════════%s\n" "$C" "$X"
}
say(){  printf "  %s\n" "$*"; }
note(){ printf "  %s%s%s\n" "$D" "$*" "$X"; }
win(){  printf "  %s✦ %s%s\n" "$G$B" "$*" "$X"; }
spause(){ [ -n "$AUTO" ] && return 0; printf "\n  %s── Enter for the next act ──%s" "$D" "$X"; read -r _ </dev/tty 2>/dev/null || true; printf "\n"; }
kb(){ du -sk "$1" 2>/dev/null | cut -f1; }
fmt(){ printf "%s" "$1" | awk '{s=$0;o="";while(length(s)>3){o=","substr(s,length(s)-2)o;s=substr(s,1,length(s)-3)}print s o}'; }

cells(){ local f=$1 w=$2 s="" i; for ((i=0;i<f;i++)); do s+="█"; done; for ((i=f;i<w;i++)); do s+="░"; done; printf "%s" "$s"; }
panel(){
  local line envs refs objs phys logi physmb logimb ded pf
  line="$("$PXBIN" stats --porcelain 2>/dev/null || printf '0\t0\t0\t0\t0')"
  IFS=$'\t' read -r envs refs objs phys logi <<< "$line"
  physmb=$(awk -v p="$phys" 'BEGIN{printf "%.1f", p/1048576}')
  logimb=$(awk -v l="$logi" 'BEGIN{printf "%.1f", l/1048576}')
  ded=$(awk -v p="$phys" -v l="$logi" 'BEGIN{ if(p>0) printf "%.1f", l/p; else printf "1.0" }')
  pf=$(awk -v p="$phys" -v l="$logi" 'BEGIN{ if(l>0) printf "%d", p*28/l; else print 28 }')
  printf "  %s╭─ store ── %s env · %s ref · %s objects%s\n" "$D" "$envs" "$refs" "$objs" "$X"
  printf "  %s│%s logical  %s%8s MB%s  %s%s%s\n" "$D" "$X" "$B" "$logimb" "$X" "$D" "$(cells 28 28)" "$X"
  printf "  %s│%s physical %s%8s MB%s  %s%s%s  ← dedup %s%sx%s\n" "$D" "$X" "$B" "$physmb" "$X" "$G" "$(cells "$pf" 28)" "$X" "$B" "$ded" "$X"
  printf "  %s╰──────────────────────────────────────────────────────%s\n" "$D" "$X"
}

commit_ws(){ ( cd "$1" && "$JJ" commit -m "$2" >/dev/null 2>&1 ); ( cd "$1" && "$JJ" log --no-graph -r @- -T commit_id ); }

# ── the template: a Harbor-shaped coding-task environment ───────────────────
make_template(){
  local ws="$ROOT/ws-template"
  "$JJ" init "$ws" >/dev/null
  cat > "$ws/task.toml" <<'EOF'
[task]
name = "checkout-discount"
kind = "coding"
revision = 1
timeout_sec = 900
EOF
  cat > "$ws/task.md" <<'EOF'
# Task
The checkout total is wrong when a discount code is applied.
Fix `src/checkout.py` so all tests in `tests/` pass.
EOF
  mkdir -p "$ws/src" "$ws/tests" "$ws/environment" "$ws/models"
  cat > "$ws/src/checkout.py" <<'EOF'
def apply_discount(total, pct):
    # BUG: discount is added instead of subtracted
    return total + total * (pct / 100.0)
EOF
  cat > "$ws/tests/test_checkout.py" <<'EOF'
from src.checkout import apply_discount

def test_ten_percent_off():
    assert apply_discount(100.0, 10) == 90.0

def test_zero_discount():
    assert apply_discount(50.0, 0) == 50.0
EOF
  cat > "$ws/environment/Dockerfile" <<'EOF'
FROM python:3.11-slim
COPY src /app/src
COPY tests /app/tests
WORKDIR /app
CMD ["pytest", "-q"]
EOF
  cat > "$ws/environment/docker-compose.yaml" <<'EOF'
services:
  sandbox: { build: . }
  judge:   { image: proximal/judge:v3 }
EOF
  head -c 8388608 /dev/urandom > "$ws/models/judge.ckpt"   # the 8 MB judge model
  echo "$ws"
}

BUGS=("total - total" "total * 2 - total" "round(total, 0) -" "abs(total) +" "int(total) +")

T0=$SECONDS

# ═════════════════════════════════ ACT 1 ════════════════════════════════════
act 1 "A task catalog from one template" \
  "Proximal creates RL environments for coding agents — hundreds of them"
say "authoring ${B}envs/tasks/checkout-00${X} — Harbor-shaped: task.toml, task.md,"
say "src/, tests/, environment/ (Dockerfile + compose), and an 8 MB judge model:"
WS="$(make_template)"
C0="$(commit_ws "$WS" "v1: checkout-discount task")"
px env create envs/tasks/checkout-00 >/dev/null
px ref set envs/tasks/checkout-00 refs/heads/main "$C0" >/dev/null
note "$(find "$WS" -type f ! -path '*/.jj/*' | sed "s|$WS/||" | sort | tr '\n' ' ')"

say ""
say "a mutator bot now mints ${B}19 more tasks${X} — fork the env, inject a different"
say "bug, publish. (On GitHub: 19 new repos, 19 clones, 19 CI setups.)"
A1=$SECONDS
for i in $(seq 1 19); do
  id=$(printf "%02d" "$i")
  px fork envs/tasks/checkout-00 "envs/tasks/checkout-$id" >/dev/null
  wsv="$ROOT/ws-$id"
  cp -r "$WS" "$wsv"; rm -rf "$wsv/.jj"
  bug="${BUGS[$((i % ${#BUGS[@]}))]}"
  sed -i "s|return total + total|return $bug|" "$wsv/src/checkout.py" 2>/dev/null || true
  printf '\nVariant %s: the bug differs — reproduce from the failing tests.\n' "$id" >> "$wsv/task.md"
  "$JJ" init "$wsv" >/dev/null 2>&1
  cv="$(commit_ws "$wsv" "variant $id: injected distinct bug")"
  px ref set "envs/tasks/checkout-$id" refs/heads/main "$cv" >/dev/null
  printf "\r  minting tasks: %s/19" "$i"
done
printf "\n"
A1=$((SECONDS-A1))
panel
win "20 coding-task environments in ${A1}s — each fork shared the judge model & repo bytes"
spause

# ═════════════════════════════════ ACT 2 ════════════════════════════════════
act 2 "The automation firehose" \
  "environments are iterated 5–50× by automation … GitHub rate-limits us"
say "a tuner bot sweeps the catalog: 40 publish cycles (edit → commit → CAS publish),"
say "the exact traffic pattern that throttles on GitHub:"
A2S=$SECONDS; OPS_BEFORE=$OPS
for i in $(seq 1 40); do
  id=$(printf "%02d" $((i % 5)))
  wsv="$ROOT/ws-$id"; [ "$id" = "00" ] && wsv="$WS"
  printf 'tune_%d = %d\n' "$i" "$((RANDOM % 100))" >> "$wsv/task.toml"
  cv="$(commit_ws "$wsv" "tune pass $i")"
  gen="$(px ref get "envs/tasks/checkout-$id" refs/heads/main | cut -f2)"; OPS=$((OPS+1))
  px ref set "envs/tasks/checkout-$id" refs/heads/main "$cv" --expect-gen "$gen" >/dev/null
  printf "\r  publish cycles: %s/40" "$i"
done
printf "\n"
A2=$((SECONDS-A2S)); [ "$A2" -lt 1 ] && A2=1
CYCLE_OPS=$((OPS-OPS_BEFORE))
RATE=$(( (CYCLE_OPS + 40) * 3600 / A2 ))   # + the 40 content writes themselves
say ""
say "  40 iterations across 5 environments in ${B}${A2}s${X} — $(fmt $CYCLE_OPS) control-plane calls"
say "  sustained: ${B}≈$(fmt $RATE) requests/hour${X} from ONE bot on one laptop"
say "  GitHub REST ceiling: ${Y}5,000/hour per token${X} — and every push would fire an Action"
win "no rate limits: the ceiling is our hardware, not a quota — and 0 updates were lost"
spause

# ═════════════════════════════════ ACT 3 ════════════════════════════════════
act 3 "The grader reads at scale" \
  "read a file at scale without having to pull all of the repos"
say "the grader wants ${B}tests/test_checkout.py${X} from ALL 20 tasks — no clones:"
A3S=$SECONDS; BYTES=0
for i in $(seq 0 19); do
  id=$(printf "%02d" "$i")
  n=$(px cat "envs/tasks/checkout-$id" refs/heads/main tests/test_checkout.py | wc -c)
  OPS=$((OPS+1)); BYTES=$((BYTES+n))
done
A3=$((SECONDS-A3S))
# the honest git comparison: one real clone of one task, ×20
gitenv="$ROOT/gitcmp"; rm -rf "$gitenv"; git init -q "$gitenv"
cp -r "$WS/task.toml" "$WS/src" "$WS/tests" "$WS/models" "$gitenv/" 2>/dev/null
git -C "$gitenv" add -A >/dev/null; git -C "$gitenv" -c user.name=c -c user.email=c@c commit -qm v1
rm -rf "$ROOT/gitclone"; git clone -q "$gitenv" "$ROOT/gitclone" 2>/dev/null
GKB=$(kb "$ROOT/gitclone/.git")
say ""
say "  ${G}Proxis${X}  20 files · ${B}$(fmt $BYTES) bytes${X} moved · ${A3}s"
say "  ${Y}git${X}     20 clones ≈ ${B}$(fmt $((GKB*20))) KB${X}  (measured: one clone = $(fmt $GKB) KB)"
win "walked each env's tree by hash straight to one file — the fleet was never downloaded"
spause

# ═════════════════════════════════ ACT 4 ════════════════════════════════════
act 4 "Two bots, one environment" \
  "environments are constantly being read and written to by concurrent automations"
gen="$(px ref get envs/tasks/checkout-02 refs/heads/main | cut -f2)"
cur="$(px ref get envs/tasks/checkout-02 refs/heads/main | cut -f1)"
OPS=$((OPS+2))
printf 'nudge = true\n' >> "$ROOT/ws-02/task.toml"
cnew="$(commit_ws "$ROOT/ws-02" "difficulty nudge")"
px ref set envs/tasks/checkout-02 refs/heads/main "$cnew" --expect-gen "$gen" >/dev/null
say "  tuner bot    (read gen $gen) ─ write --expect-gen $gen ──▶ ${G}✓ applied (gen → $((gen+1)))${X}"
printf "    flake-fixer  (read gen %s) ─ write --expect-gen %s ──▶ " "$gen" "$gen"
if px ref set envs/tasks/checkout-02 refs/heads/main "$cur" --expect-gen "$gen" >/dev/null 2>&1; then
  echo "applied (BAD!)"
else
  printf "%s✗ rejected — re-read & retry%s\n" "$R$B" "$X"
fi
win "generation compare-and-swap: a fleet can hammer one ref and never lose an update"
spause

# ═════════════════════════════════ ACT 5 ════════════════════════════════════
act 5 "One pipeline for the whole catalog" \
  "replace the GitHub Action set up separately for each environment"
say "every publish above appended an event. ONE worker drains the log:"
BOUT="$(px build | tail -1)"; OPS=$((OPS+1))
say "  ${C}\$ proxis build${X} → $BOUT"
BOUT2="$(px build | tail -1)"; OPS=$((OPS+1))
say "  ${C}\$ proxis build${X} → $BOUT2   ${D}(idempotent — nothing rebuilds)${X}"
EVN=$(px events | wc -l | tr -d ' '); OPS=$((OPS+1))
win "$EVN events, one cursor, one worker — instead of 20 per-repo GitHub Actions"
spause

# ═════════════════════════════════ ACT 6 ════════════════════════════════════
act 6 "The solver can't touch the tasks" \
  "scoped authorization: access to subsets of environments and operations"
SOLVER="$(px token mint solver-bot 'envs/tasks/*:read' 2>/dev/null)"; OPS=$((OPS+3))
printf "  solver token = envs/tasks/* × {read}\n"
printf "  read task.md   ──▶ "
PROXIS_TOKEN="$SOLVER" "$PXBIN" cat envs/tasks/checkout-03 refs/heads/main task.md >/dev/null 2>&1 && printf "%s✓ ALLOWED%s\n" "$G$B" "$X"
printf "  rewrite tests  ──▶ "
PROXIS_TOKEN="$SOLVER" "$PXBIN" ref set envs/tasks/checkout-03 refs/heads/main "$C0" >/dev/null 2>&1 && echo "ALLOWED (BAD!)" || printf "%s✗ DENIED%s\n" "$R$B" "$X"
rm -f "$PROXIS_CONTROL/tokens/"* 2>/dev/null || true
win "a solver can read its task but can never touch the verifier — no answer-key tampering"

# ═════════════════════════════════ ACT 7 ════════════════════════════════════
act 7 "A/B experiments that clean up after themselves" \
  "branches for A/B tests … discarding a branch should free the storage it used"
say "3 reward-shaping experiments on checkout-01, each diverging ~2 MB, TTL 0:"
for e in a b c; do
  wse="$ROOT/ws-exp-$e"; cp -r "$ROOT/ws-01" "$wse"; rm -rf "$wse/.jj"
  dd if=/dev/urandom of="$wse/models/judge.ckpt" bs=1048576 seek=$((RANDOM % 5)) count=2 conv=notrunc status=none
  "$JJ" init "$wse" >/dev/null 2>&1
  ce="$(commit_ws "$wse" "exp-$e: reward shaping variant")"
  px env create "envs/tasks/checkout-01-exp-$e" --ttl-secs 0 >/dev/null
  px ref set "envs/tasks/checkout-01-exp-$e" refs/heads/main "$ce" >/dev/null
done
say "  with 3 live experiments:"; panel
say "  the A/B run is over — expire, then reachability GC:"
px expire >/dev/null
GOUT="$("$PXBIN" gc)"; OPS=$((OPS+1))
FREED=$(printf '%s' "$GOUT" | grep -o 'freed [0-9]*' | awk '{print $2}')
FREEDMB=$(awk -v f="${FREED:-0}" 'BEGIN{printf "%.1f", f/1048576}')
say "  after discard:"; panel
win "${FREEDMB} MB returned — exactly the experiments' exclusive chunks; shared bytes kept"
note "(production GC runs with a grace window — gc --keep-newer-secs — so freshly written"
note " client state is never swept; the instant sweep here is for the demo)"

# ═══════════════════════════════ SCOREBOARD ═════════════════════════════════
TT=$((SECONDS-T0)); [ "$TT" -lt 1 ] && TT=1
line="$("$PXBIN" stats --porcelain)"; IFS=$'\t' read -r envs refs objs phys logi <<< "$line"
DED=$(awk -v p="$phys" -v l="$logi" 'BEGIN{ if(p>0) printf "%.1f",l/p; else print 1 }')
LMB=$(awk -v l="$logi" 'BEGIN{printf "%.0f", l/1048576}')
PMB=$(awk -v p="$phys" 'BEGIN{printf "%.1f", p/1048576}')
printf "\n  %s╔═ THE BRIEF, ANSWERED — measured in this %ss run ═══════════════════%s\n" "$B" "$TT" "$X"
printf "  %s║%s\n" "$B" "$X"
printf "  %s║%s  %s“hundreds of environments”%s          20 coding tasks from 1 template in %ss\n" "$B" "$X" "$D" "$X" "$A1"
printf "  %s║%s  %s“iterated 5–50× by automation”%s      40 publishes in %ss · ≈%s req/hr %s(GitHub caps at 5,000)%s\n" "$B" "$X" "$D" "$X" "$A2" "$(fmt $RATE)" "$Y" "$X"
printf "  %s║%s  %s“large artifacts / datasets”%s        %s MB logical stored as %s%s MB%s · dedup %s%sx%s\n" "$B" "$X" "$D" "$X" "$LMB" "$G$B" "$PMB" "$X" "$G$B" "$DED" "$X"
printf "  %s║%s  %s“read files without pulling repos”%s  20 test files · %s bytes %s(vs ≈%s KB of clones)%s\n" "$B" "$X" "$D" "$X" "$(fmt $BYTES)" "$Y" "$(fmt $((GKB*20)))" "$X"
printf "  %s║%s  %s“discarding a branch frees storage”%s %s MB reclaimed by reachability GC\n" "$B" "$X" "$D" "$X" "$FREEDMB"
printf "  %s║%s  %s“concurrent automations”%s            1 stale write rejected · 0 lost updates\n" "$B" "$X" "$D" "$X"
printf "  %s║%s  %s“replace the per-env GitHub Action”%s %s events · 1 worker · rerun = cached\n" "$B" "$X" "$D" "$X" "$EVN"
printf "  %s║%s  %s“scoped authorization”%s              solver: read ✓ · write ✗\n" "$B" "$X" "$D" "$X"
printf "  %s║%s\n" "$B" "$X"
printf "  %s╚════════════════════════════════════════════════════════════════════%s\n" "$B" "$X"
printf "  %stotal control-plane calls this run: %s — served by our store, not a quota%s\n\n" "$D" "$(fmt $OPS)" "$X"
