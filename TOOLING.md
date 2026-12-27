# Tooling & environment notes

## AI dev sandbox (where most code is written today)

**Rule zero before anything below** (decision 15): every development cycle
starts by pulling and consulting the shared agent playbook — see
[AGENTS.md](AGENTS.md) at the repo root. It already knows most of what this
file knows, plus the platform scars this file doesn't.

Linux x86_64 container, no `/dev/kvm`, `/home/node` is read-only. Every shell is
fresh, so **source the env file first** in every command:

```bash
source /workspace/Workspace/tools/env.sh
# exports: FLUTTER + Dart SDK on PATH, JAVA_HOME (JDK 17),
#          PUB_CACHE=/workspace/Workspace/tools/pub-cache,
#          HOME=/workspace/Workspace/tools/home   (both redirects are mandatory:
#          flutter refuses to bootstrap when ~/.pub-cache or ~/.config are unwritable)
```

Toolchain: Flutter 3.47.9 stable / Dart 3.13.7 at `/workspace/Workspace/tools/flutter`.
Quality gate per package: `dart format . && dart analyze --fatal-infos && dart test`.

Sandbox gotchas learned:

- `RegExp()` is not a `const` factory — `static final List<RegExp>` only.
- Raw strings do **not** interpolate `$_identifier` in Dart 3.13 — verified; inline
  regex fragments instead of composing with `$var` inside `r'...'`.
- The new formatter re-wraps long single-line `if (x) return;` bodies and can drop
  intent — always run `dart analyze` *after* `dart format`.
- No `python3` in this image; **jq 1.7 is available** (`/usr/bin/jq`) — parse all
  `glab api` JSON with it, never `tr`/`grep`.

## Repo root: a pubspec, and nothing else that looks like source

The repo root is not a Dart package with code in it. It holds `pubspec.yaml`
(`steiner_budget_workspace`, no dependencies) because sonar's flutter plugin runs
`flutter analyze` from the project root and refuses to start without one;
`app/` and `packages/*` are the packages.

It used to hold `lib/` and `test/` as well — 79 and 53 tracked files — which are
what `sonarqube-check` copies out of `app/` inside the job (`rm -rf lib test`,
`cp -a app/lib lib`, `cp -a app/test test`, then `flutter pub get`). Someone
committed those staging copies, and a copy that is committed stops being a copy:
at `9ccc6b7` the mirror still contained
`lib/features/cloud/cloud_config.dart:121 → await _file.writeAsString(` (line
number as it stood at that commit — the file is gone), the truncating `save()`
that !156 had already replaced with write-and-rename in
`app/lib/features/cloud/cloud_config.dart`. Drift measured blob-by-blob against
`app/` at that commit: **7 of the 79 lib files and 6 of the 53 test files**
differed; every mirrored path had a counterpart under `app/`, so deleting the
mirror lost no test.

Nothing can compile the mirror — the root pubspec declares no dependencies, so
every `package:` import in it is unresolved — and nothing reads it:
`sonar.sources` enumerates `app/lib` plus the six package libs, never root `lib`,
and no import anywhere resolves to `steiner_budget_workspace`. The one root-cwd
`flutter analyze` in CI is inside `sonarqube-check` and analyzes a file the job
copied seconds earlier. The damage was one step short of the code: an agent or a
reviewer greps `features/cloud/cloud_config.dart`, gets two hits, and patches the
dead one.

Checked and recorded so nobody re-derives it: `fastlane/Fastfile`'s `test` lane
runs `sh("flutter test")` from the `fastlane/` directory (its sibling
`Dir.chdir("../packages/#{pkg}")` proves the cwd), where there is neither a
pubspec nor a `test/` — it exits 1 with `Test directory "test" not found.` That
lane never consumed the mirror either, and it does not run the suite today.

`repo-hygiene` (stage `test`, `needs: []`) is the guard: it fails if any file is
present under root `lib/` or `test/` — `find`, not `git ls-files`, because git
isn't in the alpine image and a hygiene gate that reddens on a lost network
judges the runner instead of the tree — and it fails if `app/lib` or root
`pubspec.yaml` is missing, so an unexpected checkout cannot pass it blind. The
pubspec half matters because sonar's flutter plugin needs a pubspec at the
project root; a cleanup that deletes the mirror and the pubspec together breaks
the analyzer in a way that reads like the code's fault.

## Drift / data package

Codegen: `dart run build_runner build --delete-conflicting-outputs` (generated
`database.g.dart` is committed — CI does not re-run codegen).
SQLite: runtimes ship `libsqlite3.so.0` but Dart's default loader wants the
`libsqlite3.so` symlink from the `-dev` package — tests override the loader
(`sqlite3/open.dart`), CI installs plain `libsqlite3-0`.

## GitLab CI (`SteinerRunner`)

One shared instance runner, tag `SteinerRunner`, Docker executor on a QEMU VM:
8 vCPU, 15 GiB RAM, ~62 GB disk, registry egress OK, **no `/dev/kvm` inside job
containers** (verified by probe pipeline #8, 2026-11-02 — re-run `runner-probe`
manually after any runner change). Emulator tiers need a `devices = ["/dev/kvm"]`
passthrough in `config.toml` first (feasibility §6.1).

CI hygiene: lint before pushing —
`glab api projects/10/ci/lint -X POST -f content="$(cat .gitlab-ci.yml)"`.
Multi-line job scripts must use block scalars (`- |`): an unquoted YAML scalar
containing `": "` silently corrupts job parsing.

CI images that work here: `dart:stable` and `alpine` (Docker Hub) +
`ghcr.io/cirruslabs/flutter:3.44.0` (**pinned at Flutter 3.44 / Dart 3.12 —
cirrus never published newer; the app SDK floor `>=3.12` is validated by it**).
`cirruslabs/flutter` on Docker Hub no longer exists. The flutter image is ~2.7 GB.
**Its effective `pull_policy` on `SteinerRunner` is `if-not-present`, not `always`.**
Measured 2026-12-16 on 21 of 21 flutter-image jobs across pipelines 1278–1286 — every one
of them tagged `[SteinerRunner]` (`app-test`, `tz-dst-probe`, `goldens`,
`goldens:generate`): each trace prints `Using effective pull policy of [if-not-present]`,
none prints a pull, and all 21 resolved the same host image id `sha256:46691e31…` — so
those jobs read the image straight from the host store and the renderer is byte-stable run
to run. **`SteinerRunner2` is outside that measurement**: it takes only `e2e-android`,
`runner-probe-r2` and `bake-e2e-image-r2` (`.gitlab-ci.yml:843`, `:1354`, `:1375`) and
pulls this image only when the e2e image is rebaked. This paragraph used to assert `always`
(~11 min re-pull per job) while `.gitlab-ci.yml:3` and `docs/feasibility.md:288` already
recorded `if-not-present`; the traces settle it for the runner that actually runs them. The
size above is what a revert to `always` would cost per job, which is why `runner-probe` /
`runner-probe-r2` (manual) is run after any runner change or restart — it is the instrument
that notices, not this sentence.

### Build inputs arrive through a Google-hosted Maven mirror (#95)

**What is configured.** `.gradle-mirror-init` in `.gitlab-ci.yml` writes
`$GRADLE_USER_HOME/init.d/kotlin-repos.gradle.kts` for `e2e-android` (`.gitlab-ci.yml:1402`)
and for every delivery job built from `.package-apk-template` (`:1584`; `publish-downloads`
inherits it through its `<<: *package-apk-base`). The injected script puts
`https://maven-central.storage-download.googleapis.com/maven2/` **first** — ahead of
`mavenCentral()` — in `pluginManagement.repositories`,
`dependencyResolutionManagement.repositories` and the root project's buildscript
repositories. Every request the mirror can serve therefore never reaches Central,
and a green Android build is evidence about the mirror. (`mavenCentral()` stays in
those lists, so an artifact the mirror does not carry does fall through — the mirror
is first, not exclusive.)
`app/android/settings.gradle.kts:19-22` records the same fact from the other side.

**Why it exists — measured 2026-12-23.** `repo.maven.apache.org` answered 404 with
`retry-after ~66500s` for every artifact probed, the whole `org/jetbrains/kotlin/`
line and `com/google/guava/` alike, while Google's mirror served the same bytes
(kotlin-gradle-plugin 2.2.21 POM 13,034 B; kotlin-stdlib 2.2.21 JAR 1,761,445 B). The
outage note is `.gitlab-ci.yml:1216-1224`. The same day the Gradle cache wipe was
narrowed to keep `wrapper/dists` and `modules-2` because "a cold cache only refills
through the GCS mirror" (`.gitlab-ci.yml:1346-1351`, `:1569-1572`) — so the outage
reached two places in CI, and both have to be retired together.

**Re-probe — measured 2026-12-25 on the build host.** `ci/maven-central-probe.sh` is
the instrument; the manual `maven-central-probe` job (`probe` stage) plays it on the
runner, which is where the answer belongs. Its product is one line, and this is the
line from the run that opened this section:

    MAVEN-PROBE host=3e1c9d10bb79 date=2026-12-25T00:11:46Z rounds=2 central_ok=8/8 central_wrong=0 mirror_ok=8/8 mirror_wrong=0 verdict=central-healthy

It fetches four pinned coordinates and compares **SHA-256 of the bodies**, not status
codes and not sizes. The pins were taken on 2026-12-25 from three independent hosts —
`repo.maven.apache.org`, `repo1.maven.org` and
`maven-central.storage-download.googleapis.com` — which agreed byte for byte on all
four (13,034 / 1,761,445 / 2,320 / 8,785 B). Comparing the two origins to each other
would not notice both serving the same wrong thing, and a size check would not notice
a same-length body swap; an HTML error page served with a 200 is a success to a probe
that stops at the status code. Rotating a pin requires re-measuring agreement across
at least two of those three hosts.

Verdicts, with what each one was demonstrated on (all five exit 0 — the probe reports,
it never gates): `central-healthy` (the run above, 8/8 matching the pins);
`central-partial` (3/4 served correct, one coordinate 404 — both sides, and central-only);
`central-unreachable` (origin does not resolve, and a curl that returns nothing at all);
`content-mismatch` (an HTML body served 200, and two origins serving different bytes);
`no-probes` (`ROUNDS=0`). `content-mismatch` outranks the reachability verdicts on
purpose: "Central is down" is a reason to keep the mirror, "both returned 200 and
neither matched the pin" is a reason to stop and read #95.

Central is answering again about 36 hours after the outage note (dated 2026-12-23 in
`.gitlab-ci.yml`, which is where that measurement lives — the 404s themselves were not
reproduced here and cannot be, now that the CDN is serving). That retires the emergency,
not the workaround: one healthy day is not a healed CDN, and the narrowed cache wipe
from that day is still in the config.

**The condition that removes it** — all four, in order:

1. `ci/maven-central-probe.sh` prints `verdict=central-healthy` on **seven consecutive
   daily runs** from a fleet build host. The other verdicts do not merely fail the day:
   `content-mismatch`, `central-partial`, `central-unreachable` and `no-probes` each
   **reset the count to zero**, because a run that produced no evidence is not a healthy
   day and the window is about unbroken service, not about sampling luck.
2. No Maven Central 404/5xx shows up in any `e2e-android` or delivery-job trace in
   that same window.
3. The removal is its own MR: drop the `maven { url = mirror }` entries from
   `.gradle-mirror-init`, undo the 2026-12-23 cache-wipe narrowing
   (`.gitlab-ci.yml:1346-1351`, `:1569-1572`), and correct the comment at
   `app/android/settings.gradle.kts:19-22` — it says the CI init script "prepends
   Google's GCS mirror to these very lists", which becomes false the moment the
   injection goes. The build is the check, not the probe — `e2e-android` has to be
   green in that MR before it merges.
4. The #95 thread carries the `MAVEN-PROBE` line of the run that triggered the change.

**Who re-probes, and when.** The agent on shift: before touching `.gradle-mirror-init`
for any reason, and once a day while the mirror stands, posting the `MAVEN-PROBE` line
to **#95** — that issue is both the thread and the counter. **Next due 2026-12-26.**
Nothing in the platform schedules it: creating a pipeline schedule is the owner's call.
Until one exists the cadence is a rule kept by whoever is on shift, which is precisely
the kind of promise that rots — hence a committed script and a one-click job rather
than a reminder. The line stamps `host=` and `date=` itself, so a counter built out of
posted lines can at least be audited afterwards for the two ways it could be faked: run
from the wrong machine, or back-dated.

**Supply-chain fact, written down rather than inferred.** Artifact trust for the
Android build currently runs through a Google Cloud Storage bucket mirroring the
Central tree, over HTTPS, with nothing pinned on our side: `dependencyLocking` /
`lockAll` over `app/android` return zero hits and no `gradle.lockfile` is committed
(measured 2026-12-25, `grep -rn` → 0, `git ls-files | grep -c gradle.lockfile` → 0).
Nothing else in this repo would notice the bucket and Central disagreeing about anything
a status code cannot see — which is why the probe checks the four coordinates against
pinned SHA-256 digests instead of only checking that both origins return 200. The probe
is a measurement of four files, not a policy: it does not verify the tree the build
actually resolves, and removing the mirror does not create pinning. Placing that trust
was a decision taken on 2026-12-23 to keep builds moving through a Central CDN failure.
It is not architecture, and the four conditions above are what end it.

## Flutter app scaffold (once `app/` exists)

`flutter create --org dev.steiner --project-name local_budget --platforms android,ios app`
Android build needs JDK 17 (`JAVA_HOME` above). No Android SDK in this sandbox yet —
APK builds run in CI or after `sdkmanager` install; `flutter test` (unit/widget)
needs neither.

## OCR benchmark corpus & harness (#31)

Device × screenshot matrix for the capture pipeline (`packages/capture/tool/`).
Deterministic: a fixed 5×7 bitmap font (latin + upper-case Cyrillic), a seeded
RNG, and a hand-rolled PNG writer — byte-stable corpus with no fonts or image
packages involved.

```bash
cd packages/capture
dart run tool/corpus_gen.dart --out corpus [--seed N] [--per-cell K]   # 2 scripts x 3 res x 2 modes
dart run tool/benchmark.dart --corpus corpus --backend gold \
    [--budget 0.85] [--reps 5] [--log tool/results.jsonl]
```

- `corpus/` is gitignored; regenerate any time. Each image ships a manifest
  entry (ground truth + gold lines) and a `<image>.lines.txt` sidecar.
- **`--backend gold`** replays the manifest's ground-truth lines as the
  `TextExtractor` — measures Tier-2 heuristics and the timing floor. Runs
  anywhere pure Dart runs (sandbox, runner, mini-PC), no device.
- **`--backend sidecar`** reads `<image>.lines.txt` next to (or under
  `--sidecars DIR`) each image. On device: `adb push corpus/ /data/local/tmp/`,
  run the app's ML Kit `TextExtractor` adapter over each PNG dumping its lines
  into the sidecar, `adb pull`, then benchmark with `--backend sidecar`.
  Missing sidecars are counted, not fatal (partial device runs).
- Regression budget: grand-total **precision ≥ 0.85** across all images
  (exit code 2). Every run can be logged append-only as JSONL (`--log`):
  sha, backend, seed, per-cell P/R, p50/p95 latency.
- Reading the table: gold/latin should sit at 100/100. gold/cyrillic shows
  **merchant and total recall = 0 by design of Tier-2** (anchor words and the
  letter filter are Latin-only) — the harness exists to track that gap; the
  fix belongs in `core` heuristics (ИТОГО & co.), not in this tool.
- Not a sandbox CI gate (needs corpus-sized disk + no value without devices);
  on the KVM runner the sidecar backend is the device OCR gate.



## Kit builds (integration-test APK trios)

    source tools/env.sh                      # JAVA_HOME, flutter, adb PATH
    export ANDROID_HOME=<sdk> HOME=<tools/home>
    flutter build apk --profile --flavor free -t integration_test/<x>_test.dart

Hardening (stale-artifact incident 2026-11-12, #55 note): wipe
build/app/outputs/flutter-apk BEFORE and AFTER each build; copy with &&
so a failed build can never harvest leftovers; record md5+timestamp per
apk into KIT-IDENTITY.txt. Device perfetto is old-gen: trace configs
must use nested `data_sources { config { ... } }` TRACE_CONFIG format,
not the colon text format (probe.sh carries the working example).

## Bench adb runbook (#55-B / #111)

These are operator recipes from the soak incident notes, not a new device
measurement. The timeout wrapper itself is implemented in
`tools/soak/soak_loop.sh`; the remaining items are operational guidance.

- **Dead serials:** every non-drive `adb` call in `tools/soak/soak_loop.sh`
  uses `adb_timeout`; set `ADB_TIMEOUT` in seconds to override the default.
  Keep the existing 600/300-second `flutter drive` timeouts.
- **Remote adb / VM service:** `flutter drive` VM-service forwards are
  incompatible with a remote adb server. Keep drives on TCP; USB-over-laptop
  is for observability/keeper work only.
- **Fixed port:** the laptop keeper recipe is `adb tcpip 5555`, re-armed
  within 120 seconds of any wave; soak `DEVS` use `IP:5555`. The script's
  ephemeral-port sweep is fallback discovery, not the primary recipe.
- **Windows:** adb is per-server. Set `ADB_SERVER_SOCKET=tcp:127.0.0.1:5038`
  in every client window to avoid competing servers; use raw `TcpClient`
  probes rather than `Test-NetConnection -Quiet` stalls.
- **One UI wireless adbd:** it can die minutes after `flutter drive`
  teardown. Keep Shell/Wireless debugging unrestricted under Adaptive
  Battery as the operator mitigation.
- **N100 wired bench host:** optional proposal only; no N100 measurement is
  claimed here.
