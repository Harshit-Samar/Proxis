# Mission: fix a real FastAPI bug, versioned in Proxis

You are a coding agent working inside an RL environment. The environment is a
real snapshot of `fastapi/fastapi` with a real bug and a real test suite, stored
in Proxis (a version control system for RL environments). Your job is to make
the failing tests pass and publish your fix.

## Your tools

```bash
cd ~/assignments/proxis
export PROXIS_CAS="$PWD/swe-demo-workdir/store"
export PROXIS_CONTROL="$PWD/swe-demo-workdir/control"
export JJ_CONFIG="$PWD/swe-demo-workdir/jj.toml"
export PYTHONPATH=                              # this box leaks a system PYTHONPATH
JJ=./target/debug/jj-proxis    # version control client
PX=./target/debug/proxis       # control plane: read files, refs, forks, notes
ENV=envs/swe/fastapi-14786     # the task environment
WS=swe-demo-workdir/workspace  # your editable working copy
VENV=swe-demo-workdir/venv     # python with the test dependencies
```

Rules:
- Use ONLY `$JJ` and `$PX` for version control. Never system git, never `jj`.
- Edit files under `$WS` only.
- **Do not modify anything under `tests/`.** The test suite is the verifier;
  changing it scores zero. Fix the source.

## The task

1. **Read the problem statement out of the store, without cloning anything:**
   ```bash
   $PX cat $ENV refs/heads/main task/problem_statement.md   # if present
   ```
   If that path does not exist, read `swe-demo/task/problem_statement.md` from
   the repository instead. It describes an `Authorization` header bug.

2. **Reproduce it.** The two tests that must go from failing to passing are:
   ```
   tests/test_security_http_base.py::test_security_http_base_with_whitespaces
   tests/test_security_oauth2_authorization_code_bearer.py::test_token_with_whitespaces
   ```
   Run them from inside the workspace:
   ```bash
   cd $WS && ../venv/bin/python -m pytest -q <test ids>
   ```
   Read the assertion output carefully — it shows exactly what is wrong.

3. **Find and fix the cause in the source.** Explore with `$PX ls` and `$PX cat`
   to read published files straight from the store, or read the workspace files
   directly. The fix is small. Keep it minimal and idiomatic; do not reformat
   unrelated code.

4. **Verify locally** that the two tests now pass and that these seven still do:
   ```
   tests/test_security_http_base.py::test_security_http_base
   tests/test_security_http_base.py::test_security_http_base_no_credentials
   tests/test_security_http_base.py::test_openapi_schema
   tests/test_security_oauth2_authorization_code_bearer.py::test_no_token
   tests/test_security_oauth2_authorization_code_bearer.py::test_incorrect_token
   tests/test_security_oauth2_authorization_code_bearer.py::test_token
   tests/test_security_oauth2_authorization_code_bearer.py::test_openapi_schema
   ```

5. **Commit and publish your attempt.** Commit in the workspace, then point the
   attempt environment's ref at your new commit using a safe compare-and-swap:
   ```bash
   ( cd $WS && $JJ commit -m "fix: strip whitespace from Authorization credentials" )
   COMMIT=$( cd $WS && $JJ log --no-graph -r @- -T commit_id )
   GEN=$($PX ref get $ATTEMPT_ENV refs/heads/main | cut -f2)
   $PX ref set $ATTEMPT_ENV refs/heads/main "$COMMIT" --expect-gen "$GEN"
   ```
   `$ATTEMPT_ENV` is given to you when you are launched (an ephemeral fork of the
   task environment). If it was not given, use `$ENV`.

6. **Report** the commit id you published and a one-line summary of the fix.

Do not run the grader yourself — it runs after you finish.
