#!/usr/bin/env python3
"""Regenerate the fastlane store metadata from `docs/store/listing.md`.

Why this exists: `docs/store/listing.md` is the approved listing text (the
custody wording is owner-approved and the store forms are filled from it), and
`fastlane/metadata/android/en-US/*.txt` is the copy of it that the release rails
hand to Google. Nothing joined them, so the copy froze. Measured with
`git log -- <file>`:

  short_description.txt  one commit ever: d7f0b87 (the scaffold)
  full_description.txt   d7f0b87 + d9b7b68 (the brand rename only)

while the listing moved twice past it — 613d75a retired the absolute
"your data never leaves your phone" in favour of "nothing leaves unless you send
it", and d26d124 added the fast-scanner disclosure naming Google Play services.
So the metadata that would have gone to Play still promised the retired
absolute and stayed silent about the one optional dependency the policy tells
about. A hand-copied file drifts the same way again the next time the listing
moves; this script makes the copy mechanical and `--check` makes the drift
loud.

    python3 tools/store/sync_fastlane.py           # write the files
    python3 tools/store/sync_fastlane.py --check   # exit 1 on drift, no write

The listing's description blocks are Markdown blockquotes; the published text is
what remains after the one leading `>` is stripped, and the tool refuses rather
than guesses. A duplicated heading, a nested `> >` quote and a backslash-u
sequence left in the listing each stop the run naming the line, because every
one of them is a shape where guessing publishes the wrong bytes to Google.

The scanner bullet did carry two JSON-authoring escapes; they are fixed in the
listing itself. Decoding them *here* was the alternative, and it is the wrong
one: a decoder cannot tell an authoring artifact from a literal escape someone
meant a reader to see, so it would silently rewrite `A` into `A`. Refusing
keeps the listing the only source of the published characters.

Character limits are Play's — 80 short, 4000 full — counted with `len`, i.e. in
code points. Play's Console appears to count grapheme clusters, so a combining
mark or a ZWJ emoji counts higher here than it reads on the form: the error is in
the safe direction (it can reject a listing that would have fit) and it is not
claimed to be parity.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent.parent
LISTING = REPO / "docs" / "store" / "listing.md"
METADATA = REPO / "fastlane" / "metadata" / "android" / "en-US"

SHORT_MAX = 80
FULL_MAX = 4000

_ESCAPE = re.compile(r"\\u([0-9a-fA-F]{4})")


def _where(path: Path) -> str:
    """Repo-relative for a human to read, absolute when it is not under the repo.

    Every error path used `relative_to(REPO)`, which raises ValueError from
    inside the call to `sys.exit` when the module is pointed at a listing outside
    this checkout — which is precisely how anyone probes it. A parse failure that
    dies with an unrelated traceback teaches nothing.
    """
    try:
        return str(path.relative_to(REPO))
    except ValueError:
        return str(path)


def _blockquote_after(lines: list[str], heading_prefix: str) -> list[str]:
    """The blockquote under `heading_prefix`, with one leading `>` stripped.

    Two shapes are refused rather than resolved, because in both of them a
    reasonable reading publishes the wrong bytes: a second heading starting with
    the same prefix (taking the first is a silent shadow of the second), and a
    nested `> >` quote (whose surviving inner `>` is text the Console would
    show). Prefix matching stays prefix matching on purpose — the real headings
    carry parentheticals — and the duplicate check is what makes it safe.
    """
    hits = [i for i, ln in enumerate(lines) if ln.startswith(heading_prefix)]
    if not hits:
        sys.exit(f"{_where(LISTING)}: no heading starting {heading_prefix!r}")
    if len(hits) > 1:
        sys.exit(
            f"{_where(LISTING)}: {len(hits)} headings start "
            f"{heading_prefix!r} (lines "
            f"{', '.join(str(i + 1) for i in hits)}) — one would be published "
            "and the other ignored silently"
        )
    start = hits[0]
    out: list[str] = []
    for n, ln in enumerate(lines[start + 1 :], start=start + 2):
        if ln.startswith(">"):
            body = ln[1:].lstrip(" ")
            if body.startswith(">"):
                sys.exit(
                    f"{_where(LISTING)}:{n}: nested blockquote under "
                    f"{heading_prefix!r}: {ln[:40]!r} — the published text would "
                    "carry the inner '>'"
                )
            out.append(body)
        elif out:
            break  # block ended
        elif ln.strip() == "":
            continue  # blank line between heading and blockquote
        else:
            sys.exit(
                f"{_where(LISTING)}:{n}: expected a blockquote "
                f"under {heading_prefix!r}, found {ln[:40]!r}"
            )
    while out and out[-1].strip() == "":
        out.pop()
    if not out:
        sys.exit(f"{_where(LISTING)}: empty blockquote under {heading_prefix!r}")
    return out


def derive() -> dict[Path, str]:
    lines = LISTING.read_text(encoding="utf-8").splitlines()

    # Play's short description is a single line: fold its blockquote.
    short = " ".join(
        s.strip() for s in _blockquote_after(lines, "## Short description")
    )
    full = "\n".join(_blockquote_after(lines, "## Full description")) + "\n"

    if len(short) > SHORT_MAX:
        sys.exit(f"short description is {len(short)} chars, limit {SHORT_MAX}")
    if len(full) > FULL_MAX:
        sys.exit(f"full description is {len(full)} chars, limit {FULL_MAX}")
    for name, text in (("short", short), ("full", full)):
        if found := _ESCAPE.search(text):
            sys.exit(
                f"{name} description carries {found.group(0)!r}. Fix "
                "docs/store/listing.md: this tool does not decode escapes, "
                "because a backslash-u sequence can be text someone means a "
                "reader to see."
            )

    return {
        METADATA / "short_description.txt": short,  # no trailing newline (as shipped)
        METADATA / "full_description.txt": full,
    }


def main() -> int:
    check = "--check" in sys.argv[1:]
    if unknown := [a for a in sys.argv[1:] if a != "--check"]:
        sys.exit(f"unknown argument(s): {unknown}")

    want = derive()
    drift = []
    for path, text in want.items():
        have = path.read_text(encoding="utf-8") if path.exists() else None
        rel = _where(path)
        if have == text:
            print(f"  ok    {rel} ({len(text)} chars)")
            continue
        drift.append(rel)
        if check:
            print(
                f"  DRIFT {rel} "
                f"(on disk {len(have or '')} chars, listing says {len(text)})",
            )
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding="utf-8")
            print(f"  wrote {rel} ({len(text)} chars)")

    if drift and check:
        print(
            "\nfastlane metadata does not match docs/store/listing.md. "
            "Run: python3 tools/store/sync_fastlane.py",
        )
        return 1
    if not drift:
        print("fastlane metadata matches the listing.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
