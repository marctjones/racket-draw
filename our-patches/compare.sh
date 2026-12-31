#!/bin/sh
# Runs the tests for our patches, and measure.rkt, on the code without
# our patches and on this checkout, and prints the results side by side.
#
#   our-patches/compare.sh [<unpatched commit>]
#
# RACKET names the racket program, from an installation that has the
# packages draw-lib, rackunit-lib, icons and compiler-lib (default:
# racket). ROUNDS is how often to measure (default: 3); the median counts.
# Linux only, since the memory figures come from /proc.
set -e
cd "$(dirname "$0")/.."
patched=$PWD
base=${1:-origin/upstream-master}
RACKET=${RACKET:-racket}
ROUNDS=${ROUNDS:-3}
tmp=$(mktemp -d)
trap 'git worktree remove --force "$tmp/unpatched" 2>/dev/null; rm -rf "$tmp"' EXIT
git worktree add -q --detach "$tmp/unpatched" "$base"

# A folder in PLTCOLLECTS comes before the installed packages
run() { tree=$1; shift; PLTCOLLECTS="$tree/draw-lib:" "$RACKET" "$@" 2>&1 | grep -v '^Fontconfig'; }
status() { PLTCOLLECTS="$1/draw-lib:" "$RACKET" "$2" >"$tmp/log" 2>&1 && ! grep -q '^FAILURE\|^ERROR' "$tmp/log" && echo passes || echo FAILS; }

for tree in "$tmp/unpatched" "$patched"; do
  run "$tree" -l- raco make "$tree/draw-lib/racket/draw.rkt" "$tree/draw-lib/racket/draw/unsafe/cairo.rkt" || true
done

echo "Test: unpatched, patched"
for t in draw-text-leak jpeg-document; do
  f=$patched/draw-test/tests/racket/draw/$t.rkt
  echo "  $t: $(status "$tmp/unpatched" "$f"), $(status "$patched" "$f")"
done

# Taking turns evens out what else the machine does
for i in $(seq "$ROUNDS"); do
  run "$tmp/unpatched" our-patches/measure.rkt >>"$tmp/before"
  run "$patched" our-patches/measure.rkt >>"$tmp/after"
done
echo
awk -F '\t' '
  function median(s,   a, n, i, j, t) {
    n = split(s, a, " ")
    for (i = 2; i <= n; i++) for (j = i; j > 1 && a[j-1]+0 > a[j]+0; j--) { t = a[j]; a[j] = a[j-1]; a[j-1] = t }
    return a[int((n + 1) / 2)]
  }
  FNR == 1 { file++ }
  !($1 in unit) { unit[$1] = $3; order[++count] = $1 }
  { v[file, $1] = v[file, $1] " " $2 }
  END {
    print "| Measurement | Unpatched | Patched |"; print "|---|---|---|"
    for (i = 1; i <= count; i++) { n = order[i]; print "| " n " | " median(v[1, n]) " " unit[n] " | " median(v[2, n]) " " unit[n] " |" }
  }' "$tmp/before" "$tmp/after"
