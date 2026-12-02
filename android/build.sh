#!/bin/bash
# PopkaDisplay для планшета — сборка APK без Gradle и без скачиваний: javac → d8 → aapt2 → zipalign → apksigner из
# Android SDK на Mac (brew android-commandlinetools: build-tools 35.0.0, платформа android-34; JDK 17 — openjdk@17).
# Ключ подписи — private/android (делается первой сборкой, в git не идёт; потерять — обновить поверх нельзя).
# Тексты — res/values (английский) и res/values-ru (русский): язык — по системе планшета.
#
#   android/build.sh            → build/android/PopkaDisplay.apk (отладочная: debuggable — для tools/tablet)
#   android/build.sh release    → build/android/PopkaDisplay-<версия>.apk (для выпуска: не debuggable)
# Ключ у обеих один — одна ставится поверх другой, данные приложения (сопряжение) остаются.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
SDK="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}"
BT="$SDK/build-tools/35.0.0"
JAR="$SDK/platforms/android-34/android.jar"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17}"
export PATH="$JAVA_HOME/bin:$PATH"
OUT="$ROOT/build/android"
KEYS="$ROOT/private/android"

if [ ! -s "$KEYS/release.jks" ]; then
    mkdir -p "$KEYS"; chmod 700 "$KEYS"
    (umask 077; openssl rand -hex 24 > "$KEYS/keystore.pass")
    keytool -genkeypair -keystore "$KEYS/release.jks" -storetype PKCS12 -alias popka -keyalg EC -groupname secp256r1 \
        -validity 36500 -dname "CN=PopkaDisplay" -storepass:file "$KEYS/keystore.pass" >/dev/null 2>&1
    chmod 600 "$KEYS/release.jks"
fi

# версия выпуска — здесь; номер (versionCode) — число коммитов: растёт с каждым, ставится поверх прежнего
VERSION=1.0.0
RELEASE=0; [ "${1:-}" = release ] && RELEASE=1
CODE=$(git -C "$ROOT" rev-list --count HEAD)
if [ $RELEASE = 1 ]; then NAME=$VERSION; DEBUG=; APK=PopkaDisplay-$VERSION.apk
else NAME="$VERSION-dev+$(git -C "$ROOT" rev-parse --short HEAD)"; DEBUG=--debug-mode; APK=PopkaDisplay.apk; fi
rm -rf "$OUT/classes" "$OUT/dex" "$OUT/gen" "$OUT/assets" "$OUT/$APK"   # прочие APK (выпуск, отладочная) — остаются
mkdir -p "$OUT/classes" "$OUT/dex" "$OUT/gen"
# шрифты часов заставки — Google Sans Flex и Google Sans (OFL), те же, что у часов Pi; в git не идут — downloads/fonts
# (tools/tablet fonts берёт их с Pi); нет — заставка системным шрифтом
mkdir -p "$OUT/assets/fonts"
cp "$ROOT/downloads/fonts/GoogleSansFlex[ROND,opsz,slnt,wdth,wght].ttf" "$OUT/assets/fonts/GoogleSansFlex.ttf" 2>/dev/null || true
cp "$ROOT/downloads/fonts/GoogleSans[GRAD,opsz,wght].ttf" "$OUT/assets/fonts/GoogleSans.ttf" 2>/dev/null || true
cp "$ROOT"/downloads/fonts/OFL-GoogleSans*.txt "$OUT/assets/fonts/" 2>/dev/null || true   # лицензия OFL — вместе со шрифтом
"$BT/aapt2" compile --dir "$HERE/res" -o "$OUT/res.zip"
# ресурсы — первыми: aapt2 пишет R.java (R.string.…), его берёт javac
"$BT/aapt2" link -o "$OUT/base.apk" -I "$JAR" --manifest "$HERE/AndroidManifest.xml" --min-sdk-version 29 \
    --target-sdk-version 34 --version-code "$CODE" --version-name "$NAME" $DEBUG --java "$OUT/gen" \
    -A "$OUT/assets" "$OUT/res.zip"
# лямбды: LambdaMetafactory в android.jar нет — заглушки из build-tools, d8 разворачивает лямбды сам
javac -source 8 -target 8 -bootclasspath "$JAR" -classpath "$BT/core-lambda-stubs.jar" -encoding UTF-8 -Xlint:-options \
    -d "$OUT/classes" $(find "$HERE/src" "$OUT/gen" -name '*.java')
"$BT/d8" --release --min-api 29 --lib "$JAR" --output "$OUT/dex" $(find "$OUT/classes" -name '*.class')
(cd "$OUT/dex" && zip -q -j "$OUT/base.apk" classes.dex)
"$BT/zipalign" -P 16 -f 4 "$OUT/base.apk" "$OUT/aligned.apk"
"$BT/apksigner" sign --ks "$KEYS/release.jks" --ks-pass "file:$KEYS/keystore.pass" --out "$OUT/$APK" \
    "$OUT/aligned.apk"
rm -f "$OUT/$APK.idsig"
echo "собрано: build/android/$APK ($NAME, номер $CODE, $(du -h "$OUT/$APK" | cut -f1 | tr -d ' '))"
