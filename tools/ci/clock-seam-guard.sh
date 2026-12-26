#!/usr/bin/env bash
# CI guard: every clock read in lib code goes through AppClock.
#
# Why this exists (2026-12-14, the golden-clock seam): a golden pixel is a
# function of the image, the fonts and THE DATE. `libfaketime` was measured to
# install and freeze `date` correctly and then hang `flutter test` at
# "loading golden_test.dart" (jobs 12595/12596 on pipeline 1166; 12576 on
# pipeline 1165 produced nothing for 53 minutes), so the date had to be pinned
# where the code can see it — `AppClock.now()` in packages/core, pinned by the
# golden harness. That holds only while nothing reads the wall clock beside the
# seam: one unswept site is a ref that ages, the exact failure that cost every
# pipeline from 1 December on.
#
# The first sweep missed two sites for shape-specific reasons, and both are
# named here so the same shapes cannot be missed twice:
#   - `clock ?? DateTime.now` — a tear-off, invisible to a `DateTime.now()`
#     search with parentheses (widget_snapshot_service.dart);
#   - `tz.TZDateTime.now(tz.local)` — another package's clock (bill_notifier).
#
# A site that genuinely must read the wall clock — an id or a temp filename that
# needs entropy, where a pinned clock has none — carries `clock-seam: allow`
# within two lines of the read, and the guard counts those openly instead of
# pretending the total is zero. Two lines, not one, because `dart format` moves a
# trailing comment to the closing line of a call it wrapped:
#
#     id: DateTime.now().microsecondsSinceEpoch.toRadixString(
#       36,
#     ), // clock-seam: allow
#
# Measured the hard way on job 12695 (pipeline 1175): the marker was written
# adjacent, the formatter moved it, and the guard failed the generate job on a
# site it had passed locally. Re-run every guard after the formatter touches a
# file — a pass measured on a pre-format tree is not a pass.
#
# Exit 0 naming the counts (silence never reads clean, playbook measurement M9);
# exit 1 naming each file:line that bypasses the seam.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
cd "$root"

seam='packages/core/lib/src/clock.dart'

hits=$(grep -rn --include='*.dart' -E 'DateTime\.now|TZDateTime\.now' \
  app/lib packages/*/lib 2>/dev/null | grep -v "^$seam:" | sort || true)

bad=''
allowed=0
reads=0
while IFS= read -r line; do
  [ -z "$line" ] && continue
  file="${line%%:*}"
  rest="${line#*:}"
  n="${rest%%:*}"
  code="${line#*:*:}"
  # Prose about the clock is not a read of it.
  case "$(printf '%s' "$code" | sed 's/^[[:space:]]*//')" in
    //*|'///'*|'*'*) continue ;;
  esac
  reads=$((reads + 1))
  lo=$((n > 2 ? n - 2 : 1))
  # No `sed … | grep -q` here. `grep -q` exits at the first match, sed then dies on
  # SIGPIPE, and `set -o pipefail` reports THAT as the pipeline's status — so a site
  # that carries its marker can read as unswept when the scheduler lets grep win.
  # Observed on job 28103 (pipeline 1842, sha d514b8dd, an MR touching nothing but
  # `.gitlab-ci.yml`) on `bill_notifier.dart:158`, whose marker sits at 156-157 inside
  # this window; the retried job 28294 ran that same sha and passed. The construct
  # reproduces 5/5 at scale (`sed "s/^/x/"` over 3M lines | `grep -q "x1$"` under
  # `set -euo pipefail` → 141). At a five-line window it is rare, so the race is the
  # mechanism this script refuses to depend on rather than a proven sole cause.
  # Match in bash instead: one subprocess, no pipe, no early exit, no race. The `|| true`
  # is deliberate, not a swallowed failure — under `set -e` a bare `ctx=$(sed …)` whose
  # file had vanished would end the job with sed's exit code and no report, the exact
  # silent nonzero this repo's guard law forbids. A missing file now yields an unswept
  # line naming that file:line: loud, and diagnosable.
  ctx=$(sed -n "${lo},$((n + 2))p" "$file" 2>/dev/null || true)
  case $ctx in
    *'clock-seam: allow'*)
      allowed=$((allowed + 1))
      continue
      ;;
  esac
  bad+="$line"$'\n'
done <<< "$hits"

if [ -n "${bad//[$'\n']}" ]; then
  echo "clock-seam: lib code reads the wall clock outside AppClock:" >&2
  printf '%s' "$bad" | sed 's/^/  /' >&2
  cat >&2 <<'FIX'
Use AppClock.now() (import 'package:core/core.dart'; add it to a `show` clause
if the file has one). It returns DateTime.now() whenever nothing pins it, so
production behaviour is unchanged, and the golden harness pins it so refs stop
expiring on the first of the month.

If this site must read the real clock — an id, a temp filename, anything that
needs entropy rather than a calendar — put `clock-seam: allow` within two lines
of the read, with a sentence saying why.
FIX
  exit 1
fi

echo "clock-seam: $reads wall-clock read(s) in lib, $allowed explicitly allowed, $((reads - allowed)) unswept — AppClock is the seam"
