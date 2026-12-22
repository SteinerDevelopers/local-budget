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

# Patch sonar-scanner.properties to use system java (the embedded JRE lacks +x after extraction)
JAVA_HOME_PATH="/usr/lib/jvm/java-21-openjdk-amd64"
if [ -x "$JAVA_HOME_PATH/bin/java" ]; then
  sed -i "s|#son.scanner.javaHome=|son.scanner.javaHome=|" /opt/sonar-scanner-8.5.0.16571-linux-x64/conf/sonar-scanner.properties
  echo "son.scanner.javaHome=$JAVA_HOME_PATH" >> /opt/sonar-scanner-8.5.0.16571-linux-x64/conf/sonar-scanner.properties
fi
