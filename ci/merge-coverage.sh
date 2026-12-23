#!/bin/bash
# Merge all lcov coverage files into a single report.
set -e

cd "$(dirname "$0")/.."

# Find all lcov files from coverage jobs.
lcov_files=$(find . -maxdepth 2 -name "lcov-*.info" -o -name "lcov.info" | grep -v node_modules | tr '\n' ' ')

if [ -z "$lcov_files" ]; then
  echo "No coverage files found. Run tests with --coverage first."
  exit 1
fi

echo "Merging: $lcov_files"

# Concatenate all lcov files.
cat $lcov_files > lcov-all.info

# Convert to cobertura for SonarQube if dart is available.
if command -v dart &> /dev/null; then
  dart run coverage:format_coverage --cobertura --in=lcov-all.info \
    --out=cobertura-all.xml || echo "Cobertura conversion failed"
fi

# Print summary.
lines_found=$(grep "^LF:" lcov-all.info | cut -d: -f2 | awk '{s+=$1} END {print s}')
lines_hit=$(grep "^LH:" lcov-all.info | cut -d: -f2 | awk '{s+=$1} END {print s}')

if [ "$lines_found" -gt 0 ]; then
  coverage=$((lines_hit * 100 / lines_found))
  echo "Merged coverage: $coverage% ($lines_hit/$lines_found lines)"
else
  echo "No line data in merged report"
fi
