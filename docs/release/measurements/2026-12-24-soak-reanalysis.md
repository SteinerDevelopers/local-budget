# Soak re-analysis — 2026-12-24 (offline, #55 option B)

Owner option for #55 was **re-analyze the data already on disk** rather than
spend new bench time: both bench devices are unreachable today (`adb devices` →
no entries, 2026-12-24) and nothing here pretends otherwise. No device was
touched for this document.

**Why it was needed.** The jank figures carried in the #55 note — "VERGE FLING
over16_7 ~5.5% (p99 37 ms) vs SHEET ~64% (p99 86 ms, max 116 ms)" — were
hand-typed from the `jank` string of one soak row. No committed instrument could
reproduce them, so under Law 3 they were not a measurement anyone could re-check.
`tools/jank/soak_summary.py` is that instrument; the numbers below are its output,
not a restatement of the note.

## Regenerate

```
python3 tools/jank/soak_summary.py                       # corpora under /workspace/Workspace/soak
python3 tools/jank/soak_summary.py --series verge SHEET  # per-cycle values, run by run
python3 tools/jank/soak_summary.py --env d-2026-11-13    # env-sampler join (finding 6)
```

`python3` means 3.8+, stdlib only; on the bench host that is
`/workspace/Workspace/tools/python/bin/python3.12` unless `env.sh` is sourced — a
reviewer on a box without a bare `python3` gets *command not found*, not a wrong
number. The corpora live outside the repo (bench captures with APKs in them, not
source) **on the bench host**; off that host, point `--root` at a copy or the tool
correctly says it has no data. A missing root exits 2 saying *coverage gap, not a
zero*, and `--series <dev> <KIND>` with a name that matches nothing exits 2 saying
so — an empty series is the shape of a typo, and it must not read as "clean".

## Output (2026-12-24, corpora as on disk)

```
corpora root: /workspace/Workspace/soak
corpus           dev      gesture rows  over16_7 mean/min/max  pooled  p99 med  p99 max
---------------------------------------------------------------------------------------
2026-11-11       tablet   FLING    35          4.1/ 0.3/ 6.1    4.2%     25ms     31ms
2026-11-11       tablet   SHEET    35         17.2/15.0/21.4   17.2%     32ms     52ms
2026-11-11       verge    FLING    34         12.5/ 0.3/28.2   12.5%   38.0ms     63ms
2026-11-11       verge    SHEET    34         68.6/59.8/74.3   68.6%  103.0ms    139ms
a2-2026-11-12    tablet   FLING    10          4.3/ 3.7/ 4.9    4.3%   22.5ms     29ms
a2-2026-11-12    tablet   SHEET    10         16.3/14.3/18.8   16.3%   30.0ms     36ms
a2-2026-11-12    verge    FLING    10         15.3/ 6.7/23.1   15.3%   38.0ms     44ms
a2-2026-11-12    verge    SHEET    10         69.0/67.0/73.5   69.0%  108.0ms    126ms
b-2026-11-13     tablet   FLING     6          4.4/ 3.7/ 5.2    4.4%   24.0ms     31ms
b-2026-11-13     tablet   SHEET     6         16.5/15.2/17.9   16.5%   31.0ms     32ms
b-2026-11-13     verge    FLING     6          5.8/ 4.0/ 7.6    5.8%   35.5ms     39ms
b-2026-11-13     verge    SHEET     6         61.5/57.1/71.4   61.5%   91.5ms     99ms
c-2026-11-13     tablet   FLING     6          4.0/ 3.7/ 4.6    4.0%   26.5ms     28ms
c-2026-11-13     tablet   SHEET     6         16.3/14.3/17.7   16.3%   33.0ms     37ms
c-2026-11-13     verge    FLING     6         11.2/ 7.2/14.4   11.2%   47.0ms     53ms
c-2026-11-13     verge    SHEET     6         63.7/59.3/70.5   63.7%   93.5ms    116ms
d-2026-11-13     tablet   FLING     5          2.1/ 0.0/ 4.7    2.2%     18ms     27ms
d-2026-11-13     tablet   SAVE     40      n/a (no over16_7)       -   28.0ms     47ms
d-2026-11-13     tablet   SHEET     5         16.1/15.2/17.9   16.1%     31ms     38ms
d-2026-11-13     verge    FLING     5         26.5/13.5/36.2   26.8%     32ms     56ms
d-2026-11-13     verge    SAVE     40      n/a (no over16_7)       -   97.0ms    210ms
d-2026-11-13     verge    SHEET     5         76.6/70.5/85.0   76.6%    131ms    145ms
rc-2026-11-12    tablet   FLING    25          4.3/ 3.4/ 6.1    4.3%     22ms     32ms
rc-2026-11-12    tablet   SHEET    25         16.9/14.3/20.5   16.9%     31ms     35ms
rc-2026-11-12    verge    FLING    25         15.2/ 4.9/33.4   15.0%     38ms     58ms
rc-2026-11-12    verge    SHEET    25         69.7/63.7/75.9   69.7%    105ms    142ms

coverage (a row without a jank field is a harness event — serial rotation, device-down, relaunch — not a measurement):
  2026-11-11       lines=92   scored=69   unparsable_json=0  2026-11-11T08:00:17Z → 2026-11-12T07:27:05Z
  a2-2026-11-12    lines=20   scored=20   unparsable_json=0  2026-11-12T21:33:15Z → 2026-11-13T03:16:44Z
  b-2026-11-13     lines=12   scored=12   unparsable_json=0  2026-11-13T03:57:08Z → 2026-11-13T06:57:03Z
  c-2026-11-13     lines=12   scored=12   unparsable_json=0  2026-11-13T07:30:16Z → 2026-11-13T10:33:15Z
  d-2026-11-13     lines=10   scored=10   unparsable_json=0  2026-11-13T11:28:41Z → 2026-11-13T14:04:53Z
  rc-2026-11-12    lines=52   scored=50   unparsable_json=0  2026-11-12T08:19:30Z → 2026-11-12T20:55:46Z
  SKIPPED 2026-11-11/soak-smoke.jsonl: lines=6 unparsable_json=3 — not parsed
```

`rows` counts scored segments, not lines: `2026-11-11` has 92 lines of which 23
carry no `jank`, and they are worth naming rather than filing under "device-down"
— `serial-rotated` ×9, `device-down` ×6, `draft-phase1-no-marker` ×2,
`relaunch` ×1, a power-outage note (cycles 13:18–14:48 lost, harness and strata
both down), `transport-usb-cutover`, `usb-drive-abandoned`,
`fixed-port-5555-live`, and one row with no `event` field. A quarter of the lines
in the longest run are the harness writing about itself; they are excluded from
every statistic above, which is the correct treatment but not a reason to describe
the run as 92 clean cycles. (Separately: one *scored* row, `2026-11-11T18:07:06Z`,
has no `battery` value — hence 23 no-jank rows but 24 rows with no battery.)
`soak-smoke.jsonl` is 6 lines with 3 unparseable and is **not** read — it is a
harness smoke file, and counting it would pad n with junk.

Two parser behaviours are load-bearing and were put in after a reviewer fed the
first version shaped inputs: gesture fields are matched **by name, not by
position** (a capture with `p99=` before `frames=` used to yield no gesture at
all, and a real `rc-2026-11-12` row packs two gestures into one `~`-chunk behind
the `I/flutter (pid):` log prefix), and a row that carries a `jank` string from
which nothing was parsed is counted in the coverage block as
`jank_rows_parsed_blind`. Both exist for the same reason: the failure mode of a
summarizer is not an exception, it is a **quiet empty cell**, and a quiet empty
cell in a jank table reads as "no jank". On today's corpora that counter is 0.

## What the corpora actually are (read this before pooling anything)

Each directory pins its own `KIT-IDENTITY.txt`. They are **not** six windows on
one build:

| corpus | kit subject (from KIT-IDENTITY.txt) | product? |
|---|---|---|
| `2026-11-11` | soak branch @ `9dff7659` (MR !25 head), profile | closest thing to a soak of a branch |
| `rc-2026-11-12` | **`main` @ `ec741258`** (== !35 merge), profile | yes — the RC |
| `a2-2026-11-12` | `fix/sheet-jank-blur` @ `b139873`; d1/d2 md5 `2aec0c13…` **md5-identical to the RC kit** | experiment |
| `b-2026-11-13` | A2 kit **+ watchMonth perf fix only** @ `ed0a53c` ("A/B purity") | experiment |
| `c-2026-11-13` | stacked bench build `bench/c-stack` (NEVER-PUSH), base `91ea203a` | no |
| `d-2026-11-13` | `bench/d-probe` = `main@1e8e6bff` + probe instruments (#60 attribution run) | no — instrumented |

So a single "pooled verge number across kits" would be meaningless, and this doc
does not print one. What survives pooling is *within-lineage* comparison, which is
below.

## Findings

1. **The November note reproduces exactly — as one cycle.** Row
   `2026-11-11T19:39:53Z`, verge: `JANK-SHEET frames=112 p99=86ms over16_7=72`
   (= 64.3%) and `JANK-FLING frames=345 p99=37ms over16_7=19` (= 5.5%), combined
   `max=116ms`. Every digit matches the note. What the note did not say is that
   it was a single cycle out of 34, and the corpus mean for that same device and
   gesture is **68.6%** (min 59.8 / max 74.3). Quoting one cycle as the device
   number understated the sheet problem by ~4 points and made it look like a
   point estimate rather than a distribution.

2. **Same lib code, two windows, 0.7 points apart.** `rc-2026-11-12` (main
   `ec741258`) gives verge SHEET **69.7%**; `a2-2026-11-12`'s d1/d2 APKs are
   md5-identical to the RC kit (`2aec0c13…` in both `KIT-IDENTITY.txt` files), and
   it gives **69.0%**. The instrument is repeatable; the sheet cost on verge is a
   property of that build, not of the night it ran. (`md5-identical`, not
   byte-compared — and only for d1/d2; the `kit-jank.apk` in those two corpora
   differs. The claim is as strong as the digest, no stronger.)

3. **The watchMonth fix moved it, and the gate was not met.** `b-2026-11-13` is
   the A2 kit plus the watchMonth change alone: verge SHEET **61.5%** vs the
   md5-identical-code baseline of 69.0–69.7 — about 8 points off, the largest
   single-kernel improvement in the data. `c-2026-11-13`'s `KIT-IDENTITY.txt`
   records the owner's gate for that series verbatim: *"Gate: verge <~50"*. **No
   corpus in this data reaches it.** Best observed on verge: 61.5% (b), 57.1% best
   single cycle (b). That is #60's territory (parked by owner word), so this doc
   states the distance to the gate and draws no conclusion from it.

4. **The tablet never moves — and "never moves" needs its unit.** The ranges below
   are **ranges of per-corpus means**; per-cycle values spread wider, so both are
   printed rather than one:

   | device | gesture | range of corpus means | range of individual cycles |
   |---|---|---|---|
   | verge | SHEET | 61.5 – 76.6 | 57.1 – 85.0 |
   | verge | FLING | 5.8 – 26.5 | 0.3 – 36.2 |
   | Tab A9+ | SHEET | **16.1 – 17.2** | 14.3 – 21.4 |
   | Tab A9+ | FLING | **2.1 – 4.4** | 0.0 – 6.1 |

   The worse device being worse is expected; what is worth noting is that the
   *spread* is device-specific too — a verge cycle can sit 10 points off its own
   corpus mean where the tablet's sit within ~2. Any future gate on verge needs a
   median over ≥10 cycles, because a single verge cycle can be 10 points off its
   own corpus mean.

5. **A gesture nobody had read: `JANK-SAVE`.** It exists only in `d-2026-11-13`
   (the attribution build) — 40 instances per device — and it has **no `over16_7`
   field**, so the first pass over this data (including the subagent draft that
   preceded this instrument) silently dropped it. Its p99: verge **median 97 ms,
   max 210 ms**; tablet **median 28 ms, max 47 ms**. The honest limit: `d` is an
   instrumented bench build with probe work in the save path, so 97 ms is not a
   product save latency and 210 ms is not a promise about one. What it does say is
   that the save path on verge was, in that build, in the same order of magnitude
   as the sheet — and that no non-instrumented corpus measures the save path at
   all. That is a hole in the harness, not a result.

6. **Correcting what I claimed before the instrument existed.** Earlier in this
   issue's work I reported the `d-2026-11-13` verge SHEET series
   (70.5 → 75.0 → 75.9 → 76.8 → **85.0 %**, denominator 113 on the last row, not
   112) as drift "verified row by row". The values are right — the tool prints them
   — but the *word* drift was too strong: n=5 in a single run, and the other runs
   do not trend that way (`b`: 71.4, 58.9, 57.1, 60.7, 63.4, 57.1 — falling then
   flat). So: a monotone 5-cycle rise in one run of an instrumented kit, not an
   established degradation.

   The candidate causes were checked against what the corpora actually log, and
   most are **untestable rather than excluded**:
   - *battery/thermal throttle* — battery is constant per device (verge 100 in
     every scored row; tablet 78–80), so it is not the variable that moved. The
      `d` run had an environment sampler alongside it (`env-sampler.sh`, 20 s
      cadence, 492 samples per device), and reading it correctly **contradicts
      what an earlier draft of this doc claimed here.** That draft said verge
      `cpu0` "stays at 2.015–2.20 GHz" and MemAvailable "~1.90–1.96 GB", and
      concluded *no downclock is visible*. Both ranges were wrong, and I cannot
      reconstruct the probe that produced them — which is the lesson: it was not
      a committed instrument, so nothing disagreed with me. `--env d-2026-11-13`
      now emits the real figures:

      ```
      tablet  192.168.1.123:5555  n=492 cpu0 0.576-1.805 GHz mem 1.03-1.36 GB temp C 37.0
      verge   192.168.1.226:5555  n=492 cpu0 1.085-2.200 GHz mem 1.76-2.15 GB temp NO thermal_zone0
      cycle0 11:32:02Z over16_7= 70.5% n=73  cpu0 mean=1.979 min=1.085 GHz mem mean=1.95 GB
      cycle1 12:10:35Z over16_7= 75.0% n=110 cpu0 mean=2.005 min=1.085 GHz mem mean=1.93 GB
      cycle2 12:49:02Z over16_7= 75.9% n=110 cpu0 mean=2.041 min=1.218 GHz mem mean=1.92 GB
      cycle3 13:26:35Z over16_7= 76.8% n=112 cpu0 mean=2.077 min=1.218 GHz mem mean=1.94 GB
      cycle4 14:04:53Z over16_7= 85.0% n=87  cpu0 mean=2.103 min=1.750 GHz mem mean=1.92 GB
      Pearson r(over16_7, cpu0 window mean) = +0.903 on 5 cycle windows
      ```

      (The sampler shells `cat` over four files, so a device with no
      `thermal_zone0` writes three values where the tablet writes four and every
      column after the gap shifts — reading that file with one positional schema
      is how a range like the one above gets invented. `read_env` keys on the
      column count. The block above is that instrument's output, condensed for
      width (headers and the corpus preamble dropped, nothing rounded): re-run
      `--env d-2026-11-13` and every digit reappears, along with the two
      correlations quoted below it.)

      The frequency is **not** pinned, and the direction kills the throttle story
      rather than supporting it: across the five windows the clock **rises** while
      jank rises (r = +0.903), and the *floor* rises with it (window-min
      1.085 → 1.750 GHz). A throttled device sags; this one stops idling — the
      signature of less idle time between gestures, not of a slower clock. That is
      a direction to test, not a mechanism: five windows is the sample, the unit is
      a window mean, and r(over16_7, cycle index) = +0.925 says time-in-run
      predicts as well as clock does. The same join on the tablet, which shows no
      drift, gives r = −0.430 against its own clock. MemAvailable is flat where it
      matters (1.92–1.95 GB across the windows, 1.76–2.15 GB run-wide), so memory
      pressure stays a weak candidate on verge. **Verge exposes no
      `thermal_zone0`: 0 of 492 verge samples carry a temperature**, while the
      tablet's sits at 37.0 °C flat across its 492. Verge temperature during the
      rise is therefore unknown — undisclosed by the device, not absent from the
      phenomenon.
   - *accumulated data* — the loop's draft drill SAVES each cycle (`soak_loop-d.sh`
     header: saving is what clears the draft), so the DB grows during a run and the
     sheet's cost is row-count-sensitive (that is what watchMonth was about). No
     corpus logs a row count, so this is open. The one field that would settle it
     is a transaction count per cycle in `soak.jsonl`; when the bench pair returns,
     that is the field to add, not another gesture.

## What this document is not

- Not a new measurement: no device time, no rebuild, same bytes that were on disk
  in November.
- Not a verdict on #60 (parked) or on any launch gate; it reports distance to the
  gate recorded in `KIT-IDENTITY.txt` and leaves the call to the owner.
- Not release-mode data: every kit in these corpora is `mode: profile`. The
  profile-vs-release gap is unmeasured here and is the largest untested assumption
  underneath every number above.
