#!/usr/bin/env bash
set -e

# Install sonar-scanner from Maven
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

# Pre-populate the JRE cache with proper permissions
# The scanner expects: SONAR_USER_HOME/cache/<hash>/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz_extracted/jdk-21.0.13.1+2-jre/
SONAR_CACHE="/tmp/sonar-home/cache"
JRE_HASH="18f44fab9065217f3ba61d0eef8a7b5f3c3713aa7293001b0d4ac10ede3850f0"
JRE_DIR="$SONAR_CACHE/$JRE_HASH/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz_extracted"

mkdir -p "$JRE_DIR"

# Download the JRE from the same URL the scanner uses (it's cached by the scanner's own download logic)
# The scanner downloads from https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13%2B1/OpenJDK21U-jre_x64_linux_hotspot_21.0.13.1_2.tar.gz
# But the runner can't reach github.com. Use the Maven-hosted JRE instead.
# Actually, the scanner's JRE download URL is baked into the scanner. Let's just use the system java.

# Set son.scanner.javaHome in the scanner's conf to point at system JDK
JAVA_HOME_PATH="/usr/lib/jvm/java-21-openjdk-amd64"
if [ -x "$JAVA_HOME_PATH/bin/java" ]; then
  # Patch the scanner's properties to use system java
  sed -i "s|#son.scanner.javaHome=|son.scanner.javaHome=|" /opt/sonar-scanner-8.5.0.16571-linux-x64/conf/sonar-scanner.properties
  echo "son.scanner.javaHome=$JAVA_HOME_PATH" >> /opt/sonar-scanner-8.5.0.16571-linux-x64/conf/sonar-scanner.properties
  echo "Patched sonar-scanner.properties to use system java at $JAVA_HOME_PATH"
fi

sonar-scanner --version
