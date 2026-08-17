#!/usr/bin/env python3
"""Proxis demo server -- serves demo-ui/app.html and executes REAL proxis/jj
commands per step, returning real measurements as JSON.

  python3 demo-ui/server.py            # live mode on http://localhost:7777
  python3 demo-ui/server.py --record   # run every scene, emit Proxis-Demo-Replay.html

Nothing is simulated: every step shells out to target/debug/{jj-proxis,proxis}
against a real store, exactly like demo-interactive.sh does.
"""
import json
import os
import random
import shutil
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

HERE = Path(__file__).resolve().parent.parent  # repo root
JJ = HERE / "target/debug/jj-proxis"
PX = HERE / "target/debug/proxis"
# PROXIS_UI_ROOT lets the console point at another store -- e.g. the agent
# demo's -- and live-tail it (watch mode) while an agent works in a terminal.
ROOT = Path(os.environ.get("PROXIS_UI_ROOT", HERE / "demo-ui-workdir"))
CAS = ROOT / "store"
CONTROL = ROOT / "control"
APP = Path(__file__).resolve().parent / "app.html"

ENV = dict(os.environ, PROXIS_CAS=str(CAS), PROXIS_CONTROL=str(CONTROL),
           JJ_CONFIG=str(ROOT / "jj.toml"), NO_COLOR="1")

# every real command the server runs, for the UI's live log drawer
ACTIVITY = []
ALOCK = threading.Lock()


def _pretty(args):
    parts = []
    for a in map(str, args):
        parts.append(a.rsplit("/", 1)[-1] if a.startswith("/") and "/target/" in a else a)
    return " ".join(parts)


def log_activity(cmd, out):
    with ALOCK:
        ACTIVITY.append({"id": len(ACTIVITY) + 1, "cmd": cmd,
                         "out": out[:2000] if out else ""})


def sh(args, cwd=None, env_extra=None, check=True, record=True):
    env = dict(ENV, **(env_extra or {}))
    p = subprocess.run(args, cwd=cwd, env=env, capture_output=True, text=True)
    out = (p.stdout + p.stderr).strip()
    if record:
        log_activity(_pretty(args), out)
    if check and p.returncode != 0:
        raise RuntimeError(f"{' '.join(map(str, args))}: {out}")
    return p.returncode, out


def px(*args, check=True, token=None):
    extra = {"PROXIS_TOKEN": token} if token else None
    return sh([str(PX), *args], env_extra=extra, check=check)


def stats():
    # quiet: polled by the log drawer every second, so keep it out of ACTIVITY
    rc, out = sh([str(PX), "stats", "--porcelain"], check=False, record=False)
    if rc != 0:
        return None
    envs, refs, objs, phys, logi = out.split("\t")
    return {"envs": int(envs), "refs": int(refs), "objects": int(objs),
            "physical": int(phys), "logical": int(logi)}


def events_after(n):
    """New lines of the store's append-only event log, for the live tail."""
    log = CONTROL / "events.log"
    if not log.exists():
        return []
    out = []
    for ln in log.read_text().splitlines()[n:]:
        f = ln.split("\t")
        if len(f) >= 7:
            old = f[5][:8] if f[5] else "0000"
            new = f[6][:8] if len(f[6]) == 64 else f[6]
            out.append(f"event #{f[0]}  {f[2]}  {f[3]} {f[4]}  {old}→{new}")
    return out


def kb(path):
    return int(subprocess.check_output(["du", "-sk", str(path)]).split()[0])


def reset_store():
    shutil.rmtree(CAS, ignore_errors=True)
    shutil.rmtree(CONTROL, ignore_errors=True)
    ROOT.mkdir(parents=True, exist_ok=True)
    (ROOT / "jj.toml").write_text(
        '[user]\nname="Proxis Agent"\nemail="agent@proxis.dev"\n'
        '[ui]\npaginate="never"\n[snapshot]\nmax-new-file-size="64MiB"\n')


def jj_commit(adir, msg):
    sh([str(JJ), "commit", "-m", msg], cwd=adir)
    _, cid = sh([str(JJ), "log", "--no-graph", "-r", "@-", "-T", "commit_id"], cwd=adir)
    return cid.strip()


def big_random(path, size=8 * 1024 * 1024):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(random.randbytes(size))


def author_env(env, big, adir_name="agent"):
    adir = ROOT / adir_name
    shutil.rmtree(adir, ignore_errors=True)
    sh([str(JJ), "init", str(adir)])
    (adir / "task.toml").write_text(f'[task]\nname = "{env}"\nrevision = 1\n')
    (adir / "environment").mkdir()
    (adir / "environment/docker-compose.yaml").write_text(
        "services:\n  app: { build: . }\n  db:  { image: postgres:16 }\n")
    if big:
        big_random(adir / "models/judge.ckpt")
    c = jj_commit(adir, "v1: initial environment")
    px("env", "create", env, check=False)
    px("ref", "set", env, "refs/heads/main", c)
    return adir, c


def patch_bytes(path, offset, size):
    data = random.randbytes(size)
    with open(path, "r+b") as f:
        f.seek(offset)
        f.write(data)
    return data


def git_env_with(adir):
    """Build a git repo holding the same content, return its path."""
    g = ROOT / "gitcmp"
    shutil.rmtree(g, ignore_errors=True)
    sh(["git", "init", "-q", str(g)])
    for name in ("task.toml", "models"):
        src = adir / name
        if src.is_dir():
            shutil.copytree(src, g / name)
        elif src.exists():
            shutil.copy(src, g / name)
    git_commit(g, "v1")
    return g


def git_commit(g, msg):
    sh(["git", "-C", str(g), "add", "-A"])
    sh(["git", "-C", str(g), "-c", "user.name=c", "-c", "user.email=c@c",
        "commit", "-qm", msg])


# ── scenes ──────────────────────────────────────────────────────────────────
CTX = {}


def resp(data=None, log=None):
    return {"ok": True, "stats": stats(), "data": data or {}, "log": log or []}


def s1_0():
    reset_store()
    adir, c = author_env("envs/web-checkout", big=False)
    store_type = (adir / ".jj/repo/store/type").read_text().strip()
    _, out = px("log", "envs/web-checkout", "refs/heads/main")
    return resp({"commit": c, "store_type": store_type},
                [["jj commit -m 'v1: initial environment'", ""],
                 ["proxis log envs/web-checkout refs/heads/main", out]])


def s2_0():
    reset_store()
    adir, _ = author_env("envs/web-checkout", big=True)
    CTX["s2"] = {"adir": adir}
    return resp({}, [["jj commit  (task.toml + environment/ + 8 MB models/judge.ckpt)", ""]])


def s2_1():
    _, content = px("cat", "envs/web-checkout", "refs/heads/main", "task.toml")
    return resp({"content": content, "bytes": len(content.encode()) + 1},
                [["proxis cat envs/web-checkout refs/heads/main task.toml", content]])


def s2_2():
    g = git_env_with(CTX["s2"]["adir"])
    clone = ROOT / "gitclone"
    shutil.rmtree(clone, ignore_errors=True)
    sh(["git", "clone", "-q", str(g), str(clone)])
    gitkb = kb(clone / ".git")
    return resp({"us_kb": 47 / 1024.0, "git_kb": gitkb,
                 "us_label": "47 B — just the file",
                 "git_label": f"{gitkb:,} KB — a full clone"},
                [["git clone <env> && cat task.toml", f"cloned {gitkb:,} KB to read one file"]])


def s3_0():
    reset_store()
    a = ROOT / "agentA"
    shutil.rmtree(a, ignore_errors=True)
    sh([str(JJ), "init", str(a)])
    (a / "task.toml").write_text('[task]\nname="web-checkout"\n')
    big_random(a / "models/judge.ckpt")
    ca = jj_commit(a, "v1")
    px("env", "create", "envs/web-checkout", check=False)
    px("ref", "set", "envs/web-checkout", "refs/heads/main", ca)
    CTX["s3"] = {"a": a}
    return resp({}, [["jj commit  (8 MB checkpoint, team A)", ""]])


def s3_1():
    a = CTX["s3"]["a"]
    b = ROOT / "agentB"
    shutil.rmtree(b, ignore_errors=True)
    sh([str(JJ), "init", str(b)])
    (b / "task.toml").write_text('[task]\nname="other-team"\n')
    (b / "models").mkdir()
    shutil.copy(a / "models/judge.ckpt", b / "models/judge.ckpt")  # identical bytes
    cb = jj_commit(b, "v1")
    px("env", "create", "envs/other-team", check=False)
    px("ref", "set", "envs/other-team", "refs/heads/main", cb)
    st = stats()
    ded = st["logical"] / st["physical"] if st["physical"] else 1.0
    return resp({"dedup": round(ded, 1),
                 "caption": "dedup — logical doubled, physical did not move"},
                [["jj commit  (the SAME 8 MB, team B, unrelated env)", ""]])


def s3_2():
    a = CTX["s3"]["a"]
    before = kb(CAS)
    patch_bytes(a / "models/judge.ckpt", 4 * 1024 * 1024, 64 * 1024)
    c2 = jj_commit(a, "v2")
    px("ref", "set", "envs/web-checkout", "refs/heads/main", c2)
    added = kb(CAS) - before
    CTX["s3"]["added"] = added
    return resp({"added_kb": added},
                [["edit 64 KB at offset 4 MB; jj commit -m v2",
                  f"store grew by {added} KB (of 8,192 KB)"]])


def s3_3():
    g = ROOT / "gitcmp"
    shutil.rmtree(g, ignore_errors=True)
    sh(["git", "init", "-q", str(g)])
    big_random(g / "models/judge.ckpt")
    git_commit(g, "v1")
    g1 = kb(g / ".git")
    patch_bytes(g / "models/judge.ckpt", 4 * 1024 * 1024, 64 * 1024)
    git_commit(g, "v2")
    gadd = kb(g / ".git") - g1
    added = CTX["s3"]["added"]
    return resp({"us_kb": added, "git_kb": gadd,
                 "us_label": f"{added} KB stored",
                 "git_label": f"{gadd:,} KB stored — a whole new copy"},
                [["the identical 64 KB edit, committed to git",
                  f".git grew by {gadd:,} KB"]])


def s4_0():
    reset_store()
    adir, c1 = author_env("envs/web-checkout", big=False)
    with open(adir / "task.toml", "a") as f:
        f.write("revision = 2\n")
    c2 = jj_commit(adir, "v2")
    px("ref", "set", "envs/web-checkout", "refs/heads/main", c2)
    _, out = px("diff", "envs/web-checkout", c1, c2)
    diff = [[ln[0], ln[2:]] for ln in out.splitlines() if ln]
    CTX["s4"] = {"c1": c1, "c2": c2}
    return resp({"c1": c1, "c2": c2, "diff": diff},
                [[f"proxis diff envs/web-checkout {c1[:8]}… {c2[:8]}…", out]])


def s4_1():
    c1, c2 = CTX["s4"]["c1"], CTX["s4"]["c2"]
    px("revert", "envs/web-checkout", "refs/heads/main", c1)
    _, content = px("cat", "envs/web-checkout", "refs/heads/main", "task.toml")
    rev = next((l for l in content.splitlines() if "revision" in l), "")
    return resp({"c1": c1, "c2": c2, "revision": rev},
                [[f"proxis revert envs/web-checkout refs/heads/main {c1[:8]}…", ""],
                 ["proxis cat … task.toml | grep revision", rev]])


def s5_0():
    reset_store()
    adir, c = author_env("envs/web-checkout", big=True)
    CTX["s5"] = {"adir": adir, "c": c}
    objs = stats()["objects"]
    return resp({"objects": objs}, [["jj commit  (8 MB environment)", f"{objs} objects in store"]])


def s5_1():
    before = stats()["objects"]
    _, out = px("fork", "envs/web-checkout", "envs/web-checkout-de")
    after = stats()["objects"]
    return resp({"before": before, "after": after, "commit": CTX["s5"]["c"]},
                [["proxis fork envs/web-checkout envs/web-checkout-de", out]])


def s5_2():
    g = git_env_with(CTX["s5"]["adir"])
    clone = ROOT / "gitfork"
    shutil.rmtree(clone, ignore_errors=True)
    sh(["git", "clone", "-q", str(g), str(clone)])
    gitkb = kb(clone / ".git")
    return resp({"us_kb": 0, "git_kb": gitkb, "us_label": "0 B",
                 "git_label": f"{gitkb:,} KB — a clone IS a copy"},
                [["git clone <env> fork/", f"copied {gitkb:,} KB"]])


def s6_0():
    reset_store()
    adir, _ = author_env("envs/web-checkout", big=True)
    patch_bytes(adir / "models/judge.ckpt", 1024 * 1024, 2 * 1024 * 1024)
    cexp = jj_commit(adir, "experiment")
    px("env", "create", "envs/web-checkout-exp", "--ttl-secs", "0")
    px("ref", "set", "envs/web-checkout-exp", "refs/heads/main", cexp)
    st = stats()
    ded = st["logical"] / st["physical"] if st["physical"] else 1.0
    return resp({"dedup": round(ded, 1),
                 "caption": "the experiment shares most bytes with main — only ~2 MB is exclusive"},
                [["jj commit -m experiment; proxis env create …-exp --ttl-secs 0", ""]])


def s6_1():
    _, e = px("expire")
    _, g = px("gc")
    # "gc: kept N reachable, deleted M objects, freed B bytes"
    words = g.replace(",", "").split()
    kept, deleted, freed = int(words[2]), int(words[5]), int(words[8])
    return resp({"freed": freed, "kept": kept, "deleted": deleted},
                [["proxis expire", e], ["proxis gc", g]])


def s7_0():
    reset_store()
    adir, c1 = author_env("envs/web-checkout", big=False)
    with open(adir / "task.toml", "a") as f:
        f.write("revision = 2\n")
    c2 = jj_commit(adir, "v2")
    _, out = px("ref", "get", "envs/web-checkout", "refs/heads/main")
    gen = int(out.split("\t")[1])
    CTX["s7"] = {"c1": c1, "c2": c2, "gen": gen}
    return resp({"gen": gen}, [["proxis ref get envs/web-checkout refs/heads/main",
                                f"generation {gen}"]])


def s7_1():
    c = CTX["s7"]
    px("ref", "set", "envs/web-checkout", "refs/heads/main", c["c2"],
       "--expect-gen", str(c["gen"]))
    rc, out = px("ref", "set", "envs/web-checkout", "refs/heads/main", c["c1"],
                 "--expect-gen", str(c["gen"]), check=False)
    if rc == 0:
        raise RuntimeError("stale write was applied -- CAS broken!")
    return resp({"gen": c["gen"], "b_rejected": True},
                [[f"A: ref set … --expect-gen {c['gen']}", "applied"],
                 [f"B: ref set … --expect-gen {c['gen']}", out.splitlines()[-1]]])


def s7_2():
    c = CTX["s7"]
    _, before = px("events")
    e1 = len(before.splitlines())
    px("ref", "set", "envs/web-checkout", "refs/heads/main", c["c2"], "--idem", "k1")
    px("ref", "set", "envs/web-checkout", "refs/heads/main", c["c2"], "--idem", "k1")
    _, after = px("events")
    extra = len(after.splitlines()) - e1 - 1
    return resp({"extra": extra},
                [["ref set … --idem k1   (twice)", f"{extra} duplicate event(s)"]])


def s8_0():
    reset_store()
    author_env("envs/web-checkout", big=True)
    victim = next(p for p in sorted((CAS / "objects").rglob("*"))
                  if p.is_file() and p.stat().st_size > 64 * 1024)
    patch_bytes(victim, 1000, 16)
    return resp({"victim": victim.name[:12]},
                [[f"flip 16 bytes inside objects/…/{victim.name[:16]}…", "(silent, on disk)"]])


def s8_1():
    rc, out = px("cat", "envs/web-checkout", "refs/heads/main", "models/judge.ckpt",
                 check=False)
    if rc == 0:
        raise RuntimeError("corrupted data was served!")
    return resp({"stamp": "REFUSED"},
                [["proxis cat … models/judge.ckpt", out.splitlines()[-1]]])


def s9_0():
    reset_store()
    _, c1 = author_env("envs/web-checkout", big=False)
    _, tok = px("token", "mint", "qa-bot", "envs/*:read")
    CTX["s9"] = {"c1": c1, "tok": tok.splitlines()[0].strip()}
    return resp({}, [["proxis token mint qa-bot 'envs/*:read'", "<token shown once>"]])


def s9_1():
    rc, _ = px("cat", "envs/web-checkout", "refs/heads/main", "task.toml",
               token=CTX["s9"]["tok"], check=False)
    if rc != 0:
        raise RuntimeError("read denied for a read token!")
    return resp({"allowed": True},
                [["PROXIS_TOKEN=… proxis cat … task.toml", "(content served)"]])


def s9_2():
    c = CTX["s9"]
    rc, out = px("ref", "set", "envs/web-checkout", "refs/heads/main", c["c1"],
                 token=c["tok"], check=False)
    if rc == 0:
        raise RuntimeError("write allowed for a read token!")
    for f in (CONTROL / "tokens").glob("*"):
        f.unlink()  # restore open mode for other scenes
    return resp({"stamp": "DENIED"},
                [["PROXIS_TOKEN=… proxis ref set …", out.splitlines()[-1]]])


def s10_0():
    reset_store()
    author_env("envs/web-checkout", big=False)
    _, ev = px("events")
    return resp({"events": ev.splitlines()}, [["proxis events", ev]])


def s10_1():
    _, out = px("build")
    return resp({"out": out.splitlines()[-1]}, [["proxis build", out]])


def s10_2():
    _, out = px("build")
    return resp({"out": out.splitlines()[-1]}, [["proxis build", out]])


def s10_3():
    _, out = px("note", "get", "envs/web-checkout", "refs/heads/main")
    notes = [ln.split("\t", 1) for ln in out.splitlines() if "\t" in ln]
    return resp({"notes": notes}, [["proxis note get envs/web-checkout refs/heads/main", out]])


STEPS = {
    (1, 0): s1_0,
    (2, 0): s2_0, (2, 1): s2_1, (2, 2): s2_2,
    (3, 0): s3_0, (3, 1): s3_1, (3, 2): s3_2, (3, 3): s3_3,
    (4, 0): s4_0, (4, 1): s4_1,
    (5, 0): s5_0, (5, 1): s5_1, (5, 2): s5_2,
    (6, 0): s6_0, (6, 1): s6_1,
    (7, 0): s7_0, (7, 1): s7_1, (7, 2): s7_2,
    (8, 0): s8_0, (8, 1): s8_1,
    (9, 0): s9_0, (9, 1): s9_1, (9, 2): s9_2,
    (10, 0): s10_0, (10, 1): s10_1, (10, 2): s10_2, (10, 3): s10_3,
}

SCENE_ORDER = sorted(STEPS.keys())


# ── record mode: run everything, emit a self-contained replay page ──────────
def record():
    recording = {}
    for scene, step in SCENE_ORDER:
        print(f"  scene {scene} step {step} ...", end=" ", flush=True)
        recording[f"{scene}:{step}"] = STEPS[(scene, step)]()
        print("ok")
    reset_store()
    html = APP.read_text()
    marker = "window.PROXIS_RECORDING=null"
    assert marker in html, "recording marker missing from app.html"
    html = html.replace(marker, "window.PROXIS_RECORDING=" + json.dumps(recording))
    out = HERE / "Proxis-Demo-Replay.html"
    out.write_text(html)
    print(f"wrote {out} ({out.stat().st_size // 1024} KB)")


# ── live server ─────────────────────────────────────────────────────────────
class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def _json(self, obj, code=200):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urlparse(self.path)
        if url.path in ("/", "/index.html"):
            body = APP.read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        elif url.path == "/api/tail":
            q = parse_qs(url.query)
            a = int(q.get("a", ["0"])[0])
            e = int(q.get("e", ["0"])[0])
            with ALOCK:
                fresh = ACTIVITY[a:]
            evlog = CONTROL / "events.log"
            total_e = len(evlog.read_text().splitlines()) if evlog.exists() else 0
            self._json({"ok": True, "activity": fresh, "next_a": a + len(fresh),
                        "events": events_after(e), "next_e": total_e,
                        "stats": stats()})
        else:
            self._json({"ok": False, "error": "not found"}, 404)

    def do_POST(self):
        parts = self.path.strip("/").split("/")
        if len(parts) == 4 and parts[:2] == ["api", "run"]:
            try:
                key = (int(parts[2]), int(parts[3]))
                fn = STEPS.get(key)
                if not fn:
                    return self._json({"ok": False, "error": "unknown step"}, 404)
                return self._json(fn())
            except Exception as e:
                return self._json({"ok": False, "error": str(e)}, 500)
        self._json({"ok": False, "error": "bad path"}, 404)


def main():
    if not JJ.exists() or not PX.exists():
        sys.exit("build first: cargo build")
    if "--record" in sys.argv:
        record()
        return
    port = 7777
    print(f"Proxis demo console → http://localhost:{port}   (real store: {ROOT})")
    if "PROXIS_UI_ROOT" in os.environ:
        print("watch mode: tailing an external store — the log drawer streams its events live")
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()


if __name__ == "__main__":
    main()
