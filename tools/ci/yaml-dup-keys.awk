# yaml-dup-keys.awk — find a mapping key declared twice under the same parent.
#
# Why this exists: `.gitlab-ci.yml` declared `artifacts:` twice inside the one
# mapping `tz-dst-probe` (#86, main 18deb32). YAML keeps the LAST value of a
# duplicate key and says nothing, so the block the job meant to ship — its own
# `junit-tz-dst.xml` plus `cf-evidence` — was silently replaced by one naming
# three files the job never writes. No run of that lane had ever uploaded
# anything: job 15708 logged 5 `no matching files` warnings and
# `GET /projects/10/jobs/15708/artifacts` answered 404 {"message":"404 Not
# Found"}, while the control job 15703 — read on the same endpoint a minute
# apart, and one that does upload — answered 200 with zip bytes. (`/browse` on
# this instance 404s for both, so it proves nothing either way.) #84 was the
# same class one level over: `data-coverage` declared `cobertura-data.xml`,
# which nothing in the job wrote — 1 warning on job 15575, 0 on the fixed run
# 15703. GitLab accepted both without a word, and a copy-pasted job block will
# keep overwriting its host until something reads the file the way
# the loader does.
#
# Deliberately NOT a YAML parser. It tracks indentation and mapping context
# just far enough to answer one question — is this key the second child of the
# same parent? — so it can be reviewed in a minute and cannot disagree with a
# YAML library about anything except the one thing it looks for.
#
# POSIX awk only: the job runs on `image: alpine`, whose awk is busybox. No
# gensub, no length(array), no asort, no ENVIRON. mawk is also exercised locally.
#
# Usage: awk -f yaml-dup-keys.awk [-v label=NAME] FILE
# Exit 0 when the file has no duplicate mapping keys, 1 when it has any,
# 2 when the input could not be read (a guard that cannot read is not clean).

function ind(s) { match(s, /^ */); return RLENGTH }

function strip(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }

# A mapping key line, and the key it declares.
#
# YAML says a plain scalar may CONTAIN a colon as long as no space follows it,
# so the key is the text before the first colon that is at end-of-line or
# followed by a space — which is exactly what makes `goldens:generate:` one job
# name rather than a key `goldens` with a bizarre value. Getting this wrong
# printed 25 phantom duplicates on the first run of this script against
# .gitlab-ci.yml, every one of them a job whose name contains a colon.
#
# The key must also look like a key (bare word characters, dots, dashes,
# underscores, colons). That is a deliberate narrowing: it keeps `echo "junit: x"`
# from being read as a key when it escapes a block scalar, at the price of three
# shapes this detector does NOT see:
#
#   1. a quoted key        — `"dup key": 1` twice reads as one key, not a dup;
#   2. a flow mapping      — `m: {"dup": 1, "dup": 2}` — the inside is not read;
#   3. tab indentation     — a tab-indented pair is missed (pyyaml refuses tabs
#                            outright, so such a file never reaches a pipeline).
#
# Each was confirmed against a pyyaml duplicate-key constructor by the review
# lane (2026-12-17), and each is measured as absent here rather than assumed so:
# over the 13 YAML files this repo tracks, quoted keys = 0, flow mappings
# outside a block scalar = 0 (every `{…:…}` hit in `.gitlab-ci.yml` is shell or
# awk text inside `script: |`), tab-indented lines = 0. Re-measure from the
# repo root, and note these are HOST commands: alpine's busybox grep has no
# `-P`, so the tab check is awk, which runs in both places:
#   awk '/^\t/ { print FILENAME ":" FNR }' $(git ls-files '*.yml' '*.yaml')
#   grep -rn --include='*.yml' --include='*.yaml' -E '^[[:space:]]*["'"'"'][^"'"'"']+["'"'"'][[:space:]]*:' .
# Both print nothing today, and both printed nothing when the review lane ran
# them independently. If a future file needs one of these shapes, this comment
# is where the gap gets closed — not a quiet `allow_failure`.

function keyend(s,   n, j) {
  n = length(s)
  for (j = 1; j <= n; j++) {
    if (substr(s, j, 1) != ":") continue
    if (j == n || substr(s, j + 1, 1) == " ") return j
  }
  return 0
}

function iskey(s,   t) {
  t = keyend(s)
  if (t == 0) return 0
  # `<<` (merge) is a key here: two `<<:` in one mapping silently drop one
  # merge, which is the same failure mode this guard exists for. A leading `.`
  # is also a key: `.package-apk-template:` is a hidden job, and treating it
  # as "not a key" left its children parented to the PREVIOUS job — 9 phantom
  # duplicates on the first run, and one real duplicate hidden behind them.
  if (substr(s, 1, t - 1) == "<<") return 1
  return substr(s, 1, t - 1) ~ /^[._A-Za-z][A-Za-z0-9_.:-]*$/
}

function keyof(s,   t) {
  t = keyend(s)
  if (t == 0) return s
  return substr(s, 1, t - 1)
}

BEGIN {
  sp = 0            # frame stack depth
  dups = 0
  keys = 0
  scalar = 0        # 1 while inside a block scalar's content
  scalarind = -1
}

# `label` is resolved at report time: in BEGIN, FILENAME is not assigned yet.
function fl() { return (label != "" ? label : FILENAME) }

{
  line = $0
  sub(/\r$/, "", line)
  if (strip(line) == "") next

  i = ind(line)

  # Block-scalar content is text: `script: |` bodies are full of `foo: bar`
  # looking things (`echo "junit: $f"`, dart flags, nested heredocs) and none
  # of them is a key. Content runs until indentation returns to the key level.
  if (scalar) {
    if (i > scalarind) next
    scalar = 0
  }

  body = substr(line, i + 1)

  # Whole-line comments are text too. A trailing comment cannot introduce a
  # key, so skipping these loses nothing.
  if (substr(body, 1, 1) == "#") next

  # A list item opens a fresh namespace, so `if:`/`when:` repeated across the
  # items of one `rules:` list is NOT a duplicate.
  item = 0
  if (body == "-" || substr(body, 1, 2) == "- ") {
    item = 1
    inner = (body == "-" ? "" : substr(body, 3))
    # Drop the previous sibling item's keys; keep ancestors.
    while (sp > 0 && findent[sp] >= i) sp--
    parent = (sp > 0 ? frns[sp] : "")
    seq[parent]++
    ns = parent "[#" seq[parent] "]"
    # `- key: value` carries its own key at the item's content column.
    if (inner != "" && iskey(strip(inner))) {
      k = keyof(strip(inner))
      keys++
      if ((ns SUBSEP k) in seen) report(ns, k)
      else seen[ns SUBSEP k] = 1
      sp++; findent[sp] = i + 1; frns[sp] = ns "." k
      if (strip(inner) ~ /[|>][-+]?[ ]*$/) { scalar = 1; scalarind = i }
    } else if (strip(inner) ~ /^[|>][-+]?[ ]*$/) {
      # `- |` is a block scalar too: `script:` bodies are lists, and their
      # contents are text. Missing this turns every echo line into a key.
      scalar = 1; scalarind = i
    }
    next
  }

  if (!iskey(body)) next        # continuation lines, flow values, stray text

  while (sp > 0 && findent[sp] >= i) sp--
  parent = (sp > 0 ? frns[sp] : "")
  k = keyof(strip(body))
  keys++
  if ((parent SUBSEP k) in seen) report(parent, k)
  else seen[parent SUBSEP k] = 1
  sp++; findent[sp] = i; frns[sp] = (parent == "" ? k : parent "." k)

  # `key: |`, `key: |-`, `key: >` open a block scalar at this key's indent.
  if (strip(body) ~ /[|>][-+]?[ ]*$/) { scalar = 1; scalarind = i }
}

# Report ONE line per defect. When a whole mapping is declared twice, every
# key inside it is shadowed by name too, and printing each produced 6 lines for
# the one bug in tz-dst-probe — noise that trains a reader to skim the guard.
# So a duplicate is reported only if no ANCESTOR duplicate was reported: the
# shallowest shadowed key is the one to fix, and the oracle (a pyyaml
# duplicate-key constructor) agrees line for line once this is in place.
function ancestor_reported(parent,   p) {
  for (p in reported) {
    if (parent == p || substr(parent, 1, length(p) + 1) == p ".") return 1
    if (parent != p && substr(parent, 1, length(p)) == p && substr(parent, length(p) + 1, 1) == "[") return 1
  }
  return 0
}

function report(parent, k) {
  path = (parent == "" ? k : parent "." k)
  if (ancestor_reported(parent)) { shadowed++; return }
  dups++
  reported[path] = 1
  printf "DUPLICATE KEY: %s\n", path
  printf "  line %d of %s — YAML keeps the last value, so the earlier one is dead config\n",\
    FNR, fl()
}

END {
  if (keys == 0) {
    printf "cannot judge: 0 mapping keys read from %s\n", fl()
    exit 2
  }
  if (dups > 0) {
    if (shadowed > 0)
      printf "  (%d further key%s shadowed inside those mappings, not listed)\n",\
        shadowed, (shadowed == 1 ? " is" : "s are")
    exit 1
  }
  printf "no duplicate mapping keys (%d keys scanned) in %s\n", keys, fl()
}
