#!/usr/bin/env bash
set -e
# Install sonar-scanner CLI. binaries.sonarsource.com returns 403 (historical,
# why this moved to Maven in the first place). repo1.maven.org currently
# answers 404 for every artifact probed — a CDN-level block measured
# 2026-12-23 (404 + retry-after ~66500s) — so keep repo1 first (canonical)
# and fall back to Google's GCS mirror of Maven Central, measured 200 +
# application/zip for this exact zip the same day.
ARTIFACT="org/sonarsource/scanner/cli/sonar-scanner-cli/8.5.0.16571/sonar-scanner-cli-8.5.0.16571-linux-x64.zip"
fetched=""
for base in "https://repo1.maven.org/maven2" \
            "https://maven-central.storage-download.googleapis.com/maven2"; do
    if curl -sfL --connect-timeout 15 -m 300 "$base/$ARTIFACT" -o /tmp/sonar-scanner.zip; then
        echo "sonar-scanner fetched from $base"
        fetched=1
        break
    fi
    echo "WARN: sonar-scanner fetch failed from $base" >&2
done
[ -n "$fetched" ] || { echo "ERROR: sonar-scanner download failed from all sources" >&2; exit 1; }
cd /opt
python3 <<'PYEOF'
import zipfile, os, stat
z = zipfile.ZipFile('/tmp/sonar-scanner.zip')
for info in z.infolist():
    z.extract(info, '/opt/')
    if '/bin/' in info.filename:
        path = os.path.join('/opt', info.filename)
        if os.path.isfile(path):
            os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
PYEOF
ln -sf /opt/sonar-scanner-8.5.0.16571-linux-x64/bin/sonar-scanner /usr/local/bin/sonar-scanner
