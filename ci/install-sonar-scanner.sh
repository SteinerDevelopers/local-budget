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

# Pre-download and extract the JRE that sonar-scanner will use, with proper permissions
# The scanner downloads OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1 to SONAR_USER_HOME/cache/<hash>/
# and extracts it. The java binary lacks +x after extraction. We pre-extract it ourselves.
SONAR_CACHE="/tmp/sonar-home/cache"
mkdir -p "$SONAR_CACHE"

# Download the JRE tar.gz directly
JRE_URL="https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13%2B1/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz"
JRE_HASH="18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0"
JRE_DIR="$SONAR_CACHE/$JRE_HASH"

if [ ! -f "$JRE_DIR/jdk-21.0.13.1+2-jre/bin/java" ]; then
  mkdir -p "$JRE_DIR"
  curl -sfL "$JRE_URL" -o "$JRE_DIR/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz"
  cd "$JRE_DIR"
  tar xzf OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz
  # Fix permissions on all binaries
  find "$JRE_DIR/jdk-21.0.13.1+2-jre/bin" -type f -exec chmod +x {} \;
  find "$JRE_DIR/jdk-21.0.13.1+2-jre/lib" -name "*.so" -type f -exec chmod +x {} \; 2>/dev/null || true
fi

sonar-scanner --version
