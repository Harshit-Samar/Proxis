#!/usr/bin/env bash
# Seed the store for the "an agent operates Proxis" recording.
# Creates a fresh shared store + one published environment with a reward config
# that QA considers too lenient — the agent's mission is to fix and A/B it.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
JJ="$HERE/target/debug/jj-proxis"
PX="$HERE/target/debug/proxis"
ROOT="$HERE/agent-demo-workdir"

rm -rf "$ROOT"; mkdir -p "$ROOT"
export PROXIS_CAS="$ROOT/store" PROXIS_CONTROL="$ROOT/control"
printf '[user]\nname="Seed Bot"\nemail="seed@proxis.dev"\n[ui]\npaginate="never"\n[snapshot]\nmax-new-file-size="64MiB"\n' > "$ROOT/jj.toml"
export JJ_CONFIG="$ROOT/jj.toml"

A="$ROOT/workspace"
"$JJ" init "$A" >/dev/null

cat > "$A/task.toml" <<'EOF'
[task]
name = "web-checkout"
description = "Agent must complete a checkout flow against the demo shop."
revision = 1
EOF

cat > "$A/reward.toml" <<'EOF'
[reward]
completion = 0.4
partial_credit = 0.6
time_penalty = 0.0
EOF

mkdir -p "$A/environment"
cat > "$A/environment/docker-compose.yaml" <<'EOF'
services:
  app: { build: . }
  db:  { image: postgres:16 }
EOF

# an 8 MB judge checkpoint: makes the closing `proxis stats` shot meaningful —
# after the fork, two refs share these bytes and dedup reads ~2.0x
mkdir -p "$A/models"
head -c 8388608 /dev/urandom > "$A/models/judge.ckpt"

( cd "$A" && "$JJ" commit -m "v1: initial environment" >/dev/null 2>&1 )
C="$( cd "$A" && "$JJ" log --no-graph -r @- -T commit_id )"
"$PX" env create envs/web-checkout >/dev/null
"$PX" ref set envs/web-checkout refs/heads/main "$C" >/dev/null
"$PX" build >/dev/null

echo "seeded: envs/web-checkout @ ${C:0:12} (v1 built)"
echo "workspace: $ROOT/workspace"
echo
echo "now hand agent-demo/TASK.md to the agent, e.g.:"
echo '  claude -p "$(cat agent-demo/TASK.md)"'
