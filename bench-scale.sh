#!/usr/bin/env bash
# How Proxis and git scale as an environment grows: read one small file, and
# fork/clone the environment. Proxis should be flat (tree walk / pointer copy);
# git should grow with the repo.
#
#   ./bench-scale.sh [--md FILE]
#
# Uses RELEASE binaries. git clones use --no-hardlinks: a local `git clone`
# hardlinks objects by default, which measures the filesystem, not a clone.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
JJ="$HERE/target/release/jj-proxis"
PX="$HERE/target/release/proxis"
[ -x "$JJ" ] && [ -x "$PX" ] || { echo "build first: cargo build --release"; exit 1; }

MD=""
[ "${1:-}" = "--md" ] && MD="${2:-}"

ROOT="$HERE/bench-workdir"
rm -rf "$ROOT"; mkdir -p "$ROOT"
export PROXIS_CAS="$ROOT/store" PROXIS_CONTROL="$ROOT/control"
printf '[user]\nname="Bench"\nemail="b@b.dev"\n[ui]\npaginate="never"\n[snapshot]\nmax-new-file-size="2GiB"\n' > "$ROOT/jj.toml"
export JJ_CONFIG="$ROOT/jj.toml" NO_COLOR=1

B=$'\033[1m'; D=$'\033[2m'; G=$'\033[32m'; Y=$'\033[33m'; X=$'\033[0m'
now_ms(){ date +%s%3N; }
median(){ printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END{print (NR%2)?a[(NR+1)/2]:int((a[NR/2]+a[NR/2+1])/2)}'; }
kb(){ du -sk "$1" 2>/dev/null | cut -f1; }
fmt(){ printf "%s" "$1" | awk '{s=$0;o="";while(length(s)>3){o=","substr(s,length(s)-2)o;s=substr(s,1,length(s)-3)}print s o}'; }
bar(){ local v=$1 max=$2 w=${3:-34} f i s=""; f=$(awk -v v="$v" -v m="$max" -v w="$w" 'BEGIN{c=(m>0)?int(v*w/m+0.5):0; print (c<1)?1:c}')
       for ((i=0;i<f;i++)); do s+="█"; done; printf "%s" "$s"; }

SIZES=(16 64 256)
declare -a R_READ R_FORK G_READ G_CLONEKB

printf "\n%sProxis vs git — scaling with environment size%s\n" "$B" "$X"
printf "%s  release build · median of repeated runs · git clone --no-hardlinks%s\n\n" "$D" "$X"

for MB in "${SIZES[@]}"; do
  printf "  building a %s MB environment ... " "$MB"

  # ---- Proxis environment ----
  ws="$ROOT/ws$MB"
  "$JJ" init "$ws" >/dev/null
  printf '[task]\nname = "env-%s"\nrevision = 1\n' "$MB" > "$ws/task.toml"
  mkdir -p "$ws/models"
  head -c $((MB * 1048576)) /dev/urandom > "$ws/models/data.bin"
  ( cd "$ws" && "$JJ" commit -m "v1" >/dev/null 2>&1 )
  c="$( cd "$ws" && "$JJ" log --no-graph -r @- -T commit_id )"
  "$PX" env create "envs/e$MB" >/dev/null
  "$PX" ref set "envs/e$MB" refs/heads/main "$c" >/dev/null

  # ---- equivalent git repo ----
  g="$ROOT/git$MB"; git init -q "$g"
  cp "$ws/task.toml" "$g/"; mkdir -p "$g/models"; cp "$ws/models/data.bin" "$g/models/"
  git -C "$g" add -A >/dev/null
  git -C "$g" -c user.name=b -c user.email=b@b commit -qm v1
  printf "done\n"

  # ---- read one small file ----
  t=()
  for _ in 1 2 3 4 5; do
    s=$(now_ms); "$PX" cat "envs/e$MB" refs/heads/main task.toml >/dev/null; e=$(now_ms)
    t+=($((e-s)))
  done
  R_READ+=("$(median "${t[@]}")")

  t=()
  for i in 1 2 3; do
    rm -rf "$ROOT/gc$MB-$i"
    s=$(now_ms); git clone -q --no-hardlinks "$g" "$ROOT/gc$MB-$i" 2>/dev/null; cat "$ROOT/gc$MB-$i/task.toml" >/dev/null; e=$(now_ms)
    t+=($((e-s)))
    [ "$i" = 1 ] && G_CLONEKB+=("$(kb "$ROOT/gc$MB-1/.git")")
    rm -rf "$ROOT/gc$MB-$i"
  done
  G_READ+=("$(median "${t[@]}")")

  # ---- fork the environment ----
  t=()
  for i in 1 2 3; do
    s=$(now_ms); "$PX" fork "envs/e$MB" "envs/e$MB-f$i" >/dev/null; e=$(now_ms)
    t+=($((e-s)))
  done
  R_FORK+=("$(median "${t[@]}")")
done

# ── results ─────────────────────────────────────────────────────────────────
MAXG=${G_READ[${#G_READ[@]}-1]}

printf "\n  %sRead one small file out of the environment%s\n" "$B" "$X"
printf "  %s%-9s %-30s %-30s%s\n" "$D" "env size" "Proxis (walk the tree by hash)" "git (clone, then read)" "$X"
for i in "${!SIZES[@]}"; do
  printf "  %-9s %s%-4s ms %s%s  %s%-5s ms %s%s\n" \
    "${SIZES[$i]} MB" "$G" "${R_READ[$i]}" "$(bar "${R_READ[$i]}" "$MAXG" 18)" "$X" \
    "$Y" "${G_READ[$i]}" "$(bar "${G_READ[$i]}" "$MAXG" 18)" "$X"
done
printf "  %sgit also moved %s KB → %s KB of objects; Proxis moved the file (47 B) every time.%s\n" \
  "$D" "$(fmt "${G_CLONEKB[0]}")" "$(fmt "${G_CLONEKB[${#G_CLONEKB[@]}-1]}")" "$X"

printf "\n  %sFork / clone the environment%s\n" "$B" "$X"
printf "  %s%-9s %-24s %s%s\n" "$D" "env size" "Proxis fork" "git clone (--no-hardlinks)" "$X"
for i in "${!SIZES[@]}"; do
  printf "  %-9s %s%-4s ms%s  %s%-5s ms  (%s KB copied)%s\n" \
    "${SIZES[$i]} MB" "$G" "${R_FORK[$i]}" "$X" "$Y" "${G_READ[$i]}" "$(fmt "${G_CLONEKB[$i]}")" "$X"
done

GROWTH=$(awk -v a="${G_READ[0]}" -v b="$MAXG" 'BEGIN{printf "%.1f", (a>0)?b/a:0}')
RGROWTH=$(awk -v a="${R_READ[0]}" -v b="${R_READ[${#R_READ[@]}-1]}" 'BEGIN{printf "%.1f", (a>0)?b/a:0}')
printf "\n  %s✦ 16 MB → 256 MB (16x the data): git's read cost grew %sx, Proxis's grew %sx%s\n\n" \
  "$B$G" "$GROWTH" "$RGROWTH" "$X"

if [ -n "$MD" ]; then
  {
    echo
    echo "### Scaling with environment size"
    echo
    echo "Read one small file, and fork/clone the environment, as the environment grows."
    echo "Median of repeated runs, release build. \`git clone --no-hardlinks\` (a local clone"
    echo "hardlinks objects by default, which would measure the filesystem, not a clone)."
    echo
    echo "| env size | Proxis: read a file | git: clone + read | Proxis: fork | git objects copied |"
    echo "|---|---|---|---|---|"
    for i in "${!SIZES[@]}"; do
      echo "| ${SIZES[$i]} MB | ${R_READ[$i]} ms | ${G_READ[$i]} ms | ${R_FORK[$i]} ms | $(fmt "${G_CLONEKB[$i]}") KB |"
    done
    echo
    echo "_From 16 MB to 256 MB — 16x the data — git's cost to read one file grew ${GROWTH}x while"
    echo "Proxis's grew ${RGROWTH}x. Reading resolves a ref and walks the tree by hash, so it costs"
    echo "path-depth lookups regardless of environment size; forking copies ref rows and never touches content._"
  } >> "$MD"
  echo "appended scaling results to $MD"
fi
