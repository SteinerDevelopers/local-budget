#!/usr/bin/env bash
set -e
# Install the sonar-scanner CLI used by the blocking `sonarqube-check` gate.
#
# Origins. binaries.sonarsource.com returns 403 (historical — the reason this
# moved to Maven in the first place). repo1.maven.org answered 404 for every
# artifact probed on 2026-12-23 (a CDN-level block: 404 + retry-after ~66500s)
# and answered 200 again on 2026-12-24, so the block is intermittent rather
# than permanent — which is why there are three origins below, bounded
# retries, and no single unfallbacked download behind a gate that blocks
# merges.
#
# Integrity, and exactly what that guarantee is. This artifact is an
# executable toolchain that runs on our runner, and until now whatever any
# origin returned was unzipped and linked with no check at all; a fallback
# origin without a digest is a supply-chain opening, not merely a reliability
# one. The pin below is a SHA-256 obtained by measurement, not by signature:
# on 2026-12-24 the zip was downloaded from all three origins —
# repo1.maven.org, repo.maven.apache.org and the GCS mirror of Maven Central —
# and the three were byte-identical at 60332990 bytes, each matching the
# published .sha1 for that path (5ebf01be2a9a37431e680527e7e2cc8496db5962).
# That is cross-origin agreement against upstream's own checksum. It is NOT
# signature verification, and the hole that leaves is stated here rather than
# glossed: the checksum and the artifact come from the same set of mirrors, so
# an attacker who can write to the mirrors can lie to this check the same way
# they lied to the download, and nothing above these origins is consulted.
# What the pin does buy is the failure mode that actually happens — a mirror
# serving a truncated, stale or swapped file — turned into a loud named error
# instead of an executed binary nobody looked at.
#
# Bump SONAR_SHA256 only together with SONAR_ARTIFACT, and re-measure it the
# same way: published .sha1 first, then the cross-origin download, and require
# the origins to agree before the new value goes in.
SONAR_VERSION="8.5.0.16571"
SONAR_DIR="sonar-scanner-${SONAR_VERSION}-linux-x64"
SONAR_BIN="bin/sonar-scanner"
SONAR_ARTIFACT="org/sonarsource/scanner/cli/sonar-scanner-cli/${SONAR_VERSION}/sonar-scanner-cli-${SONAR_VERSION}-linux-x64.zip"
SONAR_SHA256="62a200079f5ed38682e59ce5fb507f75b7a3c8dd672cfaf647be15a2406422cd"
SONAR_ORIGINS=(
    "https://repo1.maven.org/maven2"
    "https://repo.maven.apache.org/maven2"
    "https://maven-central.storage-download.googleapis.com/maven2"
)

# Overridable so the whole script can be exercised end to end without root.
# CI uses the defaults.
DEST="${SONAR_DEST:-/opt}"
BINLINK="${SONAR_BINLINK:-/usr/local/bin/sonar-scanner}"
ZIP="${SONAR_ZIP:-/tmp/sonar-scanner.zip}"

# Infrastructure reds, named, so a network or image event cannot be read as a
# quality-gate verdict. Both keep the job red on purpose: reliability is fixed
# in the installer, not by quieting a blocking gate.
#   97 — no origin served a copy that verified.
#   98 — a prerequisite this script needs is missing from the image.
EX_ERR_UNAVAILABLE=97
EX_ERR_PREREQ=98

# Both tools below are present on the runner image today — proven, not
# assumed: job 25035 (main, 2026-12-24) prints `sonar-scanner fetched from
# https://repo1.maven.org/maven2`, then `Analyzing bill_editor_sheet.dart...`
# and `EXECUTION SUCCESS`, which means this same python-heredoc unpack path
# produced a binary the job then ran off PATH. A green pipeline yesterday is
# not an error message tomorrow, though, so each one is named here when it is
# missing instead of failing later as a mystery.
if ! command -v python3 >/dev/null 2>&1; then
    echo "SONAR-UNAVAILABLE: python3 is required to unpack sonar-scanner and" \
         "is not on PATH. This is an image/prerequisite failure, not a" \
         "SonarQube quality-gate failure (exit $EX_ERR_PREREQ)." >&2
    exit "$EX_ERR_PREREQ"
fi
# --retry-all-errors needs curl >= 7.71; print the version so the first
# pipeline says which curl it ran on rather than leaving it to be guessed.
echo "installer: curl $(curl --version | head -1 | cut -d' ' -f2)," \
     "python3 $(python3 -V 2>&1 | cut -d' ' -f2)," \
     "${#SONAR_ORIGINS[@]} origins, digest pinned"

fetched=""
mismatches=0
# Timeout budget, measured rather than guessed: the complete 60,332,990-byte
# download took 5.39 s, 5.05 s and 17.69 s from repo1 and 11.79 s from the GCS
# mirror on 2026-12-24 (`curl -w '%{time_total}'`, three samples). -m 120 per
# attempt is ~7x the worst sample; the worst case this loop can spend is
# 3 origins x (3 x 120 s + 2 x 5 s delays) ~= 18.5 minutes, and it gets there
# only if every attempt hangs to its full cap instead of failing.
for base in "${SONAR_ORIGINS[@]}"; do
    if ! curl -sfL --connect-timeout 15 -m 120 --retry 3 --retry-delay 5 \
            --retry-all-errors "$base/$SONAR_ARTIFACT" -o "$ZIP"; then
        # A failed fetch leaves a truncated file where the good one was; drop
        # it so nothing downstream can mistake a partial zip for a verified one.
        rm -f "$ZIP"
        echo "WARN: sonar-scanner fetch failed from $base" >&2
        continue
    fi
    got="$(sha256sum "$ZIP" | cut -d' ' -f1)"
    if [ "$got" != "$SONAR_SHA256" ]; then
        # Name the origin that served something it should not have, and keep
        # the mismatch on the record instead of silently trying the next copy:
        # this is the event the check exists to catch, and "which origin" is
        # the first thing anyone investigating it will need.
        echo "ERROR: sonar-scanner digest mismatch from $base" >&2
        echo "  expected $SONAR_SHA256" >&2
        echo "  actual   $got" >&2
        rm -f "$ZIP"
        mismatches=$((mismatches + 1))
        continue
    fi
    echo "sonar-scanner fetched from $base and verified against the pinned digest"
    fetched=1
    break
done

if [ -z "$fetched" ]; then
    # Deliberate stance, since a mismatch is the very event this check exists
    # for: a mismatch moves on to the next origin rather than aborting. One
    # mirror serving stale or swapped bytes is the failure this fleet has
    # actually measured (repo1 404'd on 2026-12-23 and served the pinned file
    # on 2026-12-24), and two more copies exist to agree with each other.
    # Abort-on-first-mismatch would let one bad mirror turn a blocking gate red
    # when three honest ones are configured. What must not be lost is the
    # record, so every mismatch is printed with its origin above and counted
    # into the marker below.
    echo "SONAR-UNAVAILABLE: sonar-scanner could not be downloaded and" \
         "digest-verified from any of ${#SONAR_ORIGINS[@]} origins" \
         "($mismatches digest mismatch(es) above). This is an infrastructure" \
         "failure, NOT a SonarQube quality-gate failure (exit" \
         "$EX_ERR_UNAVAILABLE)." >&2
    exit "$EX_ERR_UNAVAILABLE"
fi

# Resolve DEST to an absolute path BEFORE cd-ing into it. The python guard
# below realpath()s its destination; left relative, that resolution happens
# from inside DEST and the guard compares against DEST/DEST, silently loosening
# itself. CI passes /opt (already absolute), but the override knobs above are
# advertised for local end-to-end runs and must not be a trap.
mkdir -p "$DEST" "$(dirname "$BINLINK")"
DEST="$(cd "$DEST" && pwd)"
export DEST ZIP

python3 <<'PYEOF'
import zipfile, os, stat
z = zipfile.ZipFile(os.environ['ZIP'])
dest = os.environ['DEST']
# The digest pin above is what makes this archive trusted; this guard is the
# cheap belt behind it. zipfile has no built-in limit on `..` in member names,
# so an archive that escaped DEST would write anywhere the runner user can
# write. Refuse the whole extraction rather than some of it: a scanner zip
# that needs escaping is not a scanner zip.
dest_dir = os.path.realpath(dest)
for info in z.infolist():
    target = os.path.realpath(os.path.join(dest, info.filename))
    if target != dest_dir and not target.startswith(dest_dir + os.sep):
        raise SystemExit(f'refusing to extract {info.filename}: escapes {dest}')
for info in z.infolist():
    z.extract(info, dest)
    if '/bin/' in info.filename:
        path = os.path.join(dest, info.filename)
        if os.path.isfile(path):
            os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
PYEOF

# Verify the binary the job will actually exec is there and executable before
# pointing a symlink at it. `ln -sf` happily creates a dangling link, and the
# job would then fail 60 lines later on an exec error with nothing naming the
# installer as the cause.
if [ ! -x "$DEST/$SONAR_DIR/$SONAR_BIN" ]; then
    echo "ERROR: extraction finished but $DEST/$SONAR_DIR/$SONAR_BIN is not an" \
         "executable file — the archive layout changed or extraction did not" \
         "complete. Not a SonarQube quality-gate failure." >&2
    exit 1
fi
ln -sf "$DEST/$SONAR_DIR/$SONAR_BIN" "$BINLINK"
# The verified archive has done its job; 60 MB of it is not wanted for the
# rest of the job. Failures above leave it in place for whoever looks.
rm -f "$ZIP"
