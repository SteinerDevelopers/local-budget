#!/usr/bin/env python3
"""CI probe, report-only: which `main` pipelines have no jobs at all (#85).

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
#85's own rule, stated in its notes: a pipeline on a recorded commit is evidence even
when the evidence is "no jobs were ever created".

Every job count here is fetched with `per_page=100`. GitLab list endpoints default to 20
rows and this project runs 39-41 jobs per pipeline: a default-paginated count would
report 20 and the probe would call a healthy pipeline healthy for the wrong reason —
the trap the playbook records at `docs/gitlab-api.md`, and why the parameter is not
optional here.

Exit codes are the finding, not a block, and they mean exactly this:

    0  every inspected pipeline is usable, or is still in flight
    1  an unusable pipeline on a SUPERSEDED commit — file it on #85
    2  an unusable pipeline at the TIP of main — main has no verdict; say so plainly
    3  the probe could not read what it needed (never a silent 0)

"Unusable" is defined in `grade()`: no jobs at all, or — only once the pipeline has
reached a terminal state — jobs but no `pipeline-tripwire`. A nonzero exit from a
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
TERMINAL = frozenset({"success", "failed", "canceled"})

EXIT_HEALTHY, EXIT_SUPERSEDED, EXIT_TIP, EXIT_PROBE = 0, 1, 2, 3

# Synthetic cases for --self-test: the two live shapes from #85's ledger, the healthy
# one as measured, and the branch the first version of this file shipped untested —
# jobs present but no tripwire, in flight and finished, at the tip and below it. A
# probe that can only be tested during an outage is untested.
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
    },
    {
        "name": "healthy 1740 as measured (40 jobs, pipeline queued 2s, one job "
                "queued 629s, last job started 1908s after creation)",
        "pipeline": {
            "id": 1740, "sha": "a31a6234c" + "0" * 31, "status": "manual",
            "created_at": "2026-12-25T01:34:58.256Z",
            "started_at": "2026-12-25T01:35:00.267Z", "queued_duration": 2,
        },
        "jobs": [{"name": TRIPWIRE, "status": "success", "queued_duration": 2.1,
                  "started_at": "2026-12-25T01:35:00.267Z"},
                 {"name": "device-scan", "status": "success",
                  "queued_duration": 629.047695,
                  "started_at": "2026-12-25T02:06:46.256Z"}]
        + [{"name": f"job-{i}", "status": "created"} for i in range(38)],
        "is_tip": True,
        "want_grade": EXIT_HEALTHY,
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
        "jobs": [{"name": TRIPWIRE, "status": "success"}]
        + [{"name": f"job-{i}", "status": "success"} for i in range(19)],
        "is_tip": False,
        "want_grade": EXIT_HEALTHY,
    },
    {
        "name": "in flight at the tip, tripwire not started yet: NOT a finding",
        "pipeline": {
            "id": 1800, "sha": "3" * 40, "status": "running",
            "created_at": "2026-12-26T01:00:00.000Z", "queued_duration": 3,
        },
        "jobs": [{"name": "app-test", "status": "running"},
                 {"name": TRIPWIRE, "status": "created"}],
        "is_tip": True,
        "want_grade": EXIT_HEALTHY,
    },
    {
        "name": "finished at the tip with jobs but no tripwire ever created: main "
                "carries no verdict, same grade as an empty tip",
        "pipeline": {
            "id": 1801, "sha": "4" * 40, "status": "failed",
            "created_at": "2026-12-26T02:00:00.000Z", "queued_duration": 1,
        },
        "jobs": [{"name": "app-test", "status": "success"}],
        "is_tip": True,
        "want_grade": EXIT_TIP,
    },
    {
        "name": "finished below the tip with jobs but no tripwire: report it, do not "
                "call it a headline",
        "pipeline": {
            "id": 1802, "sha": "5" * 40, "status": "canceled",
            "created_at": "2026-12-26T03:00:00.000Z", "queued_duration": 1,
        },
        "jobs": [{"name": "app-test", "status": "canceled"}],
        "is_tip": False,
        "want_grade": EXIT_SUPERSEDED,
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
    """Classify one pipeline. The grade is about *position*: the same unusable pipeline
    is a headline at the tip of main and a footnote below it.

    Queue numbers come from the platform's own fields, not from arithmetic across
    projections. `queued_duration` exists on the pipeline and on every job and measures
    different waits: on pipeline 1740 (measured 2026-12-25) the pipeline's is **2 s**
    while the longest job queue inside it is **629 s**. Printing the first as "how long
    CI waited" would understate the load by ten minutes — which is how the 24m46s figure
    quoted on #85 note 2972 came to need correcting, since that number was derived from
    a `waiting_for_resource` transition rather than read from this field. All three
    numbers are printed apart and labelled; seconds are rounded.
    """
    names = [j.get("name") for j in jobs]
    job_q = [j["queued_duration"] for j in jobs if j.get("queued_duration") is not None]
    status = pipeline.get("status")
    empty = not jobs
    missing_tripwire = bool(jobs) and status in TERMINAL and TRIPWIRE not in names
    unusable = empty or missing_tripwire
    out = {
        "id": pipeline["id"],
        "sha": pipeline.get("sha", "")[:9],
        "status": status,
        "terminal": status in TERMINAL,
        "jobs": len(jobs),
        "tripwire": TRIPWIRE in names,
        "at_tip": is_tip,
        "pipeline_queue_s": pipeline.get("queued_duration"),
        "max_job_queue_s": round(max(job_q)) if job_q else None,
        "last_job_start_s": _last_start(pipeline, jobs),
        "grade": ((EXIT_TIP if is_tip else EXIT_SUPERSEDED) if unusable
                  else EXIT_HEALTHY),
    }
    if empty:
        out["note"] = "no jobs were ever created"
    elif missing_tripwire:
        out["note"] = "terminal with jobs but pipeline-tripwire was never created"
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
    pipelines. That last flag is a finding by itself: if `main`'s current commit has no
    pipeline inside the window, the operator must not read "nothing flagged" as healthy.
    """
    branch = require(api("/repository/branches/main"), "branch main")
    tip_sha = branch["commit"]["id"]
    listed = require(api(f"/pipelines?ref=main&per_page={PER_PAGE}"),
                     "the main pipeline list")
    rows = []
    for entry in sorted(listed, key=lambda p: p["id"], reverse=True)[:limit]:
        full = require(api(f"/pipelines/{entry['id']}"), f"pipeline {entry['id']}")
        jobs = api(f"/pipelines/{entry['id']}/jobs?per_page={PER_PAGE}") or []
        rows.append(grade(full, jobs, is_tip=full.get("sha") == tip_sha))
    rows.sort(key=lambda r: r["id"], reverse=True)
    return rows, tip_sha, any(r["at_tip"] for r in rows)


def self_test() -> int:
    failures = 0
    for case in FIXTURES:
        got = grade(case["pipeline"], case["jobs"], case["is_tip"])
        ok = got["grade"] == case["want_grade"]
        for key, want in (case.get("want_queue") or {}).items():
            if got[key] != want:
                ok = False
                print(f"FAIL  {case['name']}: {key}={got[key]}, want {want}")
        failures += 0 if ok else 1
        print(f"{'ok  ' if ok else 'FAIL'}  {case['name']}\n"
              f"        grade {got['grade']} (want {case['want_grade']}), "
              f"jobs={got['jobs']}, tripwire={got['tripwire']}, at_tip={got['at_tip']}, "
              f"pipe_q={got['pipeline_queue_s']}s, jobs_q_max={got['max_job_queue_s']}s, "
              f"last_start={got['last_job_start_s']}s")
    print(f"{len(FIXTURES)} checks, {failures} failing")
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

    if args.json:
        print(json.dumps({"worst_grade": worst, "tip_sha": tip_sha,
                          "tip_pipeline_seen": tip_seen, "pipelines": rows}))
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
              f"jobs={r['jobs']:<3} tripwire={'yes' if r['tripwire'] else 'no ':<3} "
              f"pipe_queue={pq} job_queue_max={jq} last_job_start={ls}"
              + (f"  [{r['note']}]" if r.get("note") else ""))
    if not tip_seen:
        print(f"WARN main's tip {tip_sha[:9]} has no pipeline in the inspected window; "
              f"a clean list above is not a verdict on main")
    if worst == EXIT_HEALTHY:
        print("no finding: every inspected terminal pipeline has jobs and a tripwire, "
              "or is still in flight")
    elif worst == EXIT_SUPERSEDED:
        print("FINDING (report-only): an unusable pipeline below the tip of main. File "
              "it on #85; do not re-run it and do not delete it.")
    else:
        print("FINDING (report-only): MAIN HAS NO VERDICT — the tip of main carries an "
              "unusable pipeline. File on #85 and say so plainly.")
    return worst


if __name__ == "__main__":
    sys.exit(main())
