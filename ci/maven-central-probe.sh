#!/usr/bin/env sh
# #95 — Is Maven Central reachable from where our Android builds resolve?
#
# A probe, not a gate: it always exits 0. The product is the single MAVEN-PROBE
# line at the end, which is what the removal condition in TOOLING.md counts. Run it
# on a fleet build host — the box that runs the runner — or start the manual
# `maven-central-probe` job, which runs it there for you. A laptop on another
# network answers a different question, and this question is network-specific by
# nature.
#
# Why both origins are probed, every time: CI injects Google's GCS mirror AHEAD of
# mavenCentral() (.gradle-mirror-init in .gitlab-ci.yml, into pluginManagement,
# dependencyResolutionManagement and the root buildscript repositories). Every
# request the mirror can serve never reaches Central, so a green Android build is
# evidence about the mirror. This script is the only place the two origins are
# compared, and the only place their bytes are compared — a mirror that starts
# serving different content than the tree it mirrors is a different kind of problem
# than a 404, and no status code shows it.
#
# Why the digests below are pinned rather than compared between origins: comparing
# two origins to each other cannot notice both serving the same wrong thing, and an
# HTML error page served with a 200 is a "success" to any check that stops at the
# status code. Each coordinate is pinned to the SHA-256 measured on 2026-12-25 from
# three independent hosts — repo.maven.apache.org, repo1.maven.org and
# maven-central.storage-download.googleapis.com — which agreed on all four, byte for
# byte. A pin is rotated only by re-measuring agreement across at least two of those
# hosts; changing a pin to whatever one host returns today deletes the signal the pin
# exists to produce.
#
# Plain sh on purpose: the job that plays this runs in the stripped Alpine image the
# other guards use, where bash is not installed. Nothing here is a bashism — no
# arrays, no here-strings, no `local` — and the external commands are curl, wc, cut
# and sha256sum, all present in that image or in busybox.
#
# Usage:       ci/maven-central-probe.sh
# Environment: CENTRAL, MIRROR   origins
#              TIMEOUT           seconds per request, default 45 (curl's -m, which
#                                also covers any redirects it follows)
#              ROUNDS            repeat count, default 2 — one artifact can 404 by
#                                accident; the condition counts runs, not files
#              TMPDIR            preferred parent for the scratch directory. The probe
#                                works inside a fresh mktemp directory under it (default
#                                parent /tmp) and never writes into the working tree; if
#                                no scratch directory can be created it writes nothing at
#                                all and says so with verdict=no-probes note=…
# Exit status: always 0. Read the fields on the MAVEN-PROBE line.
set -u

CENTRAL="${CENTRAL:-https://repo.maven.apache.org/maven2}"
MIRROR="${MIRROR:-https://maven-central.storage-download.googleapis.com/maven2}"
TIMEOUT="${TIMEOUT:-45}"
ROUNDS="${ROUNDS:-2}"

# A ROUNDS that is not all digits used to make `[ 1 -le abc ]` print "Illegal number"
# once per round: measured under dash before this guard went in — the loop body never
# ran, the verdict came out no-probes and the exit status stayed 0, but the job log
# filled with an error nobody asked for. The guard turns the same case into the quiet
# answer. Only an all-digit string counts as a number, and a leading zero is part of
# the number rather than a problem: measured, ROUNDS=01 runs exactly one round.
case "$ROUNDS" in
  ''|*[!0-9]*)
    echo "maven-central-probe: ROUNDS='$ROUNDS' is not a count; using 0" >&2
    ROUNDS=0
    ;;
esac

# Scratch goes to a fresh directory under TMPDIR, never into the checkout. This used
# to fall back to `.` when mkdir failed, and a run that did so left central.body,
# mirror.body and coords.txt sitting at the root of a working tree — measured, three
# untracked files, still there after the trap fired, because the trap removed the
# directory and those files were no longer in one. A probe with nowhere to write is a
# result worth printing; it is not a reason to write somewhere that is tracked.
WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/maven-central-probe.XXXXXX" 2>/dev/null) || WORKDIR=""
if [ -z "$WORKDIR" ]; then
  echo "MAVEN-PROBE host=$(hostname) date=$(date -u +%Y-%m-%dT%H:%M:%SZ) \
rounds=$ROUNDS central_ok=0/0 central_wrong=0 mirror_ok=0 mirror_wrong=0 \
verdict=no-probes note=no-scratch-directory"
  exit 0
fi
trap 'rm -rf "$WORKDIR"' EXIT INT TERM

# "<path> <expected sha256>", one per line. The paths are the coordinates the
# 2026-12-23 outage was measured against — the whole org/jetbrains/kotlin/ line and
# com/google/guava/ alike — so the probe checks the failure we actually saw rather
# than a hypothetical one, and a POM and a JAR are both listed because a CDN can
# serve metadata and fail on object bodies. Deliberately pinned and never read from
# the build: what the build resolves moves with every dependency bump, while this
# list stays a fixed yardstick for comparing one day to the next.
#
# The list goes through a file, not `for x in $LIST`: these entries are two fields
# each, and unquoted word splitting would walk the path and the digest as separate
# iterations — measured, with the digest-as-path coming back 404 and every pin
# comparing against an empty expectation. A `while read` off a file keeps the pair
# together, and reading from a file (not a pipe) keeps the loop in this shell so its
# counters survive to the verdict.
COORDS="$WORKDIR/coords.txt"
cat > "$COORDS" <<'COORDS_EOF'
org/jetbrains/kotlin/kotlin-gradle-plugin/2.2.21/kotlin-gradle-plugin-2.2.21.pom e5b59d3c9a46bb7f0f7b49cfc88d698da541a4bd090a5c17d9a00ab47210738c
org/jetbrains/kotlin/kotlin-stdlib/2.2.21/kotlin-stdlib-2.2.21.jar 6558a3d233da56a20934b32159f9db5f86ed5816ef098f78a2c223dc6abb79dd
org/jetbrains/kotlin/kotlin-stdlib/2.1.0/kotlin-stdlib-2.1.0.pom 134e48c17796c1c1027ecbe6c9f1c75c792f535987ab89e1e1dda43f8c366f5e
com/google/guava/guava/33.4.0-jre/guava-33.4.0-jre.pom fa94db40022ddfc775af9ecfb130cce515b96f740daf82f20af846d95054134b
COORDS_EOF

# probe URL OUTFILE -> "<http_code> <sha256> <bytes>"
# The body goes to a file and is digested, not merely sized: same length, different
# bytes is the one divergence a size check cannot see.
probe() {
  code=$(curl -sSL -o "$2" -m "$TIMEOUT" -w '%{http_code}' "$1" 2>/dev/null) || code=000
  size=0
  sha=none
  if [ -f "$2" ]; then
    size=$(wc -c < "$2" 2>/dev/null | tr -d ' \n')
    sha=$(sha256sum "$2" 2>/dev/null | cut -c1-64)
  fi
  [ -n "$code" ] || code=000
  [ -n "$size" ] || size=0
  [ -n "$sha" ] || sha=none
  printf '%s %s %s' "$code" "$sha" "$size"
}

total=0
central_ok=0
mirror_ok=0
central_wrong=0
mirror_wrong=0

round=1
while [ "$round" -le "$ROUNDS" ]; do
  while read -r p want; do
    [ -n "$p" ] || continue
    total=$((total + 1))

    # `set --` hands the probe's three fields to $1..$3; word splitting is the
    # mechanism, and the ${x:-} defaults are what keeps `set -u` from aborting the
    # script — breaking the exit-0 contract — if a field ever goes missing. A
    # missing field reads as a failed request, never as luck.
    set -- $(probe "$CENTRAL/$p" "$WORKDIR/central.body")
    cc="${1:-000}"; csha="${2:-none}"; csize="${3:-0}"
    set -- $(probe "$MIRROR/$p" "$WORKDIR/mirror.body")
    mc="${1:-000}"; msha="${2:-none}"; msize="${3:-0}"

    cnote=""
    mnote=""
    if [ "$cc" = "200" ]; then
      if [ "$csha" = "$want" ]; then
        central_ok=$((central_ok + 1))
      else
        central_wrong=$((central_wrong + 1))
        cnote="  MISMATCH-central(got $csha)"
      fi
    fi
    if [ "$mc" = "200" ]; then
      if [ "$msha" = "$want" ]; then
        mirror_ok=$((mirror_ok + 1))
      else
        mirror_wrong=$((mirror_wrong + 1))
        mnote="  MISMATCH-mirror(got $msha)"
      fi
    fi
    # Detail line: first 12 hex digits is enough to see which side drifted; a
    # mismatch prints the full digest it got, and the pin is two lines below it.
    printf '  round %s  central=%s/%s…/%-8s  mirror=%s/%s…/%-8s  %s%s%s\n' \
      "$round" "$cc" "$(printf '%s' "$csha" | cut -c1-12)" "$csize" \
      "$mc" "$(printf '%s' "$msha" | cut -c1-12)" "$msize" \
      "$(basename "$p")" "$cnote" "$mnote"
  done < "$COORDS"
  round=$((round + 1))
done

# One word naming the worst condition — but nothing hides behind it: the line prints
# every counter each time, so a run that is both partial and serving wrong bytes
# shows both, and the verdict only decides which one gets read first.
#
# `content-mismatch` outranks the reachability verdicts on purpose. "Central is down"
# is a reason to keep the mirror. "Both origins returned 200 and neither matched the
# pin" means the anchor or the content is wrong, and that must not be walked past on
# the way to a removal decision.
if [ "$total" -eq 0 ]; then
  verdict="no-probes"
elif [ "$central_wrong" -gt 0 ] || [ "$mirror_wrong" -gt 0 ]; then
  verdict="content-mismatch"
elif [ "$central_ok" -eq "$total" ]; then
  verdict="central-healthy"
elif [ "$central_ok" -eq 0 ]; then
  verdict="central-unreachable"
else
  verdict="central-partial"
fi

echo "MAVEN-PROBE host=$(hostname) date=$(date -u +%Y-%m-%dT%H:%M:%SZ) \
rounds=$ROUNDS central_ok=$central_ok/$total central_wrong=$central_wrong \
mirror_ok=$mirror_ok/$total mirror_wrong=$mirror_wrong verdict=$verdict"

if [ "$central_wrong" -gt 0 ] || [ "$mirror_wrong" -gt 0 ]; then
  echo "MAVEN-PROBE: a 200 came back whose SHA-256 is not the pinned one. Do not"
  echo "MAVEN-PROBE: remove the mirror and do not re-pin to what you just got. Read"
  echo "MAVEN-PROBE: #95 and re-measure across the three hosts named in this script."
  while read -r p want; do
    [ -n "$p" ] || continue
    echo "MAVEN-PROBE pin: $want  $p"
  done < "$COORDS"
fi

# 0 always. This becomes a gate only if someone decides it should, and that decision
# belongs in front of the removal, not hidden in an exit code.
exit 0
