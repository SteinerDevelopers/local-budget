#!/usr/bin/env python3
"""Merge multiple dart analyze JSON outputs into one."""
import json, sys, glob

pattern = sys.argv[1] if len(sys.argv) > 1 else '/tmp/analyze-*.json'
output = sys.argv[2] if len(sys.argv) > 2 else '/tmp/analyze-all.json'

all_diags = []
files = glob.glob(pattern)
for f in files:
    try:
        d = json.load(open(f))
        all_diags.extend(d.get('diagnostics', []))
    except Exception as e:
        print(f"WARN: failed to parse {f}: {e}", file=sys.stderr)

json.dump({'version': 1, 'diagnostics': all_diags}, open(output, 'w'))
print(f'Merged {len(all_diags)} diagnostics from {len(files)} files')
