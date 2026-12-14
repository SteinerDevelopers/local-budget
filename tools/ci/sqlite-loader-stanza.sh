#!/usr/bin/env bash
# CI guard: every test file that touches AppDatabase must pin the SQLite
# loader name.
#
# Why this exists (pipeline 1154, job data-test): the `dart:stable` image gets
# SQLite from `libsqlite3-0`, which ships `libsqlite3.so.0` and NOT the bare
# `libsqlite3.so` the sqlite3 package tries by default. A development box
# usually has both — this one does (`/usr/lib/x86_64-linux-gnu/libsqlite3.so`
# is a symlink to `.so.0`) — so a test file that forgets the
# `open.overrideFor(...)` stanza is green locally and fails on the runner with
# "Failed to load dynamic library 'libsqlite3.so'". Five files did exactly that.
#
# The stanza is per-isolate, so it cannot live in a shared helper: `dart test`
# runs each file in its own isolate and the override must be set before the
# first open. That is why the guard is a grep rather than a refactor.
#
# Exit 0 with nothing to say when every file is honest; exit 1 naming each file
# that is not. Silence never reads clean (playbook measurement M9), so the
# passing case prints the count it checked.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
cd "$root/packages/data/test"

missing=()
while IFS= read -r f; do
  grep -q 'overrideFor' "$f" || missing+=("$f")
done < <(grep -l 'AppDatabase' *.dart 2>/dev/null | sort)

if [ "${#missing[@]}" -gt 0 ]; then
  echo "sqlite-loader-stanza: ${#missing[@]} test file(s) open a database without pinning the loader:" >&2
  for f in "${missing[@]}"; do
    echo "  packages/data/test/$f" >&2
  done
  cat >&2 <<'FIX'
Add, in that file's main():

    sqlite3_open.open.overrideFor(
      sqlite3_open.OperatingSystem.linux,
      () => DynamicLibrary.open('libsqlite3.so.0'),
    );

with imports `dart:ffi` and `package:sqlite3/open.dart as sqlite3_open`.
FIX
  exit 1
fi
echo "sqlite-loader-stanza: $(grep -l 'AppDatabase' *.dart | wc -l) database test files, all pinning libsqlite3.so.0"
