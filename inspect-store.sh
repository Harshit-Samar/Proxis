#!/usr/bin/env bash
# Show what a Proxis store actually looks like on disk, in a form that reads well
# on screen: the two piles (tiny mutable names, huge immutable content), the
# environments and refs decoded from their on-disk filenames, the object layout,
# the event log, and the notes attached to commits.
#
#   ./inspect-store.sh [workdir]      default: swe-demo-workdir
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${1:-$HERE/swe-demo-workdir}"
CAS="$ROOT/store"; CTL="$ROOT/control"
PX="$HERE/target/debug/proxis"
[ -d "$CAS" ] || { echo "no store at $ROOT — run ./swe-demo/setup.sh first"; exit 1; }
export PROXIS_CAS="$CAS" PROXIS_CONTROL="$CTL" NO_COLOR=1

C=$'\033[36m'; G=$'\033[32m'; Y=$'\033[33m'; B=$'\033[1m'; D=$'\033[2m'; M=$'\033[35m'; X=$'\033[0m'
hdr(){ printf "\n%s── %s %s%s\n" "$B$C" "$1" "$(printf '─%.0s' $(seq 1 $((56 - ${#1}))))" "$X"; }
kv(){ printf "   %s%-22s%s %s\n" "$D" "$1" "$X" "$2"; }
unhex(){ printf "%s" "$1" | xxd -r -p 2>/dev/null || printf "%s" "$1"; }

printf "\n%s  PROXIS STORE — %s%s\n" "$B" "$ROOT" "$X"

# ── the two piles ───────────────────────────────────────────────────────────
hdr "the two halves of the system"
CTLB=$(du -sb "$CTL" 2>/dev/null | cut -f1); CASB=$(du -sb "$CAS" 2>/dev/null | cut -f1)
printf "   %scontrol/%s  %8s   %smutable names — environments, refs, events, notes, tokens%s\n" \
  "$B" "$X" "$(numfmt --to=iec "$CTLB")" "$D" "$X"
printf "   %sstore/%s    %8s   %simmutable content — every chunk, blob, tree and commit%s\n" \
  "$B" "$X" "$(numfmt --to=iec "$CASB")" "$D" "$X"
printf "   %s%s%s\n" "$D" "$(awk -v c="$CTLB" -v s="$CASB" 'BEGIN{printf "ratio 1 : %d — a few KB of pointers govern the whole corpus", s/c}')" "$X"

# ── environments ────────────────────────────────────────────────────────────
hdr "control/envs/  — one small file per environment"
for f in "$CTL"/envs/*; do
  [ -e "$f" ] || continue
  name="$(unhex "$(basename "$f")")"
  parent="$(awk -F'\t' 'NR==1{print $1}' "$f")"
  expires="$(awk -F'\t' 'NR==1{print $3}' "$f")"
  extra=""
  [ -n "$parent" ] && extra="${extra}  ${M}fork of ${parent}${X}"
  [ -n "$expires" ] && extra="${extra}  ${Y}ephemeral${X}"
  printf "   %s%-40s%s %3s bytes%s\n" "$B" "$name" "$D" "$(stat -c%s "$f")" "$extra$X"
done
printf "   %sfilenames are the environment name in hex, so any name is filesystem-safe%s\n" "$D" "$X"

# ── refs ────────────────────────────────────────────────────────────────────
hdr "control/refs/  — <generation> and <commit hash>, nothing else"
for f in "$CTL"/refs/*; do
  [ -e "$f" ] || continue
  name="$(unhex "$(basename "$f")" | tr '\n' ' ')"
  gen="$(sed -n 1p "$f")"; tgt="$(sed -n 2p "$f")"
  printf "   %s%-52s%s\n" "$B" "$name" "$X"
  printf "     generation %s%-4s%s → commit %s%s…%s\n" "$G" "$gen" "$X" "$C" "${tgt:0:16}" "$X"
done
printf "   %sthe generation is the whole concurrency mechanism: a writer must name the%s\n" "$D" "$X"
printf "   %sgeneration it read, or its update is refused%s\n" "$D" "$X"

# ── objects ─────────────────────────────────────────────────────────────────
hdr "store/objects/  — content addressed, no filenames anywhere"
N=$(find "$CAS/objects" -type f | wc -l)
SAMPLE=$(find "$CAS/objects" -type f -size +200k -print -quit 2>/dev/null || find "$CAS/objects" -type f -print -quit)
REL="${SAMPLE#"$CAS/objects/"}"
kv "objects" "$N"
kv "top-level shards" "$(ls "$CAS/objects" | wc -l)  (first 2 hex chars of the hash)"
printf "   %sexample%s\n" "$D" "$X"
printf "     objects/%s\n" "$REL"
printf "     %sthe path IS the hash: first two hex chars / next two / the full 64-char hash%s\n" "$D" "$X"
printf "     %sno filename, no directory structure — those live inside tree objects%s\n" "$D" "$X"
find "$CAS/objects" -type f -printf '%s\n' | sort -n | awk '{a[NR]=$1} END{
  printf "   \033[2msizes\033[0m                  min %d B · median %d B · max %.1f KB\n", a[1], a[int(NR/2)], a[NR]/1024 }'
printf "   %ssmall objects are trees and commits; the large ones are file chunks%s\n" "$D" "$X"

# ── events ──────────────────────────────────────────────────────────────────
if [ -s "$CTL/events.log" ]; then
  hdr "control/events.log  — append-only, drives builds"
  printf "   %sid  ts          environment                    kind          ref               old→new%s\n" "$D" "$X"
  tail -4 "$CTL/events.log" | awk -F'\t' '{
    old = ($6 == "" ? "—" : substr($6,1,8))
    new = (length($7) == 64 ? substr($7,1,8) : $7)
    printf "   %-3s %s  %-36s %-13s %-17s %s → %s\n", $1, $2, $3, $4, ($5=="" ? "—" : $5), old, new
  }' 
  [ -f "$CTL/build.cursor" ] && kv "build.cursor" "$(cat "$CTL/build.cursor")  (the worker's bookmark into this log)"
fi

# ── notes ───────────────────────────────────────────────────────────────────
if [ -d "$CTL/notes" ] && [ -n "$(ls -A "$CTL/notes" 2>/dev/null)" ]; then
  hdr "control/notes/  — results pinned to a COMMIT, not to a repo"
  find "$CTL/notes" -type f | head -4 | while read -r n; do
    printf "   %s%s%s\n" "$D" "$(basename "$(dirname "$n")" | cut -c1-16)… / $(basename "$n")" "$X"
    printf "     %s\n" "$(head -c 150 "$n")"
  done
fi

# ── the punchline ───────────────────────────────────────────────────────────
hdr "what that adds up to"
"$PX" stats | sed 's/^/   /'
printf "\n"
