#!/bin/sh
# CI guard: no mapping key declared twice in a CI YAML file.
#
# Why this exists (2026-12-17, issues #84 and #86, found while fixing #84):
# `tz-dst-probe` declared `artifacts:` TWICE in one mapping — the lane's own
# `junit-tz-dst.xml` + `cf-evidence` at the top, and a pasted block naming
# `junit.xml`, `app/coverage/lcov.info` and `app/coverage/cobertura.xml` at the
# bottom. YAML keeps the LAST value of a duplicate key and says nothing, so the
# effective contract was three files the job never writes. The job's own comment
# even said the artifacts block existed to keep the lane's evidence. No run of
# that lane ever uploaded anything: job 15708 on 18deb32 logs five
# `no matching files` warnings and `GET /projects/10/jobs/15708/artifacts`
# answers 404 {"message":"404 Not Found"} — the lane's JUnit report and its
# `cf-evidence` failure record were thrown away on every pipeline, including
# the failure-analysis pipelines whose whole purpose is surviving a retry. The
# control on that endpoint is job 15703, which does upload and answers 200 with
# zip bytes; `/artifacts/browse` 404s for both and proves nothing either way.
# #84 was the mirror case one level over: `data-coverage` declared
# `cobertura-data.xml`, which nothing in the job wrote — 1 warning on job 15575
# (pipeline 1350), 0 on the fixed run 15703.
#
# Neither was caught in review because both look correct in isolation. The only
# reliable check is to read the file the way the loader does and ask whether any
# key repeats under its parent — which GitLab, pyyaml and every editor do
# silently. So this guard asks it loudly.
#
# Self-test law (playbook docs/ci-cd.md: a guard must prove it can fail, in CI,
# every pipeline): the detector runs against the real file AND against fixtures
# whose right answers are known — including a copy of the defect that motivated
# it. A run where the fixtures misbehave exits 1 as "blind", because a guard
# that passes for the wrong reason is worse than no guard.
#
# Usage: tools/ci/yaml-dup-key-guard.sh [FILE ...]   (default: .gitlab-ci.yml)
# Exit 0 clean, 1 duplicates found or the self-test failed, 2 the detector
# could not read a file (a guard that cannot read must not report clean).

set -eu

here=$(dirname "$0")
det="$here/yaml-dup-keys.awk"
test -f "$det" || { echo "yaml-dup-key-guard: detector $det missing — cannot guard"; exit 1; }

work=$(mktemp -d) || { echo "yaml-dup-key-guard: mktemp failed"; exit 1; }
trap 'rm -rf "$work"' EXIT

# ── self-test: the detector must fail on the bug it exists for ───────────────
cat > "$work/dup.yml" <<'EOF'
tz-dst-probe:
  stage: test
  artifacts:
    paths:
      - junit-tz-dst.xml
  script:
    - echo running
  artifacts:
    paths:
      - junit.xml
EOF
if awk -f "$det" "$work/dup.yml" >"$work/dup.out" 2>&1; then
  echo "yaml-dup-key-guard: SELF-TEST FAILED — a duplicated 'artifacts:' passed clean."
  echo "  The detector is blind; not trusting its verdict on the real file."
  sed 's/^/    /' "$work/dup.out"
  exit 1
fi
grep -q 'DUPLICATE KEY: tz-dst-probe.artifacts' "$work/dup.out" || {
  echo "yaml-dup-key-guard: SELF-TEST FAILED — found a duplicate but not the one on screen:"
  sed 's/^/    /' "$work/dup.out"; exit 1; }
grep -q 'further key' "$work/dup.out" || {
  echo "yaml-dup-key-guard: SELF-TEST FAILED — one defect must print one line, with the"
  echo "  shadowed descendants counted rather than listed. Output was:"
  sed 's/^/    /' "$work/dup.out"; exit 1; }

# ── self-test: legal YAML must not read as duplicates ────────────────────────
# Two shapes this repo relies on and a first draft of the detector got wrong:
#   - repeated keys across the ITEMS of a list (every `rules:` in this file);
#   - `goldens:generate` — a plain YAML key may contain a colon, so a job name
#     with a colon is ONE key, not a nested one.
cat > "$work/legal.yml" <<'EOF'
goldens:generate:
  stage: test
  rules:
    - if: '$CI_PIPELINE_SOURCE == "merge_request_event"'
      when: never
    - if: '$CI_COMMIT_BRANCH == "main"'
      when: on_success
  script:
    - echo "junit: not-a-key"
    - |
      coverage: also-not-a-key
      coverage: still-text-inside-a-block-scalar
.package-template: &tpl
  stage: test
other-job:
  <<: *tpl
EOF
if ! awk -f "$det" "$work/legal.yml" >"$work/legal.out" 2>&1; then
  echo "yaml-dup-key-guard: SELF-TEST FAILED — legal YAML read as duplicates."
  echo "  A guard that cries wolf gets its allow_failure turned on, then ignored."
  sed 's/^/    /' "$work/legal.out"; exit 1
fi

# ── the real scan ────────────────────────────────────────────────────────────
targets=$*
[ -n "$targets" ] || targets=".gitlab-ci.yml"
status=0
for f in $targets; do
  if ! test -f "$f"; then
    echo "yaml-dup-key-guard: cannot read $f — refusing to call that clean"; status=1; continue
  fi
  if ! out=$(awk -f "$det" "$f" 2>&1); then
    echo "yaml-dup-key-guard: $f"; printf '%s\n' "$out"; status=1
  else
    printf '%s\n' "$out"
  fi
done
[ "$status" -eq 0 ] && echo "yaml-dup-key-guard: OK — self-test bit on the known defect, legal YAML stayed quiet."
exit $status
