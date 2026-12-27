#!/usr/bin/env python3
"""CI probe, report-only: truthful verdicts for `main` pipelines (#85).

Why this exists. Twelve times since 2026-12-06 a pipeline on `main` has reached a
terminal `failed` state with **zero jobs** — nothing to open, nothing that ran, and
`pipeline-tripwire` (the job whose whole job is to exist) absent. The ledger is issue
#85; strike 12 was pipeline 1735 on merge sha `7a1867238`, while its four neighbours in
the same 79-second burst each got a 39-41 job pipeline. So the shape is not "CI was
down"; it is "GitLab created a pipeline row and no job rows". Every one of the twelve
was found by a human noticing a red sha. This makes the reading an instrument.

What makes it worth an instrument instead of a memory is the severity split the ledger
taught (strikes 7-11 vs strike 12, both recorded on #85):

* an unusable pipeline **at the tip of `main`** means main carries no verdict at all —
  the headline failure, grade 2;
* the same thing on a **superseded** commit is a bookkeeping wound: someone reading that
  sha sees a red pipeline with nothing inside it, and it is evidence that must not be
  deleted, but a later commit already carries the verdict — grade 1.

Read-only on purpose. It never `POST`s a retry or a play. A re-run of `main` attaches to
`main`'s current ref, which already has its own pipeline, so a retry cannot repair an
empty one and it *does* overwrite the signature this probe is trying to keep. That is
#85's own rule, stated in its notes: a final pipeline on a recorded commit is evidence
even when the evidence is "no jobs were ever created".

Every job count here is fetched with `per_page=100`. GitLab list endpoints default to 20
rows and this project runs 39-41 jobs per pipeline: a default-paginated count would
report 20 and the probe would call a healthy pipeline healthy for the wrong reason —
the trap the playbook records at `docs/gitlab-api.md`, and why the parameter is not
optional here.

Exit codes are the finding, not a block, and they mean exactly this:

    0  no required job has failed, and every inspected final pipeline is green
    1  a SUPERSEDED pipeline lacks a usable green verdict, or the tip has no inspected
       pipeline — file it on #85
    2  a pipeline at the TIP of main lacks a usable green verdict — say so plainly
    3  the probe could not read what it needed (never a silent 0)

`grade()` reports final pipelines with no jobs, a missing tripwire in a final pipeline,
required jobs that failed/canceled, and required jobs that remain incomplete in a final
pipeline. `manual`
is final for this probe, but is not a green verdict: required manual jobs are listed as
incomplete, while optional manual jobs are reported separately. A nonzero exit from a
scheduled sweep is a report to file on #85; it is not a remedy, and escalating this from
report-only to blocking is the owner's call (Law 4).

Usage
    source /workspace/Workspace/tools/env.sh   # python3 and $GITLAB_TOKEN on this host
    tools/ci/main-pipeline-jobs.py [--limit N] [--json]
    tools/ci/main-pipeline-jobs.py --self-test          # offline, no network

--self-test answers only 0 (every case graded as the ledger says it should) or 3 (a case
disagreed); it never exits 2, because a self-test failure is a broken probe, not a
finding about main.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone

BASE = os.environ.get("GITLAB_URL", "http://192.168.1.98")
PROJECT = os.environ.get("GITLAB_PROJECT", "10")
PER_PAGE = 100  # never lower: this project runs 39-41 jobs per pipeline
TRIPWIRE = "pipeline-tripwire"

# A pipeline that is done changing. Absence of the tripwire is only a finding once a
# pipeline is here: mid-flight a tripwire job that has not started yet is normal, and
# reporting it as a wound would make the probe cry wolf on every running pipeline.
TERMINAL = frozenset({"success", "failed", "canceled", "skipped"})
# GitLab's manual state is final for scheduling, but not a green verdict. Required
# manual jobs therefore need to be visible rather than silently counted as passes.
FINAL_STATES = TERMINAL | {"manual"}
FAILED_STATES = frozenset({"failed", "canceled"})
COMPLETE_STATES = frozenset({"success", "skipped"})

EXIT_HEALTHY, EXIT_SUPERSEDED, EXIT_TIP, EXIT_PROBE = 0, 1, 2, 3

def fixture_job(name: str, status: str, allow_failure: bool = False, **extra) -> dict:
    """Make a job fixture with explicit metadata; missing allow_failure is required."""
    return {"name": name, "status": status, "allow_failure": allow_failure, **extra}


# Synthetic cases for --self-test: the two live shapes from #85's ledger, 1740's measured
# queue values with a green required-job shape, missing tripwires, in-flight and final
# required/optional job states at the tip and below it. A probe that can only be tested
# during an outage is untested.
FIXTURES = [
    {
        "name": "strike 12 as recorded (1735: no jobs, superseded)",
        "pipeline": {
            "id": 1735, "sha": "7a1867238" + "0" * 32, "status": "failed",
            "created_at": "2026-12-25T01:33:37.000Z", "queued_duration": 1,
        },
        "jobs": [],
        "is_tip": False,
        "want_grade": EXIT_SUPERSEDED,
        "want_verdict": "unusable",
    },
    {
        "name": "strikes 7-11 shape (no jobs at the tip: main has no verdict)",
        "pipeline": {
            "id": 1718, "sha": "1" * 40, "status": "failed",
            "created_at": "2026-12-20T04:02:11.000Z", "queued_duration": 1,
        },
        "jobs": [],
        "is_tip": True,
        "want_grade": EXIT_TIP,
        "want_verdict": "unusable",
    },
    {
        "name": "green final shape with 1740's queue measurements (required jobs "
                "succeeded; optional created jobs remain)",
        "pipeline": {
            "id": 1740, "sha": "a31a6234c" + "0" * 31, "status": "manual",
            "created_at": "2026-12-25T01:34:58.256Z",
            "started_at": "2026-12-25T01:35:00.267Z", "queued_duration": 2,
        },
        "jobs": [
            fixture_job(TRIPWIRE, "success", True, queued_duration=2.1,
                        started_at="2026-12-25T01:35:00.267Z"),
            fixture_job("device-scan", "success", queued_duration=629.047695,
                        started_at="2026-12-25T02:06:46.256Z"),
        ] + [fixture_job(f"job-{i}", "created", True) for i in range(38)],
        "is_tip": True,
        "want_grade": EXIT_HEALTHY,
        "want_verdict": "green",
        "want_queue": {"pipeline_queue_s": 2, "max_job_queue_s": 629,
                       "last_job_start_s": 1908},
    },
    {
        "name": "trap: 20 jobs is a page boundary on the default pagination, not a "
                "sickness (this case is only meaningful with per_page=100)",
        "pipeline": {
            "id": 1799, "sha": "2" * 40, "status": "success",
            "created_at": "2026-12-26T00:00:00.000Z", "queued_duration": 5,
        },
        "jobs": [fixture_job(TRIPWIRE, "success", True)]
        + [fixture_job(f"job-{i}", "success") for i in range(19)],
        "is_tip": False,
        "want_grade": EXIT_HEALTHY,
        "want_verdict": "green",
    },
    {
        "name": "in flight at the tip, tripwire not started yet: NOT a finding",
        "pipeline": {
            "id": 1800, "sha": "3" * 40, "status": "running",
            "created_at": "2026-12-26T01:00:00.000Z", "queued_duration": 3,
        },
        "jobs": [fixture_job("app-test", "running"),
                 fixture_job(TRIPWIRE, "created", True)],
        "is_tip": True,
        "want_grade": EXIT_HEALTHY,
        "want_verdict": "in_flight",
        "want_note": "",
    },
    {
        "name": "pending pipeline with no materialized jobs is still in flight",
        "pipeline": {
            "id": 1808, "sha": "b" * 40, "status": "pending",
            "created_at": "2026-12-26T01:15:00.000Z", "queued_duration": 3,
        },
        "jobs": [],
        "is_tip": True,
        "want_grade": EXIT_HEALTHY,
        "want_verdict": "in_flight",
        "want_note": "",
    },
    {
        "name": "optional manual job in an in-flight pipeline is reported separately",
        "pipeline": {
            "id": 1809, "sha": "c" * 40, "status": "running",
            "created_at": "2026-12-26T01:20:00.000Z", "queued_duration": 3,
        },
        "jobs": [fixture_job(TRIPWIRE, "created", True),
                 fixture_job("app-test", "running"),
                 fixture_job("goldens:generate", "manual", True)],
        "is_tip": True,
        "want_grade": EXIT_HEALTHY,
        "want_verdict": "in_flight",
        "want_optional_manual": ["goldens:generate"],
        "want_note": "optional manual: goldens:generate",
    },
    {
        "name": "running pipeline with an already-failed required job is red, not healthy",
        "pipeline": {
            "id": 1807, "sha": "a" * 40, "status": "running",
            "created_at": "2026-12-26T01:30:00.000Z", "queued_duration": 3,
        },
        "jobs": [fixture_job(TRIPWIRE, "created", True),
                 fixture_job("app-test", "failed")],
        "is_tip": True,
        "want_grade": EXIT_TIP,
        "want_verdict": "red",
        "want_required_failed": ["app-test"],
        "want_note": "required failed/canceled: app-test",
    },
    {
        "name": "finished at the tip with jobs but no tripwire ever created: main "
                "carries no verdict, same grade as an empty tip",
        "pipeline": {
            "id": 1801, "sha": "4" * 40, "status": "failed",
            "created_at": "2026-12-26T02:00:00.000Z", "queued_duration": 1,
        },
        "jobs": [fixture_job("app-test", "success")],
        "is_tip": True,
        "want_grade": EXIT_TIP,
        "want_verdict": "unusable",
    },
    {
        "name": "finished below the tip with jobs but no tripwire: report it, do not "
                "call it a headline",
        "pipeline": {
            "id": 1802, "sha": "5" * 40, "status": "canceled",
            "created_at": "2026-12-26T03:00:00.000Z", "queued_duration": 1,
        },
        "jobs": [fixture_job("app-test", "canceled")],
        "is_tip": False,
        "want_grade": EXIT_SUPERSEDED,
        "want_verdict": "unusable",
        "want_required_failed": ["app-test"],
    },
    {
        "name": "status is not evidence: an empty pipeline grades the same whatever "
                "it claims to have been",
        "pipeline": {
            "id": 1803, "sha": "6" * 40, "status": "canceled",
            "created_at": "2026-12-26T04:00:00.000Z", "queued_duration": 1,
        },
        "jobs": [],
        "is_tip": False,
        "want_grade": EXIT_SUPERSEDED,
        "want_verdict": "unusable",
    },
    {
        "name": "skipped pipeline is final, not silently in flight",
        "pipeline": {
            "id": 1810, "sha": "d" * 40, "status": "skipped",
            "created_at": "2026-12-26T04:30:00.000Z", "queued_duration": 1,
        },
        "jobs": [fixture_job("app-test", "success")],
        "is_tip": True,
        "want_grade": EXIT_TIP,
        "want_verdict": "unusable",
        "want_note": "final pipeline with jobs but pipeline-tripwire was never created",
    },
    {
        "name": "manual pipeline with a failed required job is red, not green",
        "pipeline": {
            "id": 1804, "sha": "7" * 40, "status": "manual",
            "created_at": "2026-12-26T05:00:00.000Z", "queued_duration": 1,
        },
        "jobs": [fixture_job(TRIPWIRE, "success", True),
                 fixture_job("app-test", "failed"),
                 fixture_job("goldens:generate", "manual", True)],
        "is_tip": True,
        "want_grade": EXIT_TIP,
        "want_verdict": "red",
        "want_required_failed": ["app-test"],
        "want_optional_manual": ["goldens:generate"],
    },
    {
        "name": "manual pipeline with required manual and created jobs is not verified",
        "pipeline": {
            "id": 1805, "sha": "8" * 40, "status": "manual",
            "created_at": "2026-12-26T06:00:00.000Z", "queued_duration": 1,
        },
        "jobs": [fixture_job(TRIPWIRE, "success", True),
                 fixture_job("app-test", "success"),
                 fixture_job("package-apk-free", "manual"),
                 fixture_job("kit-release", "created"),
                 fixture_job("goldens:generate", "manual", True)],
        "is_tip": False,
        "want_grade": EXIT_SUPERSEDED,
        "want_verdict": "manual",
        "want_required_incomplete": ["package-apk-free", "kit-release"],
        "want_optional_manual": ["goldens:generate"],
    },
    {
        "name": "missing allow_failure is required in both classifications",
        "pipeline": {
            "id": 1811, "sha": "e" * 40, "status": "manual",
            "created_at": "2026-12-26T06:30:00.000Z", "queued_duration": 1,
        },
        "jobs": [fixture_job(TRIPWIRE, "success", True),
                 {"name": "app-test", "status": "manual"}],
        "is_tip": True,
        "want_grade": EXIT_TIP,
        "want_verdict": "manual",
        "want_required_incomplete": ["app-test"],
        "want_optional_manual": [],
        "want_note": "required not successful: app-test",
    },
    {
        "name": "optional manual jobs do not turn a green required-job verdict red",
        "pipeline": {
            "id": 1806, "sha": "9" * 40, "status": "manual",
            "created_at": "2026-12-26T07:00:00.000Z", "queued_duration": 1,
        },
        "jobs": [fixture_job(TRIPWIRE, "success", True),
                 fixture_job("app-test", "success"),
                 fixture_job("goldens:generate", "manual", True)],
        "is_tip": True,
        "want_grade": EXIT_HEALTHY,
        "want_verdict": "green",
        "want_optional_manual": ["goldens:generate"],
    },
]


def die(message: str) -> None:
    """End the run with exit 3 and a sentence about what could not be read.

    `SystemExit` with a string would exit 1, which in this probe's vocabulary means "a
    finding below the tip" — a broken probe must never be readable as a finding, let
    alone as the mildest one.
    """
    print(message, file=sys.stderr)
    raise SystemExit(EXIT_PROBE)


def api(path: str) -> object:
    """One authenticated GET, or a clean exit 3 explaining itself.

    The token is read from the environment and never printed: `HTTPError` carries the
    request URL and this probe puts the token nowhere in the URL, so an exception text
    is safe to show. Anything that is not a JSON body — a proxy page, a 200 with an
    empty body, a 404 for a branch that does not exist — ends the run with a message
    about what could not be read, because a probe that cannot read is not a healthy
    pipeline and must never exit 0.
    """
    token = os.environ.get("GITLAB_TOKEN")
    if not token:
        die("GITLAB_TOKEN is not set; this probe reads the API and does not cache "
            "credentials.")
    req = urllib.request.Request(
        f"{BASE}/api/v4/projects/{PROJECT}{path}",
        headers={"PRIVATE-TOKEN": token},
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:  # noqa: S310 - fixed host
            raw = resp.read()
    except urllib.error.HTTPError as exc:
        die(f"GET {path} -> HTTP {exc.code}")
    except (urllib.error.URLError, TimeoutError) as exc:
        die(f"GET {path} -> no response ({exc.reason})")
    try:
        return json.loads(raw)
    except (json.JSONDecodeError, UnicodeDecodeError) as exc:
        die(f"GET {path} -> body is not JSON ({type(exc).__name__}, "
            f"{len(raw)} bytes)")


def require(value: object, what: str) -> object:
    """Guard the shapes this probe cannot read past. A null or empty payload is an
    unread result, not an empty set of pipelines."""
    if value is None or (isinstance(value, (list, dict)) and not value):
        die(f"{what} came back empty; refusing to report healthy on data that "
            "could not be read")
    return value


def parse_ts(value: str | None) -> datetime | None:
    """Parse a GitLab timestamp. A value without an offset is read as UTC, not as the
    host's zone: this probe compares timestamps from one API and mixing a naive one into
    a subtraction against an aware one raises rather than measures."""
    if not value:
        return None
    text = value.replace("Z", "+00:00")
    try:
        parsed = datetime.fromisoformat(text)
    except ValueError:
        return None
    return parsed.replace(tzinfo=timezone.utc) if parsed.tzinfo is None else parsed


def _last_start(pipeline: dict, jobs: list[dict]) -> int | None:
    """Seconds from the pipeline row's creation to the last job that started, rounded.

    This includes legitimate waiting on earlier stages, so it is not a queue figure; it
    is the one that says "the burst was still starting jobs half an hour later".
    """
    created = parse_ts(pipeline.get("created_at"))
    starts = [parse_ts(j["started_at"]) for j in jobs if j.get("started_at")]
    starts = [s for s in starts if s is not None]
    if not created or not starts:
        return None
    return round((max(starts) - created).total_seconds())


def grade(pipeline: dict, jobs: list[dict], is_tip: bool) -> dict:
    """Classify one pipeline without turning an in-flight or manual state into green.

    The grade is about *position*: a pipeline without a verified green verdict is a
    headline at the tip of main and a footnote below it. Queue numbers come from the
    platform's own fields, not from arithmetic across projections. `queued_duration`
    exists on the pipeline and on every job and measures different waits: on pipeline
    1740 (measured 2026-12-25) the pipeline's is **2 s** while the longest job queue
    inside it is **629 s**. The third figure, creation to last job starting, includes
    legitimate waiting on earlier stages and is labelled as such.
    """
    names = [j.get("name") for j in jobs]
    job_q = [j["queued_duration"] for j in jobs if j.get("queued_duration") is not None]
    status = pipeline.get("status")
    final = status in FINAL_STATES
    empty = not jobs
    missing_tripwire = bool(jobs) and final and TRIPWIRE not in names

    # Missing allow_failure is conservatively treated as required. Optional manual
    # jobs are reported separately and never counted as completed required jobs.
    required = [j for j in jobs if not j.get("allow_failure", False)]
    required_failed = [j.get("name") for j in required
                       if j.get("status") in FAILED_STATES]
    required_incomplete = [j.get("name") for j in required
                           if j.get("status") not in COMPLETE_STATES
                           and j.get("status") not in FAILED_STATES]
    optional_manual = [j.get("name") for j in jobs
                       if j.get("allow_failure", False) and j.get("status") == "manual"]

    # Empty pipelines are findings only once final. A created/pending/running pipeline
    # may simply not have materialized its jobs yet; that is not a failed verdict.
    if (final and empty) or missing_tripwire:
        verdict = "unusable"
    elif required_failed:
        verdict = "red"
    elif final and required_incomplete:
        verdict = "manual"
    elif final:
        verdict = "green"
    else:
        verdict = "in_flight"
    has_finding = verdict in {"unusable", "red", "manual"}

    out = {
        "id": pipeline["id"],
        "sha": pipeline.get("sha", "")[:9],
        "status": status,
        "terminal": status in TERMINAL,
        "final": final,
        "verdict": verdict,
        "jobs": len(jobs),
        "required_jobs": len(required),
        "required_failed": required_failed,
        "required_incomplete": required_incomplete,
        "optional_manual": optional_manual,
        "tripwire": TRIPWIRE in names,
        "at_tip": is_tip,
        "pipeline_queue_s": pipeline.get("queued_duration"),
        "max_job_queue_s": round(max(job_q)) if job_q else None,
        "last_job_start_s": _last_start(pipeline, jobs),
        "grade": ((EXIT_TIP if is_tip else EXIT_SUPERSEDED) if has_finding
                  else EXIT_HEALTHY),
    }
    notes = []
    if final and empty:
        notes.append("no jobs were ever created")
    if missing_tripwire:
        notes.append("final pipeline with jobs but pipeline-tripwire was never created")
    if required_failed:
        notes.append("required failed/canceled: " + ", ".join(required_failed))
    if final and required_incomplete:
        notes.append("required not successful: " + ", ".join(required_incomplete))
    if optional_manual:
        notes.append("optional manual: " + ", ".join(optional_manual))
    out["note"] = "; ".join(notes)
    return out


def inspect(limit: int) -> tuple[list[dict], str, bool]:
    """Read the newest `limit` pipelines on `main`.

    The list projection is deliberately thin: measured 2026-12-25, `/pipelines?ref=main`
    returns only created_at/id/iid/name/project_id/ref/sha/source/status/updated_at/user/
    web_url — no `started_at`, no `queued_duration`, no `duration`. Grading needs none of
    those; printing them does, so each pipeline gets one detail GET. A probe that read
    the thin projection and stayed silent would print "never started" for a pipeline that
    ran 638 seconds.

    Returns the rows, the tip sha, and whether the tip appeared among the inspected
    pipelines. Only the newest pipeline for the tip SHA is its headline; older pipelines
    for that same SHA remain below-tip evidence. That last flag is a finding by itself:
    if `main`'s current commit has no pipeline inside the window, the operator must not
    read "nothing flagged" as healthy.
    """
    branch = require(api("/repository/branches/main"), "branch main")
    tip_sha = branch["commit"]["id"]
    listed = require(api(f"/pipelines?ref=main&per_page={PER_PAGE}"),
                     "the main pipeline list")
    selected = sorted(listed, key=lambda p: p["id"], reverse=True)[:limit]
    tip_entry = next((p for p in selected if p.get("sha") == tip_sha), None)
    tip_pipeline_id = tip_entry["id"] if tip_entry else None
    rows = []
    for entry in selected:
        full = require(api(f"/pipelines/{entry['id']}"), f"pipeline {entry['id']}")
        jobs = api(f"/pipelines/{entry['id']}/jobs?per_page={PER_PAGE}") or []
        is_tip = full.get("sha") == tip_sha and full["id"] == tip_pipeline_id
        rows.append(grade(full, jobs, is_tip=is_tip))
    rows.sort(key=lambda r: r["id"], reverse=True)
    return rows, tip_sha, tip_pipeline_id is not None


def check_duplicate_tip() -> bool:
    """Stub the API and verify that only the newest same-SHA pipeline is at the tip."""
    tip_sha = "t" * 40
    old_sha = "o" * 40
    # Deliberately unsorted: inspect must choose by pipeline id, not response order.
    listed = [{"id": 20, "sha": tip_sha}, {"id": 30, "sha": tip_sha},
              {"id": 10, "sha": old_sha}]
    responses = {
        "/repository/branches/main": {"commit": {"id": tip_sha}},
        f"/pipelines?ref=main&per_page={PER_PAGE}": listed,
    }
    for pipeline_id, sha in ((10, old_sha), (20, tip_sha), (30, tip_sha)):
        responses[f"/pipelines/{pipeline_id}"] = {
            "id": pipeline_id, "sha": sha, "status": "success",
        }
        responses[f"/pipelines/{pipeline_id}/jobs?per_page={PER_PAGE}"] = [
            fixture_job(TRIPWIRE, "success", True),
        ]

    def fake_api(path: str) -> object:
        return responses[path]

    global api
    original_api = api
    api = fake_api
    try:
        rows, got_tip, tip_seen = inspect(3)
    except (KeyError, TypeError) as exc:
        print(f"FAIL  duplicate-tip inspect raised {exc!r}")
        return False
    finally:
        api = original_api

    ok = (got_tip == tip_sha and tip_seen
          and [r["id"] for r in rows] == [30, 20, 10]
          and [r["at_tip"] for r in rows] == [True, False, False])
    print(f"{'ok  ' if ok else 'FAIL'}  duplicate-tip inspect selects only the newest tip")
    if not ok:
        print(f"        rows={[(r['id'], r['at_tip']) for r in rows]}, "
              f"tip={got_tip}, seen={tip_seen}")
    return ok


def self_test() -> int:
    failures = 0
    for case in FIXTURES:
        got = grade(case["pipeline"], case["jobs"], case["is_tip"])
        ok = got["grade"] == case["want_grade"]
        if not ok:
            print(f"FAIL  {case['name']}: grade={got['grade']}, "
                  f"want {case['want_grade']}")
        for key, want in (case.get("want_queue") or {}).items():
            if got[key] != want:
                ok = False
                print(f"FAIL  {case['name']}: {key}={got[key]}, want {want}")
        for key in ("verdict", "required_failed", "required_incomplete",
                    "optional_manual", "note"):
            want_key = "want_" + key
            if want_key in case and got[key] != case[want_key]:
                ok = False
                print(f"FAIL  {case['name']}: {key}={got[key]}, want {case[want_key]}")
        failures += 0 if ok else 1
        print(f"{'ok  ' if ok else 'FAIL'}  {case['name']}\n"
              f"        grade {got['grade']} (want {case['want_grade']}), "
              f"verdict={got['verdict']}, jobs={got['jobs']}, "
              f"tripwire={got['tripwire']}, at_tip={got['at_tip']}, "
              f"required_failed={got['required_failed']}, "
              f"required_incomplete={got['required_incomplete']}, "
              f"optional_manual={got['optional_manual']}, "
              f"pipe_q={got['pipeline_queue_s']}s, jobs_q_max={got['max_job_queue_s']}s, "
              f"last_start={got['last_job_start_s']}s")
    failures += 0 if check_duplicate_tip() else 1
    print(f"{len(FIXTURES) + 1} checks, {failures} failing")
    return EXIT_PROBE if failures else EXIT_HEALTHY


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--limit", type=int, default=10, help="newest main pipelines to read")
    ap.add_argument("--json", action="store_true", help="machine-readable output")
    ap.add_argument("--self-test", action="store_true", help="run offline, no network")
    args = ap.parse_args()

    if args.self_test:
        return self_test()
    if args.limit < 1 or args.limit > PER_PAGE:
        die(f"--limit must be 1..{PER_PAGE} (one page is the cap)")

    rows, tip_sha, tip_seen = inspect(args.limit)
    worst = max((r["grade"] for r in rows), default=EXIT_HEALTHY)
    if not tip_seen:
        worst = max(worst, EXIT_SUPERSEDED)
    tip_rows = [r for r in rows if r["at_tip"]]
    tip_verdict = tip_rows[0]["verdict"] if tip_rows else None
    tip_missing_only = not tip_seen and all(
        r["grade"] == EXIT_HEALTHY for r in rows)

    if args.json:
        print(json.dumps({"worst_grade": worst, "tip_sha": tip_sha,
                          "tip_pipeline_seen": tip_seen, "tip_verdict": tip_verdict,
                          "tip_missing": not tip_seen,
                          "tip_missing_only": tip_missing_only,
                          "pipelines": rows}))
        return worst

    print(f"{len(rows)} newest pipelines on main, tip {tip_sha[:9]} "
          f"(jobs via per_page={PER_PAGE}, report-only, no remediation attempted):")
    for r in rows:
        mark = {EXIT_HEALTHY: "   ", EXIT_SUPERSEDED: " ! ", EXIT_TIP: " !! "}[r["grade"]]
        tip = " TIP" if r["at_tip"] else ""
        pq = "-" if r["pipeline_queue_s"] is None else f"{r['pipeline_queue_s']}s"
        jq = "-" if r["max_job_queue_s"] is None else f"{r['max_job_queue_s']}s"
        ls = "-" if r["last_job_start_s"] is None else f"{r['last_job_start_s']}s"
        print(f"{mark}pipeline {r['id']} {r['sha']}{tip} {r['status']:<10} "
              f"verdict={r['verdict']:<10} jobs={r['jobs']:<3} "
              f"required={r['required_jobs']:<3} "
              f"tripwire={'yes' if r['tripwire'] else 'no ':<3} "
              f"pipe_queue={pq} job_queue_max={jq} last_job_start={ls}"
              + (f"  [{r['note']}]" if r.get("note") else ""))
    if not tip_seen:
        print(f"WARN main's tip {tip_sha[:9]} has no pipeline in the inspected window; "
              f"a clean list above is not a verdict on main")
    if tip_missing_only:
        print("FINDING (report-only): MAIN TIP HAS NO PIPELINE IN THE INSPECTED WINDOW — "
              "no verified green verdict. File on #85; a later commit carries the verdict.")
    elif worst == EXIT_HEALTHY:
        print("no finding: no required job has failed, and every inspected final "
              "pipeline is green")
    elif worst == EXIT_SUPERSEDED:
        print("FINDING (report-only): an unusable or not-green pipeline below the tip "
              "of main. File it on #85; do not re-run it and do not delete it.")
    else:
        print("FINDING (report-only): MAIN HAS NO VERIFIED GREEN VERDICT — the tip of "
              f"main carries {tip_verdict or 'no usable pipeline'}. File on #85 and say "
              "so plainly.")
    return worst


if __name__ == "__main__":
    sys.exit(main())
