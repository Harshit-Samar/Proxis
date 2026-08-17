#!/usr/bin/env bash
# Grade one attempt and record the reward on the commit itself.
#
#   ./swe-demo/grade.sh <env> <ref-or-commit>
#
# The grader never clones and never checks out. It asks Proxis what changed
# between the task's base commit and the attempt (a tree diff, so the cost is
# proportional to the change), pulls just those files out of the store by hash,
# drops them into a pristine sandbox, and runs the verifier. The result is
# attached to the attempt's COMMIT as a note -- so the score is pinned to the
# exact bytes that produced it, and any fork of that commit inherits the grade.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SD="$HERE/swe-demo"
PX="$HERE/target/debug/proxis"
ROOT="$HERE/swe-demo-workdir"
SANDBOX="$ROOT/sandbox"; VENV="$ROOT/venv"; CACHE="$ROOT/.repo-cache"
export PROXIS_CAS="$ROOT/store" PROXIS_CONTROL="$ROOT/control" PYTHONPATH= NO_COLOR=1

ENV_NAME="${1:?usage: grade.sh <env> <ref-or-commit>}"
REF="${2:?usage: grade.sh <env> <ref-or-commit>}"

B=$'\033[1m'; D=$'\033[2m'; G=$'\033[32m'; R=$'\033[31m'; C=$'\033[36m'; Y=$'\033[33m'; X=$'\033[0m'
jq_(){ python3 -c "import json,sys;d=json.load(open('$SD/task/task.json'));print($1)"; }

BASE_REF="$("$PX" ref get "$(jq_ "d['env']")" refs/heads/main | cut -f1)"
mapfile -t F2P < <(jq_ "'\n'.join(d['FAIL_TO_PASS'])")
mapfile -t P2P < <(jq_ "'\n'.join(d['PASS_TO_PASS'])")

printf "\n%s╔═ GRADING %s @ %s%s\n" "$B$C" "$ENV_NAME" "$REF" "$X"

# ── 1. what changed? (tree diff by hash -- no working copy involved) ─────────
printf "%s║%s  %s\$ proxis diff %s <base> %s%s\n" "$C" "$X" "$D" "$ENV_NAME" "$REF" "$X"
CHANGED=()
while read -r mark path; do
  [ -z "${path:-}" ] && continue
  CHANGED+=("$path")
  printf "%s║%s    %s %s\n" "$C" "$X" "$mark" "$path"
done < <("$PX" diff "$ENV_NAME" "$BASE_REF" "$REF" 2>/dev/null || true)

if [ ${#CHANGED[@]} -eq 0 ]; then
  printf "%s║%s  %sno changes vs the task baseline — nothing to grade%s\n" "$C" "$X" "$Y" "$X"
fi

# Guard against a "solution" that edits the verifier instead of the source.
TAMPERED=0
for p in ${CHANGED[@]+"${CHANGED[@]}"}; do
  case "$p" in tests/*) TAMPERED=1;; esac
done

# ── 2. materialize ONLY those files from the store into a pristine sandbox ───
rm -rf "$SANDBOX"; mkdir -p "$SANDBOX"
tar -C "$CACHE" --exclude=.git -cf - . | tar -C "$SANDBOX" -xf -   # pristine baseline
# The cache tree already carries the verifier (setup.sh applied it); re-assert
# it only if something removed it.
grep -q "with_whitespaces" "$SANDBOX/tests/test_security_http_base.py" 2>/dev/null || \
  ( cd "$SANDBOX" && patch -p1 -s < "$SD/task/test_patch.diff" )

for p in ${CHANGED[@]+"${CHANGED[@]}"}; do
  mkdir -p "$SANDBOX/$(dirname "$p")"
  if "$PX" cat "$ENV_NAME" "$REF" "$p" > "$SANDBOX/$p" 2>/dev/null; then
    printf "%s║%s  %spulled %s from the store (no clone)%s\n" "$C" "$X" "$D" "$p" "$X"
  fi
done

# ── 3. run the verifier ─────────────────────────────────────────────────────
cd "$SANDBOX"
run(){ "$VENV/bin/python" -m pytest -q "$@" 2>&1; }

F2P_OUT="$(run "${F2P[@]}" || true)"
F2P_PASS=$(printf "%s" "$F2P_OUT" | grep -oE '[0-9]+ passed' | head -1 | grep -oE '[0-9]+' || echo 0)
P2P_OUT="$(run "${P2P[@]}" || true)"
P2P_PASS=$(printf "%s" "$P2P_OUT" | grep -oE '[0-9]+ passed' | head -1 | grep -oE '[0-9]+' || echo 0)

NF2P=${#F2P[@]}; NP2P=${#P2P[@]}
printf "%s║%s\n" "$C" "$X"
printf "%s║%s  fail_to_pass  %s%s/%s%s   %s\n" "$C" "$X" \
  "$([ "$F2P_PASS" = "$NF2P" ] && echo "$G$B" || echo "$R$B")" "$F2P_PASS" "$NF2P" "$X" \
  "$([ "$F2P_PASS" = "$NF2P" ] && echo "the bug is fixed" || echo "still failing")"
printf "%s║%s  pass_to_pass  %s%s/%s%s   %s\n" "$C" "$X" \
  "$([ "$P2P_PASS" = "$NP2P" ] && echo "$G$B" || echo "$R$B")" "$P2P_PASS" "$NP2P" "$X" \
  "$([ "$P2P_PASS" = "$NP2P" ] && echo "nothing regressed" || echo "REGRESSION")"

REWARD="0.0"; VERDICT="failed"
if [ ${#CHANGED[@]} -eq 0 ]; then
  VERDICT="no changes submitted"
elif [ "$TAMPERED" = 1 ]; then
  VERDICT="rejected: modified the verifier"
elif [ "$F2P_PASS" = "$NF2P" ] && [ "$P2P_PASS" = "$NP2P" ]; then
  REWARD="1.0"; VERDICT="solved"
fi
[ "$TAMPERED" = 1 ] && printf "%s║%s  %s⚠ attempt modified files under tests/ — scored 0%s\n" "$C" "$X" "$R$B" "$X"

# ── 4. pin the grade to the commit that produced it ─────────────────────────
COMMIT="$("$PX" ref get "$ENV_NAME" "$REF" 2>/dev/null | cut -f1 || echo "$REF")"
PAYLOAD="{\"instance_id\":\"$(jq_ "d['instance_id']")\",\"fail_to_pass\":\"$F2P_PASS/$NF2P\",\"pass_to_pass\":\"$P2P_PASS/$NP2P\",\"reward\":$REWARD,\"verdict\":\"$VERDICT\"}"
"$PX" note set "$ENV_NAME" "$REF" grade "$PAYLOAD" >/dev/null
printf "%s║%s  %sgrade pinned to commit %s%s\n" "$C" "$X" "$D" "${COMMIT:0:12}" "$X"
printf "%s╚═ %sreward %s%s  (%s)%s\n\n" "$B$C" "$([ "$REWARD" = "1.0" ] && echo "$G" || echo "$R")" "$REWARD" "$X$B" "$VERDICT" "$X"

[ "$REWARD" = "1.0" ]
