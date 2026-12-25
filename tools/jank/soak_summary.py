#!/usr/bin/env python3
"""Offline re-derivation of the soak jank table — no device, no adb.

Issue #55's jank section rests on a November note ("VERGE FLING over16_7 ~5.5%
(p99 37ms) vs SHEET ~64% (p99 86ms, max 116ms)") that was hand-computed from the
`jank` string each soak row embeds. No committed instrument reproduced it, which
made the figure unfalsifiable: the numbers in this repo's own docs could be
re-typed by anyone and nothing would disagree. This is that instrument.

Source of the strings: `app/integration_test/jank_probe_test.dart` writes one
log line per gesture per cycle, and the soak harness captures them into the
`jank` field of each `soak.jsonl` row:

    JANK-SHEET frames=112 p90=58ms p99=86ms over16_7=72
    JANK-FLING frames=345 p90=15ms p99=37ms over16_7=19
    JANK-SAVE i=0 frames=14 p99=47ms max=47ms br99=45ms rr99=18ms
    JANK frames=457 p50=12ms p90=21ms p99=62ms max=116ms over16_7=91 (19.9%) ...

Note the shapes differ: `SAVE` carries an `i=` index and no `over16_7`, and only
the attribution kit (`d-2026-11-13`) emits it. The parser takes the gestures it
finds rather than the two it expects, which is how the save-gesture number got
missed the first time this data was read.

Fields are read independently rather than by position within a segment (the lane
that reviewed the first version of this file showed `p99=` before `frames=` parsed
to nothing, and a gesture name carrying a digit or a second dash vanished). Same
reason the coverage block counts `unparsed`: a reader must be told "this row had a
jank string and I got nothing out of it", because silence reads as "no problem".

Aggregation is stated, not implied: `mean/min/max` are over ROWS (each row is one
soak cycle, so a row with 300 frames and a row with 30 count equally — this is
what the November note did, so the note stays comparable), while `pooled` is
sum(over16_7)/sum(frames) over all frames. `p99` is the median of the per-row p99
figures, with the max shown next to it. Quote both when the two disagree.

Usage:
    python3 tools/jank/soak_summary.py                       # default root
    python3 tools/jank/soak_summary.py --root /path/to/soak
    python3 tools/jank/soak_summary.py --series verge SHEET  # per-cycle values
    python3 tools/jank/soak_summary.py --env d-2026-11-13    # env sampler, if any

Interpreter: python3 (3.8+; stdlib only). On the bench host that is
/workspace/Workspace/tools/python/bin/python3.12 unless `env.sh` is sourced.

The corpora live OUTSIDE the repo (`/workspace/Workspace/soak/…` by default):
they are bench captures keyed to kit shas, on one host, not source, and not in
git. Point --root at a copy elsewhere or the tool will correctly say it has no
data. A missing root is reported as a coverage gap, never as a zero.
"""

import argparse
import json
import os
import re
import statistics
import sys
from collections import defaultdict

# One segment of a `jank` string. Real captures carry the flutter log prefix
# (`I/flutter (20082): JANK-SHEET frames=…`) and, in `rc-2026-11-12`, two
# gestures can share one `~`-chunk — so the label is *searched* for, never
# anchored, and a gesture's field window ends at the next `JANK-` or log prefix
# so numbers cannot leak from one gesture into the next. The kind is everything
# up to the first whitespace or `=`, so `SAVE`, `SHEET` and a future `SAVE-2`
# all arrive as themselves instead of being truncated or dropped.
KIND = re.compile(r"JANK-(?P<kind>[^ =\s]+)")
# The roll-up line (`JANK frames=… over16_7=91 (19.9%)`) is a sum of the gestures
# above it; counting it as a gesture would double the frames. It has no dash, so
# KIND cannot match it — the constant is here to say why nothing skips it.
LOGPREFIX = re.compile(r"I/flutter \(\d+\):\s*")
FIELDS = {
    "frames": re.compile(r"\bframes=(\d+)"),
    "p99": re.compile(r"\bp99=(\d+)ms"),
    "over": re.compile(r"\bover16_7=(\d+)"),
}


def segments(jank):
    """Yield (kind, body) pairs, one per gesture label, windows non-overlapping."""
    for chunk in jank.split("~"):
        if not chunk.strip():
            continue
        hits = list(KIND.finditer(chunk))
        for i, m in enumerate(hits):
            start = m.end()
            stop = len(chunk)
            nxt = chunk.find("JANK-", start)
            if nxt != -1:
                stop = min(stop, nxt)
            pfx = LOGPREFIX.search(chunk, start)
            if pfx:
                stop = min(stop, pfx.start())
            yield m.group("kind"), chunk[start:stop]


def split_segments(jank):
    """Yield (kind, frames, p99, over16_7 or None) for each JANK-<gesture> segment.

    `frames`/`p99` may be None when a kit omits them; the caller decides what an
    incomplete segment is worth. Field order inside a segment does not matter.
    """
    for kind, body in segments(jank):
        body = LOGPREFIX.sub(" ", body)

        def num(key):
            hit = FIELDS[key].search(body)
            return int(hit.group(1)) if hit else None

        yield kind, num("frames"), num("p99"), num("over")


def raw_kinds(jank):
    """Gesture labels present in the text, whatever the parser made of them."""
    return {m.group("kind") for m in KIND.finditer(jank)}


def parse(path):
    """Return (rows, scored, unparsable, cells, window, blind) for one soak.jsonl.

    `window` is (first ts, last ts) over the rows that carry one. Rows are
    written in cycle order and `ts` is monotonic in every corpus checked, so
    the window is what licenses calling a series chronological — corpus *names*
    sort alphabetically, which is not the same thing (`rc-2026-11-12` sorts after
    `d-2026-11-13` but happened a day earlier).

    `blind` counts rows whose `jank` string yielded zero usable segments while the
    raw text clearly named gestures: the shape a parser bug leaves behind, so it
    is reported instead of quietly scored.
    """
    rows = scored = bad = blind = 0
    first_ts = last_ts = None
    cells = defaultdict(list)  # dev -> [(kind, frames, p99, over16_7 or None)]
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            rows += 1
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                bad += 1
                continue
            ts = rec.get("ts")
            if isinstance(ts, str) and ts:
                first_ts = ts if first_ts is None else min(first_ts, ts)
                last_ts = ts if last_ts is None else max(last_ts, ts)
            jank = rec.get("jank")
            if not jank:
                continue
            scored += 1
            dev = rec.get("dev", "?")
            got = 0
            for kind, frames, p99, over in split_segments(jank):
                if frames is None and p99 is None:
                    continue  # a label with no numbers is not a measurement
                cells[dev].append((kind, frames, p99, over))
                got += 1
            if got == 0 and raw_kinds(jank):
                blind += 1
    return rows, scored, bad, cells, (first_ts, last_ts), blind


def discover(root):
    """Return (corpora, skipped). Every `*.jsonl` under root is accounted for.

    Only `<dir>/soak.jsonl` is parsed. Anything else that looks like a capture
    (`soak-smoke.jsonl`, a stray `*.jsonl`) is reported as skipped with its line
    and JSON-error counts: a summary that silently reads 6 of 7 files and prints
    a confident table is how a coverage gap becomes a number.
    """
    out, skipped = [], []
    if not os.path.isdir(root):
        return out, skipped
    for name in sorted(os.listdir(root)):
        here = os.path.join(root, name)
        if not os.path.isdir(here):
            continue
        path = os.path.join(here, "soak.jsonl")
        if os.path.isfile(path):
            out.append((name, path))
        for other in sorted(os.listdir(here)):
            if other.endswith(".jsonl") and other != "soak.jsonl":
                p = os.path.join(here, other)
                n_rows = n_bad = 0
                with open(p, encoding="utf-8", errors="replace") as fh:
                    for line in fh:
                        if not line.strip():
                            continue
                        n_rows += 1
                        try:
                            json.loads(line)
                        except json.JSONDecodeError:
                            n_bad += 1
                skipped.append(f"{name}/{other}: lines={n_rows} "
                               f"unparsable_json={n_bad} — not parsed")
    return out, skipped


def read_env(path):
    """Parse an env-sampler capture into {dev-ish serial: [(ts, cpu0, cpu4,
    temp, memAvailable)]}.

    The sampler shells `cat` over four files and joins the result, so a device
    without `/sys/class/thermal/thermal_zone0/temp` writes THREE values where
    another writes four and every column after the gap shifts. Reading this file
    with one positional schema is how an earlier pass at this data reported a
    verge frequency range that verge never produced; the column count per line is
    therefore the discriminator, and the serial is kept as-is because the loop
    script (`soak_loop-d.sh`) is the only place that maps serials to device names.
    """
    per = defaultdict(list)
    dropped = 0
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            f = line.split()
            if len(f) < 3:
                continue  # sampler tick with nothing readable on either device
            vals = []
            for tok in f[2:]:
                try:
                    vals.append(int(tok))
                except ValueError:
                    vals.append(None)
            if len(vals) == 4:
                cpu0, cpu4, temp, mem = vals
            elif len(vals) == 3:
                cpu0, cpu4, mem = vals
                temp = None
            else:
                dropped += 1
                continue
            per[f[1]].append((f[0], cpu0, cpu4, temp, mem))
    return per, dropped


def pearson(xs, ys):
    n = len(xs)
    if n < 2:
        return None
    mx = sum(xs) / n
    my = sum(ys) / n
    cov = sum((x - mx) * (y - my) for x, y in zip(xs, ys))
    vx = sum((x - mx) ** 2 for x in xs) ** 0.5
    vy = sum((y - my) ** 2 for y in ys) ** 0.5
    return cov / (vx * vy) if vx and vy else None


def report_env(root, corpus, dev, kind, serial_map):
    d = os.path.join(root, corpus)
    path = os.path.join(d, "env-samples.log")
    if not os.path.isfile(path):
        print(f"NO env-samples.log in {d} — environment coverage for this corpus "
              "is zero, which is not the same as the environment being steady.")
        return 0
    per, dropped = read_env(path)
    print(f"env samples: {path}")
    for serial in sorted(per):
        rows = per[serial]
        name = serial_map.get(serial, "?")
        c0 = [r[1] for r in rows if r[1] is not None]
        c4 = [r[2] for r in rows if r[2] is not None]
        mem = [r[4] for r in rows if r[4] is not None]
        temps = sorted({r[3] for r in rows if r[3] is not None})
        print(f"  {name:<7} {serial:<22} n={len(rows):<4} "
              f"cpu0 {min(c0) / 1e6:.3f}-{max(c0) / 1e6:.3f} GHz  "
              f"cpu4 {min(c4) / 1e6:.3f}-{max(c4) / 1e6:.3f} GHz  "
              f"mem {min(mem) / 1e6:.2f}-{max(mem) / 1e6:.2f} GB  "
              f"temp {('C ' + ', '.join(f'{t / 1000:.1f}' for t in temps)) if temps else 'NO thermal_zone0 (undisclosed, not 0)'}")
    if dropped:
        print(f"  ({dropped} lines with an unexpected column count were dropped)")

    # Per-cycle windows: the unit of comparison is the cycle, because the jank
    # figure is per cycle and a whole-run mean hides a trend.
    rows_path = os.path.join(d, "soak.jsonl")
    cycles = []
    if os.path.isfile(rows_path):
        with open(rows_path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                try:
                    rec = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if rec.get("dev") != dev or not rec.get("jank"):
                    continue
                for k, frames, _p, over in split_segments(rec["jank"]):
                    if k == kind and frames and over is not None:
                        cycles.append((rec.get("ts"), frames, over))
    serial = next((s for s, n in serial_map.items()
                   if n == dev and s in per), None)
    if not cycles or serial is None:
        print(f"  (no per-cycle join for {dev}/{kind}: "
              f"{'no cycles parsed' if not cycles else 'serial absent from sampler'})")
        return 0
    print(f"\n  per-cycle windows for {dev}/{kind} (samples inside each "
          f"cycle's ts → next cycle's ts):")
    xs, ys, idx = [], [], []
    for i, (ts, frames, over) in enumerate(cycles):
        hi = cycles[i + 1][0] if i + 1 < len(cycles) else "zzz"
        win = [e for e in per[serial] if ts and ts <= e[0] < hi]
        pct = 100.0 * over / frames
        if not win:
            print(f"    cycle{i} {ts} over16_7={pct:5.1f}%  no samples in window")
            continue
        c0m = statistics.mean(e[1] for e in win if e[1] is not None)
        c0min = min(e[1] for e in win if e[1] is not None)
        mm = statistics.mean(e[4] for e in win if e[4] is not None)
        print(f"    cycle{i} {ts} over16_7={pct:5.1f}%  n={len(win):<4} "
              f"cpu0 mean={c0m / 1e6:.3f} min={c0min / 1e6:.3f} GHz  "
              f"mem mean={mm / 1e6:.2f} GB")
        xs.append(c0m / 1e6)
        ys.append(pct)
        idx.append(float(i))
    if len(ys) >= 2:
        print(f"  Pearson r(over16_7, cpu0 window mean) = "
              f"{pearson(xs, ys):+.3f} on {len(ys)} cycle windows; "
              f"r(over16_7, cycle index) = {pearson(idx, ys):+.3f}. "
              "Windows are the unit, n is small, and a correlation over five "
              "windows is a direction to test, not a mechanism.")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default="/workspace/Workspace/soak")
    ap.add_argument("--series", nargs=2, metavar=("DEV", "KIND"),
                    help="also print the per-cycle series for this dev and gesture")
    ap.add_argument("--env", metavar="CORPUS",
                    help="also report the env-sampler capture for one corpus")
    ap.add_argument("--env-dev", default="verge",
                    help="device name for --env joins (default: verge)")
    ap.add_argument("--env-kind", default="SHEET",
                    help="gesture for --env joins (default: SHEET)")
    args = ap.parse_args()

    corpora, skipped = discover(args.root)
    if not corpora:
        print(f"NO DATA under {args.root} — this is a coverage gap, not a zero.")
        return 2

    # The loop script is the only artifact that names which serial is which
    # device; hardcoded here rather than parsed because it is a bash array, and
    # the serial→name mapping is a bench fact, not a measurement.
    serial_map = {"192.168.1.123:5555": "tablet", "192.168.1.226:5555": "verge"}

    print(f"corpora root: {args.root}")
    header = (f"{'corpus':<16} {'dev':<8} {'gesture':<6} {'rows':>4} "
              f"{'over16_7 mean/min/max':>22} {'pooled':>7} "
              f"{'p99 med':>8} {'p99 max':>8}")
    print(header)
    print("-" * len(header))
    series_dump = []
    coverage = []
    for name, path in corpora:
        rows, scored, bad, cells, window, blind = parse(path)
        coverage.append((name, rows, scored, bad, blind, window))
        for dev in sorted(cells):
            per_kind = defaultdict(list)
            for kind, frames, p99, over in cells[dev]:
                per_kind[kind].append((frames, p99, over))
            for kind in sorted(per_kind):
                vals = per_kind[kind]
                pcts = [100.0 * o / f for f, _p, o in vals
                        if o is not None and f]
                p99s = [p99 for _f, p99, _o in vals if p99 is not None]
                of = sum(f for f, _p, o in vals if o is not None and f)
                oo = sum(o for f, _p, o in vals if o is not None and f)
                if pcts:
                    spread = (f"{statistics.mean(pcts):5.1f}/"
                              f"{min(pcts):4.1f}/{max(pcts):4.1f}")
                    pooled = f"{100.0 * oo / of:6.1f}%"
                elif any(o is not None for _f, _p, o in vals):
                    # over16_7 is there but frames=0: nothing to divide by.
                    spread, pooled = "  n/a (frames=0)", "     -"
                else:
                    spread, pooled = "  n/a (no over16_7)", "     -"
                p99_txt = (f"{statistics.median(p99s)}ms" if p99s else "-")
                max_txt = (f"{max(p99s)}ms" if p99s else "-")
                print(f"{name:<16} {dev:<8} {kind:<6} {len(vals):>4} "
                      f"{spread:>22} {pooled:>7} "
                      f"{p99_txt:>8} {max_txt:>8}")
                if args.series and dev == args.series[0] and kind == args.series[1]:
                    series_dump.append((window[0] or "zzz", name, vals))

    print("\ncoverage (a row without a jank field is a harness event — serial "
          "rotation, device-down, relaunch — not a measurement):")
    for name, rows, scored, bad, blind, window in coverage:
        w = f"{window[0]} → {window[1]}" if window[0] else "no ts field"
        extra = f"  jank_rows_parsed_blind={blind}" if blind else ""
        print(f"  {name:<16} lines={rows:<4} scored={scored:<4} "
              f"unparsable_json={bad}  {w}{extra}")
    for line in skipped:
        print(f"  SKIPPED {line}")

    rc = 0
    if args.series:
        print(f"\nper-cycle series for {args.series[0]} / {args.series[1]}, "
              "each row in file order (cycles), corpora ordered by first ts — "
              "alphabetical corpus names are NOT chronological:")
        if not series_dump:
            print(f"  NO MATCH for dev={args.series[0]} kind={args.series[1]}. "
                  "Empty here means the name was wrong or the kit never emitted "
                  "that gesture — it does not mean the device was clean.")
            rc = 2
        for _key, name, vals in sorted(series_dump):
            cells_txt = " ".join(
                f"{100.0 * o / f:.1f}%" if o is not None and f else "n/a"
                for f, _p, o in vals)
            print(f"  {name:<16} {cells_txt}")

    if args.env:
        print()
        report_env(args.root, args.env, args.env_dev, args.env_kind, serial_map)
    return rc


if __name__ == "__main__":
    sys.exit(main())
