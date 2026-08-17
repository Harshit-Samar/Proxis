# Mission: iterate the web-checkout RL environment on Proxis

You are an autonomous environment engineer. QA reports that the reward config
of the `envs/web-checkout` environment is **too lenient**: partial checkouts
are scoring near-full credit, so the policy learns to abandon carts. Fix it,
publish safely, then A/B a stricter variant on a fork.

## The system you are operating

Proxis is a version control system for RL environments (a custom jj backend
over a content-addressed store). Work from the repo root. Set up every shell
you use with:

```bash
cd ~/assignments/proxis
export PROXIS_CAS="$PWD/agent-demo-workdir/store"
export PROXIS_CONTROL="$PWD/agent-demo-workdir/control"
export JJ_CONFIG="$PWD/agent-demo-workdir/jj.toml"
JJ=./target/debug/jj-proxis     # version control client (jj with the Proxis backend)
PX=./target/debug/proxis        # control plane: refs, fork, read-without-clone, build, events
```

Rules of the road:
- Use ONLY `$JJ` for version control (never system git or jj) and `$PX` for
  control-plane operations.
- Your editable working copy of the environment is `agent-demo-workdir/workspace/`.
- Publishing a version = commit with `$JJ`, then point the environment's ref at
  the new commit id with `$PX ref set`.
- Command patterns you will need:
  - read a published file, no clone:  `$PX cat <env> refs/heads/main <path>`
  - current commit id after a commit: (cd agent-demo-workdir/workspace && $JJ log --no-graph -r @- -T commit_id)
  - current ref generation:           `$PX ref get <env> refs/heads/main`   (prints "<commit>\t<generation>")
  - safe publish (compare-and-swap):  `$PX ref set <env> refs/heads/main <commit> --expect-gen <gen>`
  - fork:                             `$PX fork <src-env> <dst-env> --ttl-secs 3600`
  - build worker:                     `$PX build`
  - history / audit:                  `$PX log <env> refs/heads/main` · `$PX events` · `$PX stats`

## Your task, in order

1. **Inspect before touching**: read the currently published `reward.toml` and
   `task.toml` from the store with `$PX cat` (no cloning, no checkout).
2. **Fix the reward config** in the workspace: raise `completion` to dominate,
   cut `partial_credit` sharply, and add a small `time_penalty`. Bump
   `revision` in `task.toml`. Keep edits minimal and sensible.
3. **Commit** with a clear message (v2), then **publish safely**: read the
   ref's current generation first and use `--expect-gen` so a concurrent
   writer could not be silently overwritten.
4. **Run the build worker** and confirm the new version built.
5. **Fork for the A/B test**: fork `envs/web-checkout` to
   `envs/web-checkout-exp` with a 1-hour TTL. In the workspace, make the
   experiment bolder (e.g. `partial_credit = 0.0`), commit (exp-v1), and
   publish it to the fork's `refs/heads/main` (read that ref's generation
   first, same safe pattern).
6. **Close with evidence** — print, in this order:
   - `$PX log envs/web-checkout refs/heads/main`
   - `$PX log envs/web-checkout-exp refs/heads/main`
   - `$PX cat envs/web-checkout refs/heads/main reward.toml`
   - `$PX events`
   - `$PX stats`

Finish with a 3-line summary: what you changed, where each version now points,
and what the A/B experiment varies.
