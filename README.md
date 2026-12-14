# Steiner Budget

Offline-first, zero-data receipt-scanning budget app for Android (launch) and iOS (activated on traction — decision 11).

- **Feasibility & requirements:** [docs/feasibility.md](docs/feasibility.md) — 11 locked decisions, feature spec, monetization model
- **Project plan:** [docs/project-plan.md](docs/project-plan.md) — milestones M0–M4, epics E0–E10, testing & risk plan
- **Agent & contributor contract:** [AGENTS.md](AGENTS.md) — rule zero: consult the shared agent playbook before every dev cycle (decision 15)

Free tier is feature-complete. A one-time unlock sells own-cloud backup, widgets, and an analytics pack. No ads. No data collection — a literal store promise.

> ### The house promise
> **“Your privacy is more important than our profit.”**
> The rule every Steiner Developers decision passes through (owner,
> 2026-11-07), and in this repo it is measured, not asserted: the free
> release APK carries **no INTERNET permission** — the free flavor removes
> it from the merge, and a CI job pins that line (aapt-verified
> 2026-11-07). Only the Pro flavor declares the network, for own-cloud
> sync that is end-to-end encrypted before it leaves your phone. Receipts,
> ledgers, and images never move unless you point them at your own server.
> [steinerdevelopers.dev/privacy](https://steinerdevelopers.dev/privacy)

## Your data, stated plainly

Everything this app keeps lives on your phone first, in one SQLite file and one
folder of receipt originals. We hold no copy of your ledger, so a device that is
lost, broken, or reset takes your data with it unless you made a backup that
lives somewhere else. There is no server-side recovery to ask for.

- **A backup is a file you hold.** Manage → Back up now writes an encrypted
  `.lzbak` container to this device or to a folder you picked. It is protected by
  a passphrase you choose in the app; nobody else can open it, and nobody else
  can open it *for* you if you forget it.
- **Cloud backup means your own WebDAV.** The same encrypted container goes to a
  folder on a server or provider you control, once a day if you turn the daily
  switch on for that destination. When a run fails, the destination shows how
  many runs in a row failed — a backup that did not happen is never reported as
  one that did.
- **Restoring replaces everything** the app keeps on this phone — ledger and
  every receipt photo — with what was inside the container. Anything you added
  after the backup was made is not in it, and a restore removes it.
- **Nothing is destroyed before the incoming file proves itself.** The restore
  writes the container's ledger to a temporary file, runs SQLite's own integrity
  check on it, and checks it is a ledger this build can read. If either fails,
  the restore stops and your current data is exactly as it was.
- **The ledger a restore replaced is kept,** not thrown away: the three newest
  copies sit under `restore-safety/` in the app's own storage folder, named
  `ledger-<date and time>.db`. That is what you hand to support if a restore
  went wrong. Receipt photos are staged in a folder beside the live one and
  swapped in by a rename, so a failure before the swap leaves your photos
  untouched.
- **Attachments are capped at 12 MB** (measured: `AttachmentStore.maxOriginalBytes`,
  `packages/data/lib/src/attachment_store.dart:49`). A larger file, or one whose
  first bytes are not the kind of file its name claims, is refused — and the
  transaction is **saved without it**, with a message saying so. Refusing a file
  has never been a reason to lose the money you just recorded.
- **Turning off live exchange rates deletes the stored rates.** Historical
  conversions you took while rates were on stay in your ledger as the amounts
  you booked them; the fetched table is what goes away. You can always set a rate
  by hand on a transaction.

## Install — direct APK (0.1.1) or Play (0.1.2+3)

> Channels move at their own speed: this direct-APK rail currently serves
> **0.1.1**; this README has long listed **0.1.2+3** for the Google Play
> closed-testing rail, and nobody has re-measured that against the Store — a
> store listing is not readable from this repo, so treat the Play number as
> unverified until someone checks the opt-in page. The direct rail's figure is
> measured (below). Neither number is what this source builds:
> `app/pubspec.yaml` is at **1.0.0+4** and no artifact of that version is
> published on either rail yet. If you update this text, update the direct-rail
> figure from the published manifest (`curl -s
> https://dl.steinerdevelopers.dev/releases/steiner-budget-0.1.1-manifest.txt` —
> measured 2026-12-12: `version=0.1.1`, 109,162,639 bytes) and not from the
> pubspec.
>
> A build that carries a schema migration rewrites existing rows on first
> launch. Take a backup before installing one — Manage → Back up now, or a cloud
> destination you have checked has actually run.

- **Direct APK — no Google account or Play required:**
  [steiner-budget-0.1.1-free-release.apk](https://dl.steinerdevelopers.dev/releases/steiner-budget-0.1.1-free-release.apk)
  (release-key signed; the free flavor carries **no INTERNET permission**).
  Verify the binary against its published checksum before installing:
  [SHA-256 manifest](https://dl.steinerdevelopers.dev/releases/steiner-budget-0.1.1-manifest.txt).
- **Google Play (closed testing):**
  [opt-in page](https://play.google.com/apps/testing/dev.steiner.local_budget) —
  then install "Steiner Budget" from the Store. Play and direct-APK channels
  sign differently and can't upgrade over each other; pick one per device.

## License

Copyright (C) 2026 Steiner Developers, L.L.C.

This program is free software licensed under the **GNU Affero General
Public License v3** (see `LICENSE`), with an additional permission
permitting conveyance when combined with Google's ML Kit Text Recognition
SDK (the on-device receipt OCR dependency), as described at the end of the
`LICENSE` file. SPDX identifier: `AGPL-3.0-or-later` — the FSF header
grants later versions at the user's option.

The free Google Play build and the direct-download APK are built from this
source. Release practice for this project is to publish each release as a
signed tag with the signing certificate fingerprint and a SHA-256
manifest, so any published binary can be tied back to its source.
