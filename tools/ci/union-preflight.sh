#!/bin/sh
# union-preflight — analyze the tree that will actually exist once the merge lands.
#
# WHY THIS EXISTS
#
# This instance runs GitLab Community Edition. "Pipelines for merged results"
# and merge trains are paid-tier features, so every merge-request pipeline here
# builds `refs/merge-requests/<iid>/head` — the source branch exactly as pushed,
# with the target branch *not* folded in. Measured on this box, three ways: the
# runner trace prints `Checking out … (ref is refs/merge-requests/120/head)`, an
# MR payload carries no `merge_ref`, and `/projects/:id/merge_trains` answers 404.
# So CI here proves each branch green *alone*. Two merge requests that each pass
# on their own can still break the repository the moment both are in, and nothing
# on this box sees that until it is already on `main`.
#
# This is not hypothetical. On 2026-12-18 the duplicate-key gate reported
# `DUPLICATE KEY: tz-dst-probe.artifacts` at line 582 of `.gitlab-ci.yml` sixty
# seconds *after* the MR that deleted that duplicate had merged. Both readings
# were correct: the gate was reading a stale MR head while the fix sat on `main`.
# A truthful gate contradicted itself across a merge, and only a human holding
# both trees could tell why. That is the hole this script closes, at the level we
# can afford — the mechanical merge, and one static analysis of the result.
#
# WHAT IT CHECKS, AND WHAT IT HONESTLY DOES NOT
#
# Checks: that the target tip merges into this head without conflict, and that
# the merged tree still resolves dependencies and passes `flutter analyze`.
# Does NOT check: behaviour. Logic-level unions — where both sides compile and
# the combination is still wrong — need the full suite run on the merged tree,
# which the single runner cannot afford per merge request. This is a compile-level
# net, not a merged-result pipeline, and every green run says so out loud rather
# than letting its own green read as stronger than it is.
#
# WOULD PASS BLIND, SO IT IS ASSERTED
#
# The dangerous failure of a script like this is not a false red, it is a quiet
# no-op: if the merge had not actually happened, `flutter analyze` would
# cheerfully analyze the un-merged head and hand back a green that means nothing.
# Hence the MERGE_HEAD assertion below, and the two pre-flight skips that refuse
# to run where there is no union to build.
#
# Rehearse it locally, without CI:
#   git clone -q . /tmp/upt && cd /tmp/upt
#   CI_PIPELINE_SOURCE=merge_request_event \
#     CI_MERGE_REQUEST_TARGET_BRANCH_NAME=main sh tools/ci/union-preflight.sh

set -eu

# On a merge-request pipeline the platform knows the target branch. If that
# variable is ever missing, guessing `main` would analyze some other union and
# report it as this MR's result — a wrong green is worse than a red. Refuse.
# (Locally, where CI_PIPELINE_SOURCE is set by hand, unset means "rehearse
# against main", which is what the harness does.)
if [ "${CI_PIPELINE_SOURCE:-}" = "merge_request_event" ] \
   && [ -z "${CI_MERGE_REQUEST_TARGET_BRANCH_NAME:-}" ]; then
  printf '%s\n' "union-preflight: SELF-TEST FAILED — CI_MERGE_REQUEST_TARGET_BRANCH_NAME is unset on an MR pipeline."
  printf '%s\n' "union-preflight:   refusing to guess the target: the wrong target is the wrong union."
  exit 1
fi
TARGET="${CI_MERGE_REQUEST_TARGET_BRANCH_NAME:-main}"
MERGE_LOG=/tmp/union-merge.log
PUBGET_LOG=/tmp/union-pubget.log
ANALYZE_LOG=/tmp/union-analyze.log
say() { printf '%s\n' "union-preflight: $*"; }

# 1. A union exists only on a merge-request pipeline. On a branch pipeline the
#    checked-out head *is* the tree under test; reporting "OK" there would be the
#    blind pass this file exists to prevent.
if [ "${CI_PIPELINE_SOURCE:-}" != "merge_request_event" ]; then
  say "skipped — CI_PIPELINE_SOURCE is '${CI_PIPELINE_SOURCE:-unset}', not merge_request_event."
  say "  a branch pipeline has no target folded in, so there is nothing here to union-check."
  exit 0
fi

# Container images do not promise git: the alpine jobs in this very file run
# `apk add --no-cache git` for exactly that reason. Ask, and print which way it
# went, rather than assuming the flutter image happens to carry it.
if ! command -v git >/dev/null 2>&1; then
  say "git is not in this image — installing it (the house idiom for the flutter image)"
  # A registry outage is this job's failure, not the author's. Name it instead of
  # letting `set -e` die with raw apt output as the last line of the job.
  apt-get update -qq && apt-get install -y -qq --no-install-recommends git \
    || { say "SELF-TEST FAILED — this image has no git and apt could not provide one."; exit 1; }
fi
say "git $(git --version | awk '{print $3}')"

HEAD_SHA=$(git rev-parse --short HEAD)
# The target is fetched into a NAMED ref and referred to by name everywhere
# below; FETCH_HEAD is not safe for this job. Measured 2026-12-19 on a --depth 1
# clone: the deepening fetch rewrote FETCH_HEAD to `feat-caller` — the branch
# already checked out — so the ancestor test answered YES and the gate reported
# "head already contains main" for a branch that was one commit behind. A named
# ref cannot be moved by somebody else's fetch, which is the difference between
# a gate and a green that means nothing.
TIP_REF="refs/remotes/origin/$TARGET"

# A shallow checkout (the runner default is a small GIT_DEPTH) shares no merge
# base with the target, and `git merge` then prints "refusing to merge
# unrelated histories" — which the conflict branch below would report as a
# CONFLICT the author has no way to fix, on every single pipeline. Measured: a
# --depth 1 clone of this repo reported "605 behind" and a conflict that does
# not exist. So deepen first, and if there is still no merge base, name the
# actual cause instead of blaming the merge.
if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
  say "checkout is shallow — deepening so the merge base exists…"
  git fetch -q --unshallow origin "+refs/heads/$TARGET:$TIP_REF" 2>/dev/null \
    || say "  (--unshallow did not succeed; testing for a merge base anyway)"
fi
git fetch -q origin "+refs/heads/$TARGET:$TIP_REF"
TIP=$(git rev-parse --short "$TIP_REF")

# No merge base means "the merged result" is not even a defined tree. That is an
# instrument failure, not the MR's fault, and it is reported as such.
if [ -z "$(git merge-base "$TIP_REF" HEAD 2>/dev/null || true)" ]; then
  say "SELF-TEST FAILED — no merge base between head $HEAD_SHA and $TARGET@$TIP."
  say "  a shallow checkout is the usual cause: this job needs enough history to"
  say "  find where the two branches parted (GIT_DEPTH: \"0\"), which is why the job"
  say "  sets it rather than trusting the runner default."
  exit 1
fi

# 2. If the head already contains the target tip, the head pipeline *is* the
#    union check. Merging here is a no-op, and calling that "merged result clean"
#    would overstate what was proven.
if git merge-base --is-ancestor "$TIP_REF" HEAD; then
  say "skipped — head $HEAD_SHA already contains $TARGET@$TIP."
  say "  nothing to fold in: this pipeline's own green is the union's green."
  exit 0
fi

BEHIND=$(git rev-list --count HEAD.."$TIP_REF")
AHEAD=$(git rev-list --count "$TIP_REF"..HEAD)
say "head $HEAD_SHA is $AHEAD ahead of / $BEHIND behind $TARGET@$TIP — building the union…"

# `git merge` needs an identity even though nothing is committed here, and a
# runner checkout has none configured.
git config user.email >/dev/null 2>&1 || git config user.email "ci@steiner.local"
git config user.name  >/dev/null 2>&1 || git config user.name  "union-preflight"

if ! git merge --no-ff --no-commit "$TIP_REF" >"$MERGE_LOG" 2>&1; then
  say "CONFLICT — this MR and $TARGET@$TIP cannot be combined mechanically."
  say "  conflicted path(s):"
  # `|| true` on the diagnostics: losing the remedy text or the abort to a dying
  # pipe would turn an honest conflict report into a mystery.
  git diff --name-only --diff-filter=U | sed 's/^/    /' || true
  sed 's/^/    | /' "$MERGE_LOG"
  say "  remedy (CE has no rebase button, so update locally — playbook law):"
  say "    git fetch origin && git merge origin/$TARGET && git push"
  git merge --abort 2>/dev/null || true
  exit 1
fi

# 3. The assertion described in the header: prove a merge really is in progress
#    before spending a minute of runner time calling the result a union.
if [ -z "$(git rev-parse -q --verify MERGE_HEAD 2>/dev/null || true)" ]; then
  say "SELF-TEST FAILED — merge reported success but no MERGE_HEAD exists."
  say "  the tree under analysis would be the un-merged head; refusing to report that as a union result."
  exit 1
fi
CHANGED=$(git diff --cached --name-only | wc -l | tr -d ' ')
say "union built: $CHANGED file(s) folded in from $TARGET@$TIP — analyzing the merged tree…"

# The union is analyzed where the app lives. If the merge moved or removed app/
# (a layout change landing on the target), analyzing whatever remained would be
# a green about some other tree — so name it and stop rather than continue.
if ! cd app 2>/dev/null; then
  say "SELF-TEST FAILED — no app/ directory in the merged tree; refusing to analyze anything else."
  exit 1
fi
set +e
flutter pub get >"$PUBGET_LOG" 2>&1
PUB_RC=$?
set -e
if [ "$PUB_RC" -ne 0 ]; then
  say "FAILED — dependencies do not resolve in the merged tree (flutter pub get, rc=$PUB_RC):"
  tail -30 "$PUBGET_LOG" | sed 's/^/    | /'
  say "  usually a version constraint one side changed; fix it on this branch."
  exit 1
fi

set +e
flutter analyze >"$ANALYZE_LOG" 2>&1
AN_RC=$?
set -e
if [ "$AN_RC" -ne 0 ]; then
  say "FAILED — the merged tree does not analyze clean (flutter analyze, rc=$AN_RC)."
  { grep -E "^ +(error|warning)" "$ANALYZE_LOG" | head -25; tail -4 "$ANALYZE_LOG"; } \
    | awk '!seen[$0]++' | sed 's/^/    | /' || true
  # Careful with the claim being made here: this job has NOT analyzed either side
  # on its own, so it must not assert that the combination is what broke. What it
  # can say is where the independent evidence lives — app-test analyzes this same
  # head in this same pipeline, so green-there-plus-red-here is what identifies a
  # union break, and red-there-means-fix-that-first.
  say "  app-test analyzes this same head in this same pipeline: if that job is green and this one"
  say "  is red, the break belongs to the combination, not to your branch alone. If app-test is red"
  say "  too, settle that first — this job is not independent evidence about a broken head."
  say "  either way the remedy starts the same:  git fetch origin && git merge origin/$TARGET"
  exit 1
fi

say "OK — the merged result resolves and analyzes clean ($BEHIND commit(s) of $TARGET folded in)."
say "  limit, stated on every green: this is a compile-level union check, not a suite run."
