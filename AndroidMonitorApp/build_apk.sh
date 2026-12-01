#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/AndroidMonitorApp"
OUT_DIR="$ROOT_DIR/build"
WORK_DIR="$APP_DIR/.apk-build"

export JAVA_HOME="${JAVA_HOME:-/Library/Java/JavaVirtualMachines/temurin-25.jdk/Contents/Home}"
export PATH="$JAVA_HOME/bin:$PATH"
JAVAC="$JAVA_HOME/bin/javac"
KEYTOOL="$JAVA_HOME/bin/keytool"

ANDROID_SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [[ -z "$ANDROID_SDK" ]]; then
  for candidate in "$HOME/Library/Android/sdk" "/opt/homebrew/share/android-commandlinetools"; do
    if [[ -d "$candidate/build-tools" && -d "$candidate/platforms" ]]; then
      ANDROID_SDK="$candidate"
      break
    fi
  done
  ANDROID_SDK="${ANDROID_SDK:-$HOME/Library/Android/sdk}"
fi
BUILD_TOOLS_DIR="$(ls -d "$ANDROID_SDK/build-tools/"* 2>/dev/null | sort -V | tail -n 1 || true)"
PLATFORM_JAR="$(ls -d "$ANDROID_SDK/platforms/android-"*/android.jar 2>/dev/null | sort -V | tail -n 1 || true)"

if [[ -z "$BUILD_TOOLS_DIR" || -z "$PLATFORM_JAR" ]]; then
  echo "Error: Android SDK build-tools or android.jar not found under $ANDROID_SDK" >&2
  exit 1
fi

AAPT2="$BUILD_TOOLS_DIR/aapt2"
D8="$BUILD_TOOLS_DIR/d8"
ZIPALIGN="$BUILD_TOOLS_DIR/zipalign"
APKSIGNER="$BUILD_TOOLS_DIR/apksigner"

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/gen" "$WORK_DIR/obj" "$WORK_DIR/classes" "$WORK_DIR/dex" "$WORK_DIR/compiled-res" "$OUT_DIR"

# 1. Compile Android XML resources with aapt2
find "$APP_DIR/res" -type f | while read -r res_file; do
  "$AAPT2" compile "$res_file" -o "$WORK_DIR/compiled-res/"
done

# 2. Link resources + AndroidManifest.xml -> R.java + base APK
"$AAPT2" link \
  -o "$WORK_DIR/base.apk" \
  -I "$PLATFORM_JAR" \
  --manifest "$APP_DIR/AndroidManifest.xml" \
  --java "$WORK_DIR/gen" \
  --auto-add-overlay \
  "$WORK_DIR/compiled-res/"*.flat

# 3. Compile Java sources + generated R.java to Java 11 bytecode
JAVA_FILES=()
while IFS= read -r f; do JAVA_FILES+=("$f"); done < <(find "$APP_DIR/src" "$WORK_DIR/gen" -name "*.java")

"$JAVAC" \
  --release 11 \
  -classpath "$PLATFORM_JAR" \
  -d "$WORK_DIR/classes" \
  "${JAVA_FILES[@]}"

# 4. Dex classes with d8
CLASS_FILES=()
while IFS= read -r f; do CLASS_FILES+=("$f"); done < <(find "$WORK_DIR/classes" -name "*.class")

"$D8" \
  --lib "$PLATFORM_JAR" \
  --min-api 26 \
  --output "$WORK_DIR/dex" \
  "${CLASS_FILES[@]}"

# 5. Package classes.dex into APK, zipalign, and sign
cp "$WORK_DIR/base.apk" "$WORK_DIR/unaligned.apk"
(cd "$WORK_DIR/dex" && zip -qj "$WORK_DIR/unaligned.apk" classes.dex)

"$ZIPALIGN" -f -p 4 "$WORK_DIR/unaligned.apk" "$WORK_DIR/aligned.apk"

KEYSTORE="$APP_DIR/applock-monitor.keystore"
if [[ ! -f "$KEYSTORE" ]]; then
  "$KEYTOOL" -genkeypair \
    -keystore "$KEYSTORE" \
    -storepass applock123 \
    -keypass applock123 \
    -alias applockmonitor \
    -keyalg RSA \
    -keysize 2048 \
    -validity 10000 \
    -dname "CN=AppLock Monitor, O=AppLock, C=US"
fi

FINAL_APK="$OUT_DIR/AppLockMonitor.apk"
"$APKSIGNER" sign \
  --ks "$KEYSTORE" \
  --ks-pass pass:applock123 \
  --key-pass pass:applock123 \
  --ks-key-alias applockmonitor \
  --out "$FINAL_APK" \
  "$WORK_DIR/aligned.apk"

"$APKSIGNER" verify --verbose "$FINAL_APK"
rm -rf "$WORK_DIR"
echo "Built signed APK: $FINAL_APK"
