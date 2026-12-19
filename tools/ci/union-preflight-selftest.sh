#!/bin/sh
# Self-test harness for tools/ci/union-preflight.sh.
#
# NOT wired into CI: it builds scratch repositories under $TMPBASE and runs the
# analyzer twice, which the single runner cannot spend. Run it by hand before
# changing union-preflight.sh — every case below is a regression that was paid
# for in debugging, including the two that produce a false green (an empty
# checkout, and FETCH_HEAD moved by a second fetch).
#
#   PATH=/path/to/flutter/bin:$PATH PUB_CACHE=/path/to/pub-cache sh tools/ci/union-preflight-selftest.sh
#
# Six cases: D branch-pipeline skip, A head-contains-target skip, B clean additive
# union, C real conflict, E the manufactured union break (each side analyzes clean
# alone; the merged tree does not), S shallow clone must not report a conflict.
# Nothing here touches the real origin: the only remotes are under $TMPBASE.
set -u
TMPBASE="${TMPBASE:-/tmp}"
export HOME="$TMPBASE/upt-home"
mkdir -p "$HOME"
command -v flutter >/dev/null 2>&1 || { echo "FATAL: flutter not on PATH — this harness runs the real analyzer"; exit 1; }

SRC=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
ORIG="$TMPBASE/upt-origin"
W="$TMPBASE/upt"
rm -rf "$ORIG" "$W"
git init -q --bare -b main "$ORIG"
git -C "$SRC" push -q "$ORIG" HEAD:refs/heads/main
git clone -q "$ORIG" "$W"
cd "$W"
# A harness that tests nothing must not be able to report a green: assert the
# checkout is real before any case claims to have run.
test -f tools/ci/union-preflight.sh || { echo "FATAL: clone is empty (remote HEAD mis-set)"; exit 1; }
test -d app/lib || { echo "FATAL: app/lib missing — the worktree was not populated"; exit 1; }
echo "checkout ok: $(git rev-parse --short HEAD) with $(grep -c "" tools/ci/union-preflight.sh) script lines"
# The scratch clone can only carry COMMITTED bytes, so an uncommitted edit in the
# worktree gets silently tested as the previous script — which is how one run here
# reported six greens for bytes that no longer existed. Fail instead of printing
# a verdict about the wrong file.
if ! diff -q tools/ci/union-preflight.sh "$SRC/tools/ci/union-preflight.sh" >/dev/null 2>&1; then
  echo "FATAL: the clone's script differs from $SRC/tools/ci/union-preflight.sh."
  echo "       Commit or amend the change first: CI runs committed bytes, and so must this harness."
  echo "       Set UNION_TEST_COMMITTED=1 to test the committed state deliberately."
  [ "${UNION_TEST_COMMITTED:-}" = "1" ] || exit 1
fi
git config user.email t@t.local
git config user.name tester

# ---- base: a symbol with a caller, so main can rename it later -----------------
cat > app/lib/probe_api.dart   <<'D'
int probeCount() => 3;
D
cat > app/lib/probe_user.dart  <<'D'
import 'probe_api.dart';

int useProbe() => probeCount() + 1;
D
git add app/lib/probe_api.dart app/lib/probe_user.dart
git commit -qm "base: probe api with a caller"
git push -q origin HEAD:refs/heads/main
BASE=$(git rev-parse --short HEAD)
echo "base = $BASE"

# ---- branch 1: an unrelated addition (must merge clean and analyze clean) -----
git checkout -qb feat-add
printf 'int probeAddon() => 7;\n' > app/lib/probe_addon.dart
git add app/lib/probe_addon.dart && git commit -qm "feat: add probeAddon"
git push -q origin HEAD:refs/heads/feat-add

# ---- branch 2: a NEW CALLER of the old name (green alone at its base) ---------
git checkout -qb feat-caller "$BASE"
printf "import 'probe_api.dart';\n\nint featureProbe() => probeCount();\n" > app/lib/probe_feature.dart
git add app/lib/probe_feature.dart && git commit -qm "feat: a new caller of probeCount"
git push -q origin HEAD:refs/heads/feat-caller

# ---- branch 3: edits the SAME LINE main will edit (must conflict) -------------
git checkout -qb feat-conflict "$BASE"
printf 'int probeCount() => 4;\n' > app/lib/probe_api.dart
git add app/lib/probe_api.dart && git commit -qm "feat: change probeCount body"
git push -q origin HEAD:refs/heads/feat-conflict

# ---- main: rename the symbol and update ITS callers (green alone) -------------
git checkout -q main
printf 'int probeTotal() => 3;\n' > app/lib/probe_api.dart
printf "import 'probe_api.dart';\n\nint useProbe() => probeTotal() + 1;\n" > app/lib/probe_user.dart
git add app/lib/probe_api.dart app/lib/probe_user.dart
git commit -qm "main: rename probeCount -> probeTotal, update callers"
git push -q origin HEAD:refs/heads/main
echo "main = $(git rev-parse --short HEAD)"

RAN=0; FAILED=0
run() {
  label=$1; want=$2; src=$3; br=$4
  git checkout -q "$br"
  printf '\n=== %s  (expect rc=%s) ===\n' "$label" "$want"
  start=$(date +%s)
  # rc must come from the script, not from a pipe into sed
  CI_PIPELINE_SOURCE="$src" CI_MERGE_REQUEST_TARGET_BRANCH_NAME=main \
    sh tools/ci/union-preflight.sh >/tmp/case.out 2>&1
  rc=$?
  sed 's/^/  /' /tmp/case.out
  RAN=$((RAN+1)); [ "$rc" = "$want" ] || FAILED=$((FAILED+1))
  printf '  -> rc=%s (want %s)  %.0fs\n' "$rc" "$want" "$(($(date +%s)-start))"
  # leave no merge in progress between cases
  git merge --abort 2>/dev/null || true
  git reset -q --hard "$br" 2>/dev/null || true
}

run "D. branch pipeline: no union to build" 0 push main
run "A. head already contains main"         0 merge_request_event main
run "B. clean union, additive"              0 merge_request_event feat-add
run "C. real conflict"                      1 merge_request_event feat-conflict
run "E. MANUFACTURED UNION BREAK"           1 merge_request_event feat-caller
echo
echo "note: for E, feat-caller alone analyzes clean at its base and main alone analyzes"
echo "clean after the rename; only the merged tree is broken."

echo
echo "=== S. shallow checkout must not lie about a conflict ==="
rm -rf "$TMPBASE/upt-shallow"
git clone -q --depth 1 --branch feat-caller file://"$ORIG" "$TMPBASE/upt-shallow"
cd "$TMPBASE/upt-shallow"
CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_TARGET_BRANCH_NAME=main \
  sh tools/ci/union-preflight.sh >"$TMPBASE/sh3.out" 2>&1; src=$?
sed 's/^/  /' "$TMPBASE/sh3.out"
if grep -q "refusing to merge unrelated histories" "$TMPBASE/sh3.out"; then
  echo "  -> FAIL: still reporting unrelated-histories, which reads as a conflict"
  FAILED=$((FAILED+1))
else
  echo "  -> PASS: no unrelated-histories lie (rc=$src)"
fi

echo
echo "=== G. a merged tree with no app/ must refuse, not analyze what is left ==="
cd "$W"
git checkout -qb feat-docs "$BASE"
printf '# union probe\n\ntouches nothing under app/.\n' > UNION_PROBE.md
git add UNION_PROBE.md && git commit -qm "feat: a docs-only change"
git push -q origin HEAD:refs/heads/feat-docs
git checkout -q main
git rm -rq app
git commit -qm "main: remove app/ (layout-change simulation)"
git push -q origin HEAD:refs/heads/main-noapp
# Fresh clone, deliberately: an in-place merge here leaves IGNORED build output
# (.dart_tool/ from an earlier pub get) behind, so app/ still exists on disk and
# the script cds into a directory CI would never have. That difference is the
# point — a runner always starts clean, so the case must too.
rm -rf "$TMPBASE/upt-noapp"
git clone -q --branch feat-docs "file://$ORIG" "$TMPBASE/upt-noapp"
cd "$TMPBASE/upt-noapp"
CI_PIPELINE_SOURCE=merge_request_event CI_MERGE_REQUEST_TARGET_BRANCH_NAME=main-noapp \
  sh tools/ci/union-preflight.sh >"$TMPBASE/g.out" 2>&1; grc=$?
sed 's/^/  /' "$TMPBASE/g.out" | tail -3
if [ "$grc" = 1 ] && grep -q "no app/ directory" "$TMPBASE/g.out"; then
  echo "  -> PASS: refused to analyze a tree that is not the app (rc=1)"
else
  echo "  -> FAIL: rc=$grc, expected 1 with the app/ refusal"
  FAILED=$((FAILED+1))
fi

# An empty harness is not a pass. Count the cases and fail on too few, so a
# broken setup (wrong TMPBASE, missing flutter, an unpopulated clone) cannot read
# as "no errors reported" — measured the day a bad TMPBASE made every case a no-op
# and silence was the only symptom.
EXTRA=0
[ -f "$TMPBASE/sh3.out" ] && EXTRA=$((EXTRA+1))
[ -f "$TMPBASE/g.out" ] && EXTRA=$((EXTRA+1))
echo
echo "selftest: ran $((RAN+EXTRA)) cases, $FAILED with an unexpected rc"
[ "$((RAN+EXTRA))" -ge 7 ] || { echo "selftest: INCOMPLETE — too few cases ran to mean anything"; exit 1; }
[ "$FAILED" = 0 ] || { echo "selftest: FAILED — a case returned the wrong rc"; exit 1; }
echo "selftest: OK"
