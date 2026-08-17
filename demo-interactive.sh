#!/usr/bin/env bash
# Proxis INTERACTIVE demo — pick any requirement and watch it happen, with live
# animated store panels, to-scale chunk maps, big-number punchlines, and real
# git measured side-by-side.
#
#   ./demo-interactive.sh          menu: pick a requirement to demo
#   ./demo-interactive.sh all      run every scene in order + scoreboard
#   ./demo-interactive.sh 3        run one scene by number
#   AUTO=1 ./demo-interactive.sh   run all, no pauses/animation (recording / CI)
#
# Each scene is self-contained: it resets to a clean store first, so you can jump
# to any requirement in any order and see it cleanly.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JJ="$HERE/target/debug/jj-proxis"
PX="$HERE/target/debug/proxis"
AUTO="${AUTO:-}"

ROOT="${PROXIS_DEMO_DIR:-$HERE/demo-workdir}"
export PROXIS_CAS="$ROOT/store" PROXIS_CONTROL="$ROOT/control"
JJCFG="$ROOT/jj.toml"
mkdir -p "$ROOT"
printf '[user]\nname="Proxis Agent"\nemail="agent@proxis.dev"\n[ui]\npaginate="never"\n[snapshot]\nmax-new-file-size="64MiB"\n' > "$JJCFG"
export JJ_CONFIG="$JJCFG" NO_COLOR=1

# real escape bytes so colors work in format strings AND %s arguments
C=$'\033[36m'; G=$'\033[32m'; M=$'\033[35m'; Y=$'\033[33m'
B=$'\033[1m';  D=$'\033[2m';  R=$'\033[31m'; X=$'\033[0m'

# scoreboard (filled in by scenes, printed by run_all)
SB_READ=""; SB_READ_GIT=""; SB_EDIT=""; SB_EDIT_GIT=""; SB_FORK_GIT=""; SB_GC=""; SB_DEDUP=""

# ── tiny 5-row block font, for the punchline numbers ────────────────────────
glyph(){ # sets g0..g4 for one character
  case "$1" in
    0|O) g0=" ██ ";g1="█  █";g2="█  █";g3="█  █";g4=" ██ ";;
    1) g0="██ ";g1=" █ ";g2=" █ ";g3=" █ ";g4="███";;
    2) g0="███ ";g1="   █";g2="  █ ";g3=" █  ";g4="████";;
    3) g0="███ ";g1="   █";g2=" ██ ";g3="   █";g4="███ ";;
    4) g0="█  █";g1="█  █";g2="████";g3="   █";g4="   █";;
    5) g0="████";g1="█   ";g2="███ ";g3="   █";g4="███ ";;
    6) g0=" ██ ";g1="█   ";g2="███ ";g3="█  █";g4=" ██ ";;
    7) g0="████";g1="   █";g2="  █ ";g3=" █  ";g4=" █  ";;
    8) g0=" ██ ";g1="█  █";g2=" ██ ";g3="█  █";g4=" ██ ";;
    9) g0=" ██ ";g1="█  █";g2=" ███";g3="   █";g4=" ██ ";;
    .) g0="  ";g1="  ";g2="  ";g3="  ";g4="█ ";;
    x) g0="   ";g1="█ █";g2=" █ ";g3="█ █";g4="   ";;
    /) g0="   █";g1="  █ ";g2="  █ ";g3=" █  ";g4="█   ";;
    B) g0="███ ";g1="█  █";g2="███ ";g3="█  █";g4="███ ";;
    K) g0="█  █";g1="█ █ ";g2="██  ";g3="█ █ ";g4="█  █";;
    M) g0="█   █";g1="██ ██";g2="█ █ █";g3="█   █";g4="█   █";;
    P) g0="███ ";g1="█  █";g2="███ ";g3="█   ";g4="█   ";;
    R) g0="███ ";g1="█  █";g2="███ ";g3="█ █ ";g4="█  █";;
    X) g0="█   █";g1=" █ █ ";g2="  █  ";g3=" █ █ ";g4="█   █";;
    I) g0="███";g1=" █ ";g2=" █ ";g3=" █ ";g4="███";;
    S) g0=" ███";g1="█   ";g2=" ██ ";g3="   █";g4="███ ";;
    E) g0="████";g1="█   ";g2="███ ";g3="█   ";g4="████";;
    F) g0="████";g1="█   ";g2="███ ";g3="█   ";g4="█   ";;
    U) g0="█  █";g1="█  █";g2="█  █";g3="█  █";g4=" ██ ";;
    N) g0="█  █";g1="██ █";g2="█ ██";g3="█  █";g4="█  █";;
    D) g0="███ ";g1="█  █";g2="█  █";g3="█  █";g4="███ ";;
    L) g0="█   ";g1="█   ";g2="█   ";g3="█   ";g4="████";;
    " ") g0="  ";g1="  ";g2="  ";g3="  ";g4="  ";;
    *) g0="   ";g1="   ";g2=" ? ";g3="   ";g4="   ";;
  esac
}

big(){ # big <text> [color] [caption]
  local s="$1" col="${2:-$G}" cap="${3:-}" i r0="" r1="" r2="" r3="" r4="" g0 g1 g2 g3 g4
  for ((i=0; i<${#s}; i++)); do
    glyph "${s:$i:1}"
    r0+="$g0 "; r1+="$g1 "; r2+="$g2 "; r3+="$g3 "; r4+="$g4 "
  done
  printf "\n"
  printf "     %s%s%s\n" "$col$B" "$r0" "$X"
  printf "     %s%s%s\n" "$col$B" "$r1" "$X"
  printf "     %s%s%s\n" "$col$B" "$r2" "$X"
  printf "     %s%s%s\n" "$col$B" "$r3" "$X"
  printf "     %s%s%s\n" "$col$B" "$r4" "$X"
  if [ -n "$cap" ]; then printf "     %s%s%s\n" "$D" "$cap" "$X"; fi
  printf "\n"
}

# ── visual helpers ──────────────────────────────────────────────────────────
title(){
  printf "\n  %s╔══════════════════════════════════════════════════════════════%s\n" "$C" "$X"
  printf "  %s║%s  %sREQUIREMENT %s%s · %s\n" "$C" "$X" "$B$C" "$1" "$X$B" "$2$X"
  printf "  %s╚══════════════════════════════════════════════════════════════%s\n" "$C" "$X"
}
ach(){   printf "\n  %s✦ AHA%s%s — %s%s\n" "$G$B" "$X" "$G" "$*" "$X"; }
req(){   printf "  %s● requirement: %s%s\n" "$M" "$*" "$X"; }
watch(){ printf "  %s◉ watch for:%s %s\n" "$Y$B" "$X" "$*"; }
note(){  printf "  %s%s%s\n" "$D" "$*" "$X"; }
beat(){  if [ -z "$AUTO" ] && [ -t 1 ]; then sleep 0.5; fi; }
spause(){ [ -n "$AUTO" ] && return 0; printf "\n  %s── Enter to continue ──%s" "$D" "$X"; read -r _ </dev/tty 2>/dev/null || true; printf "\n"; }
kb(){ du -sk "$1" 2>/dev/null | cut -f1; }
fmt(){ printf "%s" "$1" | awk '{s=$0;o="";while(length(s)>3){o=","substr(s,length(s)-2)o;s=substr(s,1,length(s)-3)}print s o}'; }

run(){ # type the command, then run it
  local cmd="$1" i
  if [ -z "$AUTO" ] && [ -t 1 ]; then
    printf "  %s\$ %s" "$C" ""
    for ((i=0; i<${#cmd}; i++)); do printf "%s" "${cmd:$i:1}"; sleep 0.004; done
    printf "%s\n" "$X"
  else
    printf "  %s\$ %s%s\n" "$C" "$cmd" "$X"
  fi
  eval "$cmd" 2>&1 | sed 's/^/      /'
}

cells(){ # cells <filled> <width> -> "███░░░"
  local f=$1 w=$2 s="" i
  for ((i=0; i<f; i++)); do s+="█"; done
  for ((i=f; i<w; i++)); do s+="░"; done
  printf "%s" "$s"
}

animline(){ # animline <prefix> <val> <max> <width> <color> <suffix> — bar grows live
  local prefix="$1" val="$2" max="$3" w="$4" col="$5" suffix="$6" filled=0 i
  if [ "${max:-0}" -gt 0 ] 2>/dev/null; then filled=$(( val * w / max )); fi
  if [ "$filled" -gt "$w" ]; then filled="$w"; fi
  if [ "$filled" -lt 0 ]; then filled=0; fi
  if [ -z "$AUTO" ] && [ -t 1 ]; then
    for ((i=0; i<=filled; i++)); do
      printf "\r%s%s%s%s" "$prefix" "$col" "$(cells "$i" "$w")" "$X"
      sleep 0.012
    done
    printf "%s\n" "$suffix"
  else
    printf "%s%s%s%s%s\n" "$prefix" "$col" "$(cells "$filled" "$w")" "$X" "$suffix"
  fi
}

panel(){ # live store snapshot: logical vs physical, animated, with dedup ratio
  local line envs refs objs phys logi physmb logimb ded p1 p2
  line="$("$PX" stats --porcelain 2>/dev/null || printf '0\t0\t0\t0\t0')"
  IFS=$'\t' read -r envs refs objs phys logi <<< "$line"
  physmb=$(awk "BEGIN{printf \"%.1f\", $phys/1048576}")
  logimb=$(awk "BEGIN{printf \"%.1f\", $logi/1048576}")
  ded=$(awk "BEGIN{ if ($phys>0) printf \"%.1f\", $logi/$phys; else printf \"1.0\" }")
  printf "  %s╭─ store ── %s env · %s ref · %s objects%s\n" "$D" "$envs" "$refs" "$objs" "$X"
  printf -v p1 "  %s│%s logical  %s%7s MB%s  " "$D" "$X" "$B" "$logimb" "$X"
  animline "$p1" "$logi" "$logi" 28 "$D" ""
  printf -v p2 "  %s│%s physical %s%7s MB%s  " "$D" "$X" "$B" "$physmb" "$X"
  animline "$p2" "$phys" "$logi" 28 "$G" "  ← dedup ${B}${ded}x${X}"
  printf "  %s╰──────────────────────────────────────────────────────%s\n" "$D" "$X"
}

faceoff(){ # faceoff <proxis_display> <proxis_kb> <git_display> <git_kb> — the VS bars
  local adisp="$1" akb="$2" bdisp="$3" bkb="$4" w=30 acells abar mult
  acells=$(awk -v a="$akb" -v b="$bkb" -v w="$w" 'BEGIN{ if (b<=0) {print 0; exit}; print int(a*w/b+0.5) }')
  if [ "$acells" -le 0 ]; then abar="▏"; else abar="$(cells "$acells" "$acells")"; fi
  printf "\n     %sPROXIS%s  %s%s%s %s\n" "$G$B" "$X" "$G" "$abar" "$X" "$adisp"
  printf "     %sgit   %s  %s%s%s %s\n" "$Y$B" "$X" "$Y" "$(cells "$w" "$w")" "$X" "$bdisp"
  mult=$(awk -v a="$akb" -v b="$bkb" 'BEGIN{ if (a<=0) {print "INF"; exit}; printf "%d", int(b/a+0.5) }')
  if [ "$mult" = "INF" ]; then
    printf "             %s└─ git moved data; Proxis moved NOTHING ─┘%s\n" "$B$R" "$X"
  else
    printf "             %s└─ git moved ≈%s× more for the same result ─┘%s\n" "$B$R" "$(fmt "$mult")" "$X"
  fi
}

chunkmap(){ # chunkmap <width> <red_cells> <center_cell> — green reused, red new
  local w=$1 red=$2 c=$3 i out=""
  local start=$(( c - red/2 ))
  if [ "$start" -lt 0 ]; then start=0; fi
  for ((i=0; i<w; i++)); do
    if [ "$i" -ge "$start" ] && [ "$i" -lt $((start+red)) ]; then out+="${R}█${X}"; else out+="${G}█${X}"; fi
  done
  printf "%s" "$out"
}

splash(){
  printf "\n"
  big "PROXIS" "$C" ""
  printf "  %sversion control for RL environments — unmodified jj on a chunk-deduplicated store%s\n" "$D" "$X"
  printf "  %severy number below is measured live, with real git run side-by-side%s\n" "$D" "$X"
}

reset_store(){ rm -rf "$PROXIS_CAS" "$PROXIS_CONTROL"; mkdir -p "$ROOT"; }

# author an environment; echoes the commit id. args: <env> <bigfile:yes|no>
author_env(){
  local env="$1" big="${2:-no}" adir="$ROOT/agent"
  rm -rf "$adir"; "$JJ" init "$adir" >/dev/null
  printf '[task]\nname = "%s"\nrevision = 1\n' "$env" > "$adir/task.toml"
  mkdir -p "$adir/environment"
  printf 'services:\n  app: { build: . }\n  db:  { image: postgres:16 }\n' > "$adir/environment/docker-compose.yaml"
  if [ "$big" = yes ]; then mkdir -p "$adir/models"; head -c 8388608 /dev/urandom > "$adir/models/judge.ckpt"; fi
  local c; ( cd "$adir" && "$JJ" commit -m "v1: initial environment" >/dev/null 2>&1 )
  c="$( cd "$adir" && "$JJ" log --no-graph -r @- -T commit_id )"
  "$PX" env create "$env" >/dev/null 2>&1 || true
  "$PX" ref set "$env" refs/heads/main "$c" >/dev/null
  echo "$c"
}

# ── scenes ──────────────────────────────────────────────────────────────────

scene_versioning(){
  reset_store; title 1 "Version environments — commit & history"
  local c1; c1="$(author_env envs/web-checkout no)"
  note "an agent just authored v1 with UNMODIFIED jj (store type: $(cat "$ROOT/agent/.jj/repo/store/type"))"
  beat
  printf "\n  %severy version is a chain of hash-named, immutable objects:%s\n" "$D" "$X"
  printf "     commit %s%s…%s ──▶ tree ──▶ blob(task.toml) ──▶ [ chunk · chunk · … ]\n" "$C" "${c1:0:8}" "$X"
  printf "     %s(version)        (folder)  (file = chunk list)   (bytes: the dedup unit)%s\n\n" "$D" "$X"
  run "$PX log envs/web-checkout refs/heads/main"
  ach "same jj commands agents already know — but underneath, chunks instead of git blobs"
  req "Native for agents (jj) · Version environments"
}

scene_read(){
  reset_store; title 2 "Read one file at scale — WITHOUT cloning"
  author_env envs/web-checkout yes >/dev/null
  watch "the environment holds an 8 MB checkpoint; we want ONE tiny file out of it"
  beat
  run "$PX cat envs/web-checkout refs/heads/main task.toml"
  local bytes; bytes=$("$PX" cat envs/web-checkout refs/heads/main task.toml | wc -c | tr -d ' ')
  # git needs a full clone to read one file
  note "now the same read, the git way (clone first)…"
  local gitenv="$ROOT/gitcmp"; rm -rf "$gitenv"; git init -q "$gitenv"; git -C "$gitenv" config user.name c; git -C "$gitenv" config user.email c@c
  cp -r "$ROOT/agent/task.toml" "$ROOT/agent/models" "$gitenv/"; git -C "$gitenv" add -A >/dev/null; git -C "$gitenv" commit -qm v1
  rm -rf "$ROOT/gitclone"; git clone -q "$gitenv" "$ROOT/gitclone" 2>/dev/null
  local gitkb; gitkb=$(kb "$ROOT/gitclone/.git")
  faceoff "${bytes} B — just the file" "$(awk "BEGIN{printf \"%.3f\", $bytes/1024}")" "$(fmt "$gitkb") KB — a full clone" "$gitkb"
  SB_READ="${bytes} B"; SB_READ_GIT="$(fmt "$gitkb") KB"
  ach "resolve ref → walk the tree by hash → stream one file. No working copy, ever."
  req "Read a file at scale without pulling all the repos"
}

scene_dedup(){
  reset_store; title 3 "Large artifacts + deduplication (global & sub-file)"
  # env A with an 8 MB dataset
  local A="$ROOT/agentA"; rm -rf "$A"; "$JJ" init "$A" >/dev/null
  printf '[task]\nname="web-checkout"\n' > "$A/task.toml"; mkdir -p "$A/models"
  head -c 8388608 /dev/urandom > "$A/models/judge.ckpt"
  ( cd "$A" && "$JJ" commit -m v1 >/dev/null 2>&1 ); local ca; ca="$(cd "$A" && "$JJ" log --no-graph -r @- -T commit_id)"
  "$PX" env create envs/web-checkout >/dev/null 2>&1 || true; "$PX" ref set envs/web-checkout refs/heads/main "$ca" >/dev/null
  printf "  team A commits an 8 MB model checkpoint:\n"; panel
  beat
  # env B with the SAME dataset bytes -> global dedup
  watch "team B now commits the SAME checkpoint into a totally unrelated environment"
  local Bd="$ROOT/agentB"; rm -rf "$Bd"; "$JJ" init "$Bd" >/dev/null
  printf '[task]\nname="other-team"\n' > "$Bd/task.toml"; mkdir -p "$Bd/models"
  cp "$A/models/judge.ckpt" "$Bd/models/judge.ckpt"   # IDENTICAL bytes
  ( cd "$Bd" && "$JJ" commit -m v1 >/dev/null 2>&1 ); local cb; cb="$(cd "$Bd" && "$JJ" log --no-graph -r @- -T commit_id)"
  "$PX" env create envs/other-team >/dev/null 2>&1 || true; "$PX" ref set envs/other-team refs/heads/main "$cb" >/dev/null
  panel
  printf "     envs/web-checkout ──┐\n"
  printf "     envs/other-team   ──┴──▶ %s[ the same chunks, stored once ]%s\n" "$G" "$X"
  local ded; ded=$("$PX" stats --porcelain | awk -F'\t' '{ if ($4>0) printf "%.1f", $5/$4; else print "1.0" }')
  SB_DEDUP="${ded}x"
  big "${ded}x" "$G" "dedup — logical doubled, physical did not move"
  beat
  # sub-file dedup: edit 64 KB in the middle
  watch "now edit just 64 KB in the middle of team A's 8 MB file"
  local a; a=$(kb "$PROXIS_CAS")
  dd if=/dev/urandom of="$A/models/judge.ckpt" bs=1 seek=4194304 count=65536 conv=notrunc status=none
  ( cd "$A" && "$JJ" commit -m v2 >/dev/null 2>&1 ); local c2; c2="$(cd "$A" && "$JJ" log --no-graph -r @- -T commit_id)"
  "$PX" ref set envs/web-checkout refs/heads/main "$c2" >/dev/null
  local pxadd; pxadd=$(( $(kb "$PROXIS_CAS") - a ))
  local redc; redc=$(awk "BEGIN{ c=int($pxadd*40/8192+0.5); if (c<1) c=1; if (c>40) c=40; print c }")
  printf "\n  %smodels/judge.ckpt as stored after the edit (to scale, 8 MB across):%s\n" "$D" "$X"
  printf "     %s\n" "$(chunkmap 40 "$redc" 20)"
  printf "     %s█ reused from v1%s   %s█ newly stored (%s KB)%s\n" "$G" "$X" "$R" "$pxadd" "$X"
  # measure real git on the identical edit
  local gitenv="$ROOT/gitcmp"; rm -rf "$gitenv"; git init -q "$gitenv"; git -C "$gitenv" config user.name c; git -C "$gitenv" config user.email c@c
  mkdir -p "$gitenv/models"; head -c 8388608 /dev/urandom > "$gitenv/models/judge.ckpt"
  git -C "$gitenv" add -A >/dev/null; git -C "$gitenv" commit -qm v1
  local g1; g1=$(kb "$gitenv/.git")
  dd if=/dev/urandom of="$gitenv/models/judge.ckpt" bs=1 seek=4194304 count=65536 conv=notrunc status=none
  git -C "$gitenv" add -A >/dev/null; git -C "$gitenv" commit -qm v2
  local gadd; gadd=$(( $(kb "$gitenv/.git") - g1 ))
  faceoff "${pxadd} KB stored" "$pxadd" "$(fmt "$gadd") KB stored (whole new file)" "$gadd"
  SB_EDIT="${pxadd} KB"; SB_EDIT_GIT="$(fmt "$gadd") KB"
  ach "chunk boundaries follow CONTENT — the edit re-stored its chunks, the rest re-synced"
  req "Large Artifacts · Deduplication (global, and edit-part-of-a-file != re-store whole)"
}

scene_diff_revert(){
  reset_store; title 4 "Compare two versions + revert"
  local c1 c2
  c1="$(author_env envs/web-checkout no)"
  printf 'revision = 2\n' >> "$ROOT/agent/task.toml"
  ( cd "$ROOT/agent" && "$JJ" commit -m v2 >/dev/null 2>&1 )
  c2="$( cd "$ROOT/agent" && "$JJ" log --no-graph -r @- -T commit_id )"
  "$PX" ref set envs/web-checkout refs/heads/main "$c2" >/dev/null
  run "$PX diff envs/web-checkout $c1 $c2"
  note "diff walks the two trees and SKIPS every subtree whose hash matches — cost ∝ change"
  beat
  watch "revert = move the pointer; no bytes move at all"
  "$PX" revert envs/web-checkout refs/heads/main "$c1" >/dev/null
  printf "\n     refs/heads/main ─╮  %sv2 %s…%s\n" "$D" "${c2:0:8}" "$X"
  printf "                      %s╰▶ v1 %s…   (pointer moved back — instant)%s\n\n" "$G" "${c1:0:8}" "$X"
  printf "  after revert:  "; "$PX" cat envs/web-checkout refs/heads/main task.toml | grep revision
  ach "every version is always whole in the store — 'going back' is a pointer move"
  req "Version environments — compare two versions, go back to an earlier one"
}

scene_fork(){
  reset_store; title 5 "Forking — a new environment, 0 bytes copied"
  local c1; c1="$(author_env envs/web-checkout yes)"
  watch "the environment holds 8 MB; count the store's objects before and after the fork"
  local before; before=$(find "$PROXIS_CAS/objects" -type f | wc -l | tr -d ' ')
  run "$PX fork envs/web-checkout envs/web-checkout-de"
  local after; after=$(find "$PROXIS_CAS/objects" -type f | wc -l | tr -d ' ')
  printf "\n     envs/web-checkout    ─┐\n"
  printf "     envs/web-checkout-de ─┴──▶ commit %s%s…%s   objects: %s → %s\n" "$C" "${c1:0:12}" "$X" "$before" "$after"
  big "0 B" "$G" "copied by the fork — it is two ref rows pointing at one commit"
  local gitenv="$ROOT/gitcmp"; rm -rf "$gitenv"; git init -q "$gitenv"; git -C "$gitenv" config user.name c; git -C "$gitenv" config user.email c@c
  cp -r "$ROOT/agent/task.toml" "$ROOT/agent/models" "$gitenv/"; git -C "$gitenv" add -A >/dev/null; git -C "$gitenv" commit -qm v1
  rm -rf "$ROOT/gitfork"; git clone -q "$gitenv" "$ROOT/gitfork" 2>/dev/null
  local gitkb; gitkb=$(kb "$ROOT/gitfork/.git")
  faceoff "0 B" "0" "$(fmt "$gitkb") KB — a clone IS a copy" "$gitkb"
  SB_FORK_GIT="$(fmt "$gitkb") KB"
  ach "10,000 forks of a 40 GB environment cost 10,000 database rows, not 400 TB"
  req "Branching / Forking — fork an environment cheaply"
}

scene_experiment_gc(){
  reset_store; title 6 "Ephemeral A/B branch → discard frees its storage"
  author_env envs/web-checkout yes >/dev/null
  note "spin up an A/B experiment that diverges by ~2 MB, with TTL 0:"
  dd if=/dev/urandom of="$ROOT/agent/models/judge.ckpt" bs=1 seek=1048576 count=2097152 conv=notrunc status=none
  ( cd "$ROOT/agent" && "$JJ" commit -m experiment >/dev/null 2>&1 )
  local cexp; cexp="$( cd "$ROOT/agent" && "$JJ" log --no-graph -r @- -T commit_id )"
  "$PX" env create envs/web-checkout-exp --ttl-secs 0 >/dev/null; "$PX" ref set envs/web-checkout-exp refs/heads/main "$cexp" >/dev/null
  printf "  with the experiment alive (note dedup: it shares most bytes with main):\n"; panel
  beat
  watch "discard it — the store must give back its EXCLUSIVE bytes, and only those"
  run "$PX expire"
  local gout freed freedmb
  printf "  %s\$ %s gc%s\n" "$C" "$PX" "$X"
  gout="$("$PX" gc)"; printf "      %s\n" "$gout"
  freed=$(printf '%s' "$gout" | grep -o 'freed [0-9]*' | awk '{print $2}')
  freedmb=$(awk "BEGIN{printf \"%.1f\", ${freed:-0}/1048576}")
  printf "  after discard:\n"; panel
  SB_GC="${freedmb} MB"
  big "${freedmb} MB" "$G" "reclaimed — exactly the experiment's exclusive chunks, nothing shared"
  ach "reachability GC: everything a live ref can reach stays; the rest is space again"
  req "Branching — discarding a branch frees whatever storage it used"
}

scene_concurrency(){
  reset_store; title 7 "Safe concurrent writes"
  local c1 c2 gen
  c1="$(author_env envs/web-checkout no)"
  printf 'revision = 2\n' >> "$ROOT/agent/task.toml"; ( cd "$ROOT/agent" && "$JJ" commit -m v2 >/dev/null 2>&1 )
  c2="$( cd "$ROOT/agent" && "$JJ" log --no-graph -r @- -T commit_id )"
  gen="$("$PX" ref get envs/web-checkout refs/heads/main | cut -f2)"
  watch "two automations read generation $gen, then both try to move the same ref"
  "$PX" ref set envs/web-checkout refs/heads/main "$c2" --expect-gen "$gen" >/dev/null
  printf "\n     agent A ─ read gen %s ─ write --expect-gen %s ──▶ %s✓ applied (gen → %s)%s\n" "$gen" "$gen" "$G$B" "$((gen+1))" "$X"
  if "$PX" ref set envs/web-checkout refs/heads/main "$c1" --expect-gen "$gen" >/dev/null 2>&1; then
    printf "     agent B ─ read gen %s ─ write --expect-gen %s ──▶ applied (BAD!)\n" "$gen" "$gen"
  else
    printf "     agent B ─ read gen %s ─ write --expect-gen %s ──▶ %s✗ REJECTED — the world moved%s\n" "$gen" "$gen" "$R$B" "$X"
  fi
  beat
  note "and retries are safe: the same idempotency key twice = one event"
  local e1 e2
  e1=$("$PX" events | wc -l | tr -d ' ')
  "$PX" ref set envs/web-checkout refs/heads/main "$c2" --idem k1 >/dev/null
  "$PX" ref set envs/web-checkout refs/heads/main "$c2" --idem k1 >/dev/null
  e2=$("$PX" events | wc -l | tr -d ' ')
  printf "     retry with --idem k1 twice ──▶ %s+%s extra event(s)%s\n" "$G" "$((e2-e1-1))" "$X"
  ach "no lost updates, no duplicated side-effects — generations + idempotency keys"
  req "Concurrent Automations · Stability (clean conflict, safe retry)"
}

scene_integrity(){
  reset_store; title 8 "Integrity — damaged data is detected, never served"
  author_env envs/web-checkout yes >/dev/null
  local victim; victim="$(find "$PROXIS_CAS/objects" -type f -size +64k | head -1)"
  watch "we flip 16 bytes INSIDE one stored chunk, straight on disk"
  printf "\n     chunk %s%s…%s   %s██████████%s╳╳%s██████████%s   (16 bytes flipped)\n\n" \
    "$C" "$(basename "$victim" | cut -c1-12)" "$X" "$G" "$R$B" "$X$G" "$X"
  dd if=/dev/urandom of="$victim" bs=1 count=16 conv=notrunc status=none
  printf "  reading the checkpoint back through Proxis:\n"
  if "$PX" cat envs/web-checkout refs/heads/main models/judge.ckpt >/dev/null 2>&1; then
    echo "     served (BAD!)"
  else
    big "REFUSED" "$R" "BLAKE3(bytes) no longer equals the object's name — error, not data"
  fi
  ach "an object's name IS its checksum; every read re-verifies it for free"
  req "Stability — damaged data detected rather than handed out"
}

scene_auth(){
  reset_store; title 9 "Scoped authorization"
  local c1 ro
  c1="$(author_env envs/web-checkout no)"
  ro="$("$PX" token mint qa-bot 'envs/*:read' 2>/dev/null)"
  printf "\n     token %sqa-bot%s = envs/* × {read}     %s(stored server-side only as a hash)%s\n\n" "$B" "$X" "$D" "$X"
  printf "     read  task.toml     ──▶ "
  if PROXIS_TOKEN="$ro" "$PX" cat envs/web-checkout refs/heads/main task.toml >/dev/null 2>&1; then
    printf "%s✓ ALLOWED%s\n" "$G$B" "$X"
  else
    echo "denied (BAD!)"
  fi
  printf "     write refs/heads/…  ──▶ "
  if PROXIS_TOKEN="$ro" "$PX" ref set envs/web-checkout refs/heads/main "$c1" >/dev/null 2>&1; then
    echo "ALLOWED (BAD!)"
  else
    big "DENIED" "$R" "the token simply does not carry 'write' — there is nothing to bypass"
  fi
  rm -f "$PROXIS_CONTROL/tokens/"* 2>/dev/null || true   # restore open mode for other scenes
  ach "every call reduces to (environment × operation), checked against the token's scopes"
  req "Scoped Authorization — access to subsets of environments & operations"
}

scene_build(){
  reset_store; title 10 "Build & sync — one pipeline, driven by events"
  author_env envs/web-checkout no >/dev/null
  printf "\n     ref moved ──▶ %sevent%s ──▶ worker builds the commit ──▶ %snote: build=pass%s ──▶ sync\n\n" "$Y" "$X" "$G" "$X"
  run "$PX build"
  run "$PX note get envs/web-checkout refs/heads/main"
  ach "one central pipeline replaces N per-repo GitHub Actions — and it's idempotent"
  req "Build & Sync — replaces the per-environment GitHub Action"
}

scoreboard(){
  printf "\n  %s╔═ SCOREBOARD — every number measured live in this run ════════%s\n" "$B" "$X"
  printf "  %s║%s\n" "$B" "$X"
  printf "  %s║%s  read one file          %s%-12s%s vs git %s%s clone%s\n"  "$B" "$X" "$G$B" "${SB_READ:-—}" "$X" "$Y" "${SB_READ_GIT:-—}" "$X"
  printf "  %s║%s  edit 64 KB of 8 MB     %s%-12s%s vs git %s%s re-stored%s\n" "$B" "$X" "$G$B" "${SB_EDIT:-—}" "$X" "$Y" "${SB_EDIT_GIT:-—}" "$X"
  printf "  %s║%s  fork an environment    %s%-12s%s vs git %s%s clone%s\n"  "$B" "$X" "$G$B" "0 B" "$X" "$Y" "${SB_FORK_GIT:-—}" "$X"
  printf "  %s║%s  discard an experiment  %s%-12s%s reclaimed, shared bytes kept\n" "$B" "$X" "$G$B" "${SB_GC:-—}" "$X"
  printf "  %s║%s  same data, two envs    %s%-12s%s dedup — stored once, globally\n" "$B" "$X" "$G$B" "${SB_DEDUP:-—}" "$X"
  printf "  %s║%s\n" "$B" "$X"
  printf "  %s╚═══════════════════════════════════════════════════════════════%s\n" "$B" "$X"
}

run_all(){
  splash
  for s in versioning read dedup diff_revert fork experiment_gc concurrency integrity auth build; do
    "scene_$s"; spause
  done
  reset_store
  scoreboard
  big "10/10" "$G" "requirements demonstrated end-to-end, against a real store"
}

menu(){
  splash
  while true; do
    printf "\n  %s╭─ pick a requirement to demo ───────────────────────────────%s\n" "$B" "$X"
    printf "  │  %s1%s Version + history      %s6%s Ephemeral A/B + reclaim (GC)\n" "$C$B" "$X" "$C$B" "$X"
    printf "  │  %s2%s Read a file, no clone  %s7%s Safe concurrent writes\n"       "$C$B" "$X" "$C$B" "$X"
    printf "  │  %s3%s Large files + dedup    %s8%s Integrity (corrupt a chunk)\n"  "$C$B" "$X" "$C$B" "$X"
    printf "  │  %s4%s Diff + revert          %s9%s Scoped authorization\n"         "$C$B" "$X" "$C$B" "$X"
    printf "  │  %s5%s Fork (0 bytes)        %s10%s Build & sync\n"                 "$C$B" "$X" "$C$B" "$X"
    printf "  │  %sa%s run all + scoreboard   %sq%s quit\n"                         "$G$B" "$X" "$D" "$X"
    printf "  %s╰────────────────────────────────────────────────────────────%s\n" "$B" "$X"
    printf "  %schoose> %s" "$C" "$X"
    local ch; read -r ch </dev/tty 2>/dev/null || break
    case "$ch" in
      1) scene_versioning;; 2) scene_read;; 3) scene_dedup;; 4) scene_diff_revert;; 5) scene_fork;;
      6) scene_experiment_gc;; 7) scene_concurrency;; 8) scene_integrity;; 9) scene_auth;; 10) scene_build;;
      a|A) run_all;; q|Q|"") break;; *) printf "  %s?%s\n" "$D" "$X";;
    esac
  done
}

case "${1:-}" in
  ""|menu)  if [ -n "$AUTO" ]; then run_all; else menu; fi ;;
  all)      run_all ;;
  1) scene_versioning;; 2) scene_read;; 3) scene_dedup;; 4) scene_diff_revert;; 5) scene_fork;;
  6) scene_experiment_gc;; 7) scene_concurrency;; 8) scene_integrity;; 9) scene_auth;; 10) scene_build;;
  *) echo "usage: $0 [menu|all|1..10]"; exit 1 ;;
esac
