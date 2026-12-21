# Headless Android e2e image for Steiner Budget CI (e2e-android stage).
#
# Bake it ONCE on the runner VM; pull_policy = if-not-present means the runner
# picks the locally-built tag straight from the host image store — no registry:
#
#   git clone http://192.168.1.98/Steiner-Bot/local-budget-app.git lb-e2e
#   docker build -t localbudget-e2e:latest lb-e2e/docker/e2e-android
#   rm -rf lb-e2e
#
# Rebuild when Flutter floor or system image changes; CI comment tracks it.
# Same floor as .gitlab-ci.yml, named for the same reason (a retagged `stable` would
# move the emulator's renderer under the e2e lane). No effect until the image is
# REBAKED on both fleet members — the jobs resolve the host-local tag if-not-present.
FROM ghcr.io/cirruslabs/flutter:3.44.0

# stdlib python3 for tools/ci/widget_dex_gate.py (Glance dex gate, launch
# blocker 2026-11-23). The wrapper can apt-install at runtime, but the
# release jobs should not bet the pipeline on package mirrors.
#
# openjdk-17-jdk-headless: AGP 9.1.0 + android.builtInKotlin=true hits a
# NullPointerException during Gradle configuration on JDK 21 (the base image's
# default); local JDK 17 builds fine. Measured: pipelines 1399/1401/1402/1403
# all NPE at assembleFreeDebug on java-21-openjdk-amd64. The CI stop-gap in
# .gitlab-ci.yml installs the same package at job time until this image is
# re-baked on both fleet members.
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends python3 openjdk-17-jdk-headless \
 && rm -rf /var/lib/apt/lists/* \
 && update-alternatives --set java /usr/lib/jvm/java-17-openjdk-amd64/bin/java 2>/dev/null || true

# Emulator + x86_64 Google-APIs system image (boots under the KVM device the
# runner passes into job containers) + platforms covering the 3.44 floor's
# compileSdk through current stable.
#
# android-37 is installed as `platforms;android-37.0` because that is the only
# 37-series package this sdkmanager resolves, and it lands in a directory named
# `android-37.0` carrying ExtensionLevel=22 — while Gradle maps `compileSdk = 37`
# to the hash string `android-37` and fails with "Failed to find target" if that
# exact directory is absent. Measured locally on 2026-12-21: the install alone
# does not satisfy the build, so the base-SDK directory is synthesised from it
# (ApiLevel=37, ExtensionLevel=0, IsBaseSdk=true) — the same shape
# `platforms/android-36/source.properties` has. The emulator keeps booting the
# android-36 system image; only the compile target moved.
RUN set -eux; \
    yes | sdkmanager --licenses > /dev/null; \
    sdkmanager --install "emulator" "platforms;android-34" "platforms;android-35" \
      "platforms;android-36" "platforms;android-37.0" "ndk;28.2.13676358" "cmake;3.22.1" \
      "system-images;android-36;google_apis;x86_64" > /dev/null; \
    SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"; \
    if [ ! -d "$SDK/platforms" ]; then \
      D="$(dirname "$(command -v sdkmanager)")"; \
      while [ "$D" != "/" ] && [ ! -d "$D/platforms" ]; do D="$(dirname "$D")"; done; \
      SDK="$D"; \
    fi; \
    test -d "$SDK/platforms" || { echo "no platforms dir found from sdkmanager at $(command -v sdkmanager)" >&2; exit 1; }; \
    if [ ! -d "$SDK/platforms/android-37" ]; then \
      cp -r "$SDK/platforms/android-37.0" "$SDK/platforms/android-37"; \
      sed -i -e 's/^AndroidVersion\.ApiLevel=.*/AndroidVersion.ApiLevel=37/' \
             -e 's/^AndroidVersion\.ExtensionLevel=.*/AndroidVersion.ExtensionLevel=0/' \
             "$SDK/platforms/android-37/source.properties"; \
      grep -q IsBaseSdk "$SDK/platforms/android-37/source.properties" \
        || echo 'AndroidVersion.IsBaseSdk=true' >> "$SDK/platforms/android-37/source.properties"; \
    fi; \
    test -f "$SDK/platforms/android-37/android.jar"; \
    echo no | avdmanager create avd -n ci \
      -k "system-images;android-36;google_apis;x86_64" -d pixel_7
