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

# Pre-create the JRE cache path with symlinks to system JDK 21
# The scanner expects: SONAR_USER_HOME/cache/<hash>/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz_extracted/jdk-21.0.13.1+2-jre/
# If this path exists, the scanner skips download/extraction and uses it directly.
SYSTEM_JDK="/usr/lib/jvm/java-21-openjdk-amd64"
JRE_HASH="18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0"
CACHE_DIR="/tmp/sonar-home/cache/$JRE_HASH/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz_extracted/jdk-21.0.13.1+2-jre"

mkdir -p "$CACHE_DIR/bin"
mkdir -p "$CACHE_DIR/conf"
mkdir -p "$CACHE_DIR/lib"
mkdir -p "$CACHE_DIR/man"

# Symlink everything from the system JDK
for f in "$SYSTEM_JDK"/bin/*; do
  ln -sf "$f" "$CACHE_DIR/bin/"
done
ln -sf "$SYSTEM_JDK/conf"/* "$CACHE_DIR/conf/" 2>/dev/null || true
ln -sf "$SYSTEM_JDK/lib"/* "$CACHE_DIR/lib/" 2>/dev/null || true
ln -sf "$SYSTEM_JDK/man"/* "$CACHE_DIR/man/" 2>/dev/null || true

# Ensure the java binary is executable (symlinks preserve target permissions)
chmod +x "$CACHE_DIR/bin/java"
