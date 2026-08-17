#!/usr/bin/env bash
# Build a REAL coding-agent RL environment in Proxis from a real FastAPI bug.
#
# The environment is fastapi/fastapi at the parent of the fix commit, with the
# fix commit's TEST changes applied (the verifier) and its SOURCE change withheld
# (the bug). Solving it is a genuine SWE-bench-style task: two tests must flip
# from failing to passing while seven keep passing.
#
#   ./swe-demo/setup.sh          prepare the environment + grading sandbox
#   ./swe-demo/setup.sh --reset  same, but re-fetch the repo from scratch
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SD="$HERE/swe-demo"
JJ="$HERE/target/debug/jj-proxis"
PX="$HERE/target/debug/proxis"
[ -x "$JJ" ] && [ -x "$PX" ] || { echo "build first: cargo build"; exit 1; }

ROOT="$HERE/swe-demo-workdir"
CACHE="$ROOT/.repo-cache"          # a git clone, used ONCE to fetch the snapshot
WS="$ROOT/workspace"               # the agent's editable working copy (jj-backed)
SANDBOX="$ROOT/sandbox"            # where the grader runs tests
VENV="$ROOT/venv"
export PROXIS_CAS="$ROOT/store" PROXIS_CONTROL="$ROOT/control"
export JJ_CONFIG="$ROOT/jj.toml" NO_COLOR=1
export PYTHONPATH=                 # this box leaks a system PYTHONPATH; keep venvs honest

B=$'\033[1m'; D=$'\033[2m'; G=$'\033[32m'; C=$'\033[36m'; X=$'\033[0m'
step(){ printf "\n%s▸ %s%s\n" "$B$C" "$*" "$X"; }
ok(){   printf "  %s✓ %s%s\n" "$G" "$*" "$X"; }
note(){ printf "  %s%s%s\n" "$D" "$*" "$X"; }

REPO_URL="https://github.com/fastapi/fastapi"
BASE_COMMIT="$(python3 -c "import json;print(json.load(open('$SD/task/task.json'))['base_commit'])")"
ENV_NAME="$(python3 -c "import json;print(json.load(open('$SD/task/task.json'))['env'])")"

[ "${1:-}" = "--reset" ] && rm -rf "$CACHE"
rm -rf "$ROOT/store" "$ROOT/control" "$WS" "$SANDBOX"
mkdir -p "$ROOT"
printf '[user]\nname="SWE Bot"\nemail="swe@proxis.dev"\n[ui]\npaginate="never"\n[snapshot]\nmax-new-file-size="64MiB"\n' > "$ROOT/jj.toml"

step "1/5  fetch fastapi/fastapi @ ${BASE_COMMIT:0:12}"
if [ ! -d "$CACHE/.git" ]; then
  note "cloning (once; cached in $CACHE)"
  git clone -q --filter=blob:none "$REPO_URL" "$CACHE"
fi
# reset --hard, not checkout: `git checkout <same commit>` preserves local
# modifications, so re-running setup would apply the verifier patch a second time.
git -C "$CACHE" reset -q --hard "$BASE_COMMIT"
git -C "$CACHE" clean -qfd
ok "checked out $(git -C "$CACHE" log -1 --format='%h %s' | cut -c1-60)"

step "2/5  apply the verifier (the fix commit's TEST changes only)"
git -C "$CACHE" apply "$SD/task/test_patch.diff"
ok "test patch applied — the bug's source fix is NOT in this tree"

step "3/5  store it as a Proxis environment"
mkdir -p "$WS"
# Copy the snapshot WITHOUT .git: Proxis is the version control system here,
# and it also keeps the agent from reading the answer out of git history.
tar -C "$CACHE" --exclude=.git -cf - . | tar -C "$WS" -xf -
"$JJ" init "$WS" >/dev/null 2>&1 || { rm -rf "$WS/.jj"; "$JJ" init "$WS" >/dev/null; }
( cd "$WS" && "$JJ" commit -m "fastapi@${BASE_COMMIT:0:12} + verifier for #14786" >/dev/null 2>&1 )
COMMIT="$( cd "$WS" && "$JJ" log --no-graph -r @- -T commit_id )"
"$PX" env create "$ENV_NAME" >/dev/null 2>&1 || true
"$PX" ref set "$ENV_NAME" refs/heads/main "$COMMIT" >/dev/null
ok "$ENV_NAME refs/heads/main -> ${COMMIT:0:12}"
note "$(find "$WS" -path "$WS/.jj" -prune -o -type f -print | wc -l | tr -d ' ') files · $(du -sh --exclude=.jj "$WS" | cut -f1) working tree"
"$PX" stats | sed 's/^/  /'

step "4/5  grading sandbox + virtualenv"
mkdir -p "$SANDBOX"
tar -C "$CACHE" --exclude=.git -cf - . | tar -C "$SANDBOX" -xf -
if [ ! -x "$VENV/bin/python" ]; then
  python3 -m venv "$VENV"
  # Install the dependency set only. The sandbox's own ./fastapi shadows the
  # installed copy when pytest runs from the sandbox root, so the grader can
  # swap source files without reinstalling anything.
  "$VENV/bin/python" -m pip install -q "fastapi==0.128.0" pytest httpx dirty_equals
fi
ok "venv ready ($("$VENV/bin/python" -m pytest --version 2>&1 | head -1))"

step "5/5  verify the task is real: the verifier must FAIL on the stored tree"
cd "$SANDBOX"
F2P=$(python3 -c "import json;print(' '.join(json.load(open('$SD/task/task.json'))['FAIL_TO_PASS']))")
set +e
OUT=$("$VENV/bin/python" -m pytest -q $F2P 2>&1 | tail -3)
set -e
printf "%s\n" "$OUT" | sed 's/^/  /'
if printf "%s" "$OUT" | grep -q "2 failed"; then
  ok "both FAIL_TO_PASS tests fail as expected — the bug is present"
else
  echo "  UNEXPECTED: the verifier did not fail; the task is not set up correctly"; exit 1
fi

cat <<EOF

${B}Environment ready.${X}
  ${D}environment${X}  $ENV_NAME  (refs/heads/main -> ${COMMIT:0:12})
  ${D}store${X}        $ROOT/store
  ${D}agent works in${X} $WS

Next:
  ${C}./swe-demo/rollout.sh${X}                 run one full rollout (agent → grade → promote)
  ${C}cat swe-demo/TASK.md${X}                  the mission you hand to the agent
EOF
