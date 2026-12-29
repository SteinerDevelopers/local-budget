# Data Safety inventory — Steiner Budget (Android)

_E9 groundwork, 2026-11-05. Derived from the actual merged manifest of the
current shipping APKs (dcf8c39), not from plugin READMEs. Verified by
extracting the string pool of `AndroidManifest.xml` from both flavor
artifacts. Re-verify against the release artifact before submitting the
Play Console Data Safety form._

## Headline answers (Play Console form)

- **Data collected: none.** No analytics, no crash reporting, no
  telemetry, no account. Transactions, categories, attachments (receipt
  photos/PDFs), budget rules and goals live only in the app's private
  SQLite file + files dir. Deleting the app removes everything — that is
  the deletion; there is no in-app erase button because there is nothing
  collected to wipe.
- **Data shared: none with the developer.** The only network traffic is
  user-initiated and user-directed: optional FX rate lookups
  (`packages/data/lib/src/fx_service.dart`, one GET, sends only the
  currency pair) and Pro's encrypted WebDAV backup/sync **to the user's
  own server**. Nothing reaches Steiner Developers; uninstall removes
  everything. Per Play policy these are declared as user-initiated
  device functions, not data collection.
- **Encryption at rest:** Android default (app-private dir, File
  Encrypted Keystore volumes on every supported device). Export files
  (CSV/OFX) are user-initiated and land wherever the user picks.
- **Declared data-safety answer for all categories:** "Data is not
  collected." (Feasibility §3.1 zero-data stance; matches the
  pre-filled form in `docs/store/listing.md`.)

> **Release blocker (2026-11-05) — RESOLVED 2026-11-12, owner ruling D.**
> The concern was real: release shipped FX-fetch and WebDAV-sync code
> while `INTERNET` lived only in the debug overlay. The fix that
> actually shipped (V-D26) is stronger than the one this note proposed:
> `src/main` still carries **no** INTERNET; `src/free/AndroidManifest.xml`
> declares `tools:node="remove"` so the FREE artifact provably cannot
> gain it at merge time, and `src/pro` declares it explicitly with its
> purpose comment. The earlier "add to main" recipe would have given the
> free flavor a permission we promise it doesn't have — kept retired
> here as the record. Owner ruling D (2026-11-12: "fix before Sunday")
> is satisfied by this doc-to-reality sync; no manifest change needed,
> re-run the verification recipe below against both release artifacts.

## Permissions actually held (merged manifest, free + pro debug, dcf8c39)

Requested at install/runtime by the app or a library it links:

| Permission | Where from | Purpose string (Help Center + runtime rationale) |
|---|---|---|
| `POST_NOTIFICATIONS` | app (main manifest) | "Morning reminders for bills you asked the app to watch." Runtime prompt only when a bill with reminders is created (Android 13+). |
| `RECEIVE_BOOT_COMPLETED` | `workmanager` | Re-schedules WorkManager's scheduled tick after a reboot — in Pro that is the daily encrypted auto-backup; the free build has nothing to re-schedule. No data read at boot. |
| `WAKE_LOCK` | `workmanager` | Lets the scheduled day-tick finish when the device is idle. |
| `FOREGROUND_SERVICE` (+`SHORT_SERVICE`) | `workmanager` | Keeps the day-tick alive long enough to complete on low-RAM devices. |
| `ACCESS_NETWORK_STATE` | plugins (workmanager/billing probes) | State check only; the app opens no connections by itself — every connection in release is user-initiated (FX rate, Pro backup; see the INTERNET row below). |
| `VIBRATE` | Flutter framework default | The app emits no haptics of its own; declared because the framework links it. |
| `com.android.vending.BILLING` | billing plugin (compiled into both flavors; purchase UI only live in pro) | One-time unlock purchase + tips via Play Billing. Purchase tokens go to Play, nothing else. |
| `com.google.android.gms.version`, `com.google.android.aicore` | `google_mlkit_text_recognition` / `google_mlkit_document_scanner` | Bind to on-device Google services: OCR and the document scanner run **on-device** in Google's own Vision/AI runtime; the image never leaves the phone and is not stored by the scanner. |
| `INTERNET` | `src/pro` only (explicit, purpose comment); `src/free` removes it at merge (`tools:node="remove"`, V-D26); debug/profile overlays for dev tooling | User-initiated FX rate lookup + Pro WebDAV backup to the user's own server. Never a background job. Free artifact cannot ship with it. |

Notably **absent**: `CAMERA`, `READ_MEDIA_*`/storage, `ACCESS_FINE_LOCATION`,
any ad or analytics SDK permission. The scanner does not request CAMERA
because `google_mlkit_document_scanner` launches Google Play Services'
scanner UI — the camera is held by Google's remote process under its own
grant, same model as the system QR scanner. Gallery import goes through
the Android photo picker (per-photo grant, no `READ_MEDIA_IMAGES`).

## Store-data statements to mirror

- `docs/legal/privacy-policy.md` (owner-published copy) — must say the
  same thing in human terms; link goes in the listing.
- `docs/store/listing.md` — the custody sentence there ("nothing leaves
  unless you send it") is only true while this page holds; any PR that adds a
  network call must update all three, and re-run
  `python3 tools/store/sync_fastlane.py` so the fastlane copy follows the
  listing instead of drifting a generation behind it.
  update all three.
- `docs/release/financial-declaration-determination.md` (#54) — the
  financial-features declaration: **Other — offline personal money
  management**, no licenses or extra documentation triggered. It is a
  different Console screen from Data Safety (Policy and programs > App
  content, vs App content > Data safety), and the rolling 2026 removal
  sweeps — Apr 15 and Jul 15, per
  `docs/market/2026-11-10-market-analysis.md` — are precisely about an
  app whose two answers do not line up. So treat them as one sentence said
  twice: "data is not collected" here, "no funds movement, no custody, no
  advice" there. Any change to this page that touches what leaves the phone
  must be checked against that declaration, and the filing itself is the
  owner's step at `docs/release/internal-beta-runbook.md:104` (Phase 3 —
  the re-read of the Console screen at filing time lives in that same step,
  because Google can rename the field labels under us).

## Verification recipe (repeat on the release artifact)

```
python3 - <<'PY'
import zipfile, re
z = zipfile.ZipFile('app-release.apk')
am = z.read('AndroidManifest.xml')
for s in sorted({s.decode('utf-16le') for s in
    re.findall(rb'(?:[\x20-\x7e]\x00){5,}', am)
    if s.decode('utf-16le').startswith(('android.permission','com.'))}):
    print(s)
PY
```

Expected delta vs the table above: `INTERNET` disappears (no debug
overlay). Anything else appearing = re-audit before upload.
