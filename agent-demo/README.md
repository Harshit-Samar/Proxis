# The meta-demo: a real agent operates Proxis

The strongest possible proof of "native for agents": an actual coding agent
(Claude Code) runs the full environment-iteration loop through `jj-proxis` and
`proxis` — inspect → fix → commit → safe publish → build → fork → A/B →
publish — while you record it.

**This works.** The exact task in `TASK.md` has been executed end-to-end by a
real agent twice (≈90–150 s, 10–16 tool calls). Both runs: correct
compare-and-swap publishes, a 0-byte fork with TTL, both versions built, and a
clean 4-event audit trail. No human intervention.

## Record it

```bash
# 1. build + seed (idempotent — safe to re-run between takes)
cargo build
./agent-demo/setup.sh

# 2. optional but great on camera: the web console in WATCH MODE, tailing the
#    agent's store live — its event tape and store bars update as the agent works
PROXIS_UI_ROOT=$PWD/agent-demo-workdir python3 demo-ui/server.py   # → localhost:7777
#    (browser next to the terminal; the "live log" drawer streams every store
#     event — push, fork — within a second of the agent causing it)

# 3. hand the mission to Claude Code, on camera — pick one:
claude -p "$(cat agent-demo/TASK.md)"      # headless: compact action-by-action printout
claude                                     # interactive: paste TASK.md as the prompt
```

The agent needs ~2 minutes. Re-running `setup.sh` resets everything for
another take (restart the watch server after a reset).

## Shot list (60–90 s final cut)

1. **Setup (5 s):** `./agent-demo/setup.sh` — "one environment, published, built."
2. **The handoff (5 s):** the one command giving the agent its mission. Say:
   *"QA says the reward is too lenient. I'm not fixing it — the agent is."*
3. **The loop (30–40 s, speed up dead air):** split screen — agent terminal on
   one side, the watch-mode console on the other, its event tape ticking as
   commands land. The agent visibly
   - reads the published config with `proxis cat` — **no clone**
   - edits, commits with `jj-proxis`, reads the ref generation, publishes with
     `--expect-gen` — **safe concurrent write, unprompted discipline**
   - runs `proxis build` — **the pipeline fires**
   - forks with `--ttl-secs 3600` and publishes the A/B variant — **0 bytes**
4. **The receipts (15–20 s):** run these yourself after the agent finishes:
   ```bash
   export PROXIS_CAS="$PWD/agent-demo-workdir/store" PROXIS_CONTROL="$PWD/agent-demo-workdir/control"
   ./target/debug/proxis events    # the audit trail: create → push → fork → push
   ./target/debug/proxis stats     # 2 envs · 16 MB logical · 8 MB physical · dedup 2.0×
   ```
   Closing line: *"An autonomous agent just versioned, published, built, and
   A/B-forked an RL environment — and the store has the receipts."*

## If a take goes sideways

Agents are nondeterministic. The task prompt is engineered to converge (exact
command contract, ordered steps), but if a run stalls: `./agent-demo/setup.sh`
and go again. For a fully deterministic fallback, script the same commands from
`TASK.md` by hand — every one of them is copy-pasteable.
