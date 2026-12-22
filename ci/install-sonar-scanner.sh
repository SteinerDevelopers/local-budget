#!/usr/bin/env bash
set -e
# Install sonar-scanner from Maven (binaries.sonarsource.com returns 403)
curl -sfL "https://repo1.maven.org/maven2/org/sonarsource/scanner/cli/sonar-scanner-cli/8.5.0.16571/sonar-scanner-cli-8.5.0.16571-linux-x64.zip" -o /tmp/sonar-scanner.zip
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

# Pre-download and pre-extract the JRE that the scanner expects
# The scanner downloads OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1 from Adoptium/Maven
# and extracts to SONAR_USER_HOME/cache/<hash>/..._extracted/jdk-21.0.13.1+2-jre/
# We do this ourselves so the scanner finds it already extracted with +x

JRE_HASH="18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0"
CACHE_DIR="/tmp/sonar-home/cache/$JRE_HASH"
EXTRACTED="$CACHE_DIR/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz_extracted"

mkdir -p "$CACHE_DIR"

# Download the JRE tar.gz if not already present
TARBALL="$CACHE_DIR/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz"
if [ ! -f "$TARBALL" ]; then
  # Try Maven Central first (runners can reach it), then Adoptium GitHub
  curl -sfL "https://repo1.maven.org/maven2/org/sonarsource/java/jre/openjdk21u-jre/21.0.13%2B2/OpenJDK21U-jre_x64_linux_hotspot_21.0.13_2.tar.gz" -o "$TARBALL" 2>/dev/null || \
  curl -sfL "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13%2B2/OpenJDK21U-jre_x64_linux_hotspot_21.0.13_2.tar.gz" -o "$TARBALL" 2>/dev/null || \
  echo "JRE download failed — scanner will try its own"
fi

# Extract if tarball exists and extracted dir doesn't
if [ -f "$TARBALL" ] && [ ! -d "$EXTRACTED/jdk-21.0.13.1+2-jre" ]; then
  mkdir -p "$EXTRACTED"
  tar xzf "$TARBALL" -C "$EXTRACTED" 2>/dev/null || true
  # Ensure +x on all binaries
  find "$EXTRACTED" -path "*/bin/*" -type f -exec chmod +x {} \; 2>/dev/null || true
  find "$EXTRACTED" -name "*.so" -type f -exec chmod +x {} \; 2>/dev/null || true
fi
