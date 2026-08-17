# A real coding-agent RL task, running on Proxis

This is the demo that speaks Proximal's language: a **real bug from
`fastapi/fastapi`'s history**, packaged as an RL environment in Proxis, attempted
by a **real Claude agent**, and graded by actually running the test suite — with
the reward pinned to the commit that earned it.

**It works.** A Claude agent solved it unassisted in ~100 seconds and scored
**reward 1.0** (fail_to_pass 2/2, pass_to_pass 7/7).

---

## The task

Constructed the same way SWE-bench builds its instances: take a real fix commit,
make its parent the environment, its **test changes the verifier**, and withhold
its **source change** as the answer.

| | |
|---|---|
| instance | `fastapi__fastapi-14786` |
| repo | `fastapi/fastapi` @ `3675e284` (parent of the fix) |
| bug | `Authorization: Bearer  testtoken ` yields the token `" testtoken "` — surrounding whitespace is never stripped |
| reference fix | one expression: `return scheme, param` → `return scheme, param.strip()` |
| FAIL_TO_PASS | 2 tests (must go red → green) |
| PASS_TO_PASS | 7 tests (must stay green) |
| environment | 2,603 files · 36 MB working tree · 28.5 MB in the store |

FastAPI isn't in any public benchmark (I checked SWE-bench Verified, SWE-bench
full, SWE-Gym, R2E-Gym and SWE-smith — none contain it), so this instance was
built from the repository's own history. No docker required; the graded tests run
in under a second.

## Run it

```bash
cargo build
./swe-demo/setup.sh              # fetch the repo, apply the verifier, store it in Proxis
                                 # (ends by proving both target tests FAIL — the bug is real)

./swe-demo/showcase.sh          # EVERY requirement demonstrated on this one environment
./swe-demo/rollout.sh            # fork an attempt → run a Claude agent → grade → promote
./swe-demo/rollout.sh --gold     # deterministic: apply the reference fix instead of an agent
./swe-demo/rollout.sh --lazy     # a plausible-but-wrong fix, to watch it score 0.0
./swe-demo/rollout.sh --manual   # fork an attempt and stop, so you drive the agent yourself
./swe-demo/rollout.sh --cleanup  # expire the attempts and reclaim their storage
```

## What each step demonstrates

| Rollout step | Requirement it exercises |
|---|---|
| `setup.sh` stores 2,603 real files | large artifacts, content-defined chunking |
| fork an attempt environment | branching/forking — **0 bytes copied**, objects unchanged |
| the agent edits a full working copy | native for agents — a *writer* needs a working copy, exactly as with git or jj |
| agent commits with `jj-proxis` | unmodified jj semantics on our storage |
| publish with `--expect-gen` | concurrent automations — compare-and-swap, no lost updates |
| grader runs `proxis diff`, then pulls only the changed file — **294 bytes to grade a 28.5 MB environment**, no checkout | **read a file at scale without cloning** |
| `proxis note set … grade` | reward pinned to the **commit hash**, so any fork inherits it |
| promote to `refs/heads/solution` | a pointer move; no bytes copied |
| `--cleanup` expires attempts and GCs | **discarding a branch frees its storage** — and the promoted winner survives, because a live ref reaches it |

An attempt costs the store **8 new objects (~1.5 KB)** on a 28.5 MB environment.
That is the rollout-ledger economics in one number: thousands of attempts are
essentially free, and each one's score is reproducible from its commit hash.

## Recording it

Run `./swe-demo/setup.sh` beforehand (it fetches ~44 MB and builds a venv), then
record from `rollout.sh`. Good beats, in order:

1. **The task is real** — `setup.sh`'s final step shows both tests failing.
2. **The fork is free** — "objects in store: 5183 → 5183".
3. **The agent works** — it reads the problem statement, reproduces the failure,
   finds `get_authorization_scheme_param`, and fixes it.
4. **The grade** — `fail_to_pass 2/2`, `pass_to_pass 7/7`, `reward 1.0`, pinned
   to the commit.
5. **The receipts** — `proxis events` shows create → fork → push → promote, and
   `proxis cat … refs/heads/solution` prints the agent's fix straight from the
   store.

Optional contrast shot: run `--lazy` first so the audience sees a 0.0 before the
1.0. A failing rollout is *more* convincing than a staged success, and it sets up
why environments need versioning in the first place.

## Who reads without cloning (and who doesn't)

Worth being precise, because it's easy to overclaim. The agent **does** get a
full 36 MB working copy — it is a *writer*, and writers need working copies in
any version control system, git and jj included. Nothing about Proxis changes
that.

The "read a file at scale without pulling all the repos" requirement is about
**readers**: graders, build workers, dashboards, other environments — the things
that vastly outnumber writers and only ever want a file or two. In this demo the
grader is that reader, and it is genuinely clone-free:

```
proxis diff <env> <base> <attempt>   → fastapi/security/utils.py changed
proxis cat  <env> <attempt> <path>   → 294 bytes
```

**294 bytes to grade a 28.5 MB, 2,603-file environment**, with no checkout
anywhere on the machine. Multiply that by a fleet: grading a thousand attempts
across a hundred environments moves kilobytes, not gigabytes. That is the claim,
and the grader is where to point the camera when you make it.

One honest demo shortcut: the agent's workspace is materialized from the local
git cache rather than from the store, because that was the quickest way to stand
the task up. A production agent would materialize its workspace from Proxis
itself (a jj checkout through the backend); the store already serves every byte
required, as `proxis cat` demonstrates.

## How each attempt starts clean

`swe-demo-workdir/workspace/` is the agent's desk, not the environment. The
environment lives in `store/` + `control/`; the workspace is scratch space.

At the start of **every** attempt, `rollout.sh` deletes the workspace entirely
and re-extracts it from `.repo-cache/`, which is pinned at the base commit with
the verifier applied and the bug present. So after a successful run the file on
disk shows `param.strip()`, and the moment you launch the next attempt it is
back to `return scheme, param`.

The `.jj` directory is deleted too. Keeping it would let attempt N read attempt
N-1's solution straight out of local history (`jj diff -r @-`) — answer leakage
that would quietly invalidate every rollout after the first. Grading compares
trees rather than ancestry, so a parentless commit grades identically.

## If the agent does nothing

A headless `claude -p` starts with **no tool permissions**, so an agent will
diagnose the bug correctly and then report that it could not write the file or
run the tests. `rollout.sh` now grants exactly the tools the task needs:

```
--permission-mode acceptEdits --allowedTools "Bash Edit Write Read Glob Grep"
```

If your Claude version still refuses, override it:

```bash
PROXIS_CLAUDE_FLAGS="--permission-mode bypassPermissions" ./swe-demo/rollout.sh
```

The script also refuses to publish an empty version: if the attempt changed
nothing, it stops and says so rather than grading a no-op as a failed attempt.

## Honest notes

- Agent runs are nondeterministic. This task was chosen because it is highly
  solvable (the failing assertion literally prints `' testtoken ' != 'testtoken'`),
  but `--gold` exists as a deterministic fallback for recording.
- FastAPI's *full* suite needs optional dependencies we don't install; the graded
  subset is scoped to the FAIL_TO_PASS/PASS_TO_PASS lists, which is exactly what
  SWE-bench does.
- This machine leaks a system `PYTHONPATH` that shadows the virtualenv. Every
  script sets `PYTHONPATH=` explicitly; keep that if you adapt them.
