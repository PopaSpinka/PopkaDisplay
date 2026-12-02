#!/bin/sh
# Build PopkaTV, the local player, into build/player/PopkaTV.app.
#   player/build.sh            release, universal (arm64 + x86_64)
#   player/build.sh --debug    debug build for this Mac: cast log and test hooks (README, "For developers")
#   … --run                    then start it
# Needs Xcode 26 or newer (swiftc, actool). Signing: an "Apple Development" certificate from the keychain if there is
# one, else ad-hoc (runs on this Mac).
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC=$ROOT/player
OUT=$ROOT/build/player
APP=$OUT/PopkaTV.app
[ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode-beta.app ] && export DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer
DEBUG=0; RUN=0
for a in "$@"; do
  case "$a" in
    --debug) DEBUG=1 ;;
    --run) RUN=1 ;;
    *) echo "usage: player/build.sh [--debug] [--run]" >&2; exit 2 ;;
  esac
done
MIN=26.0
pkill -f "build/player/PopkaTV.app/Contents/MacOS/PopkaTV" 2>/dev/null || true   # this build only, never /Applications/PopkaTV.app
rm -rf "$APP" "$OUT/obj"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Fonts" "$OUT/obj"
if [ $DEBUG = 1 ]; then
  xcrun swiftc -Onone -g -D DEBUG -swift-version 5 -parse-as-library -module-name PopkaTV \
    -target arm64-apple-macos$MIN -o "$APP/Contents/MacOS/PopkaTV" "$SRC"/Sources/*.swift
else
  for arch in arm64 x86_64; do
    xcrun swiftc -O -swift-version 5 -parse-as-library -module-name PopkaTV \
      -target $arch-apple-macos$MIN -o "$OUT/obj/PopkaTV-$arch" "$SRC"/Sources/*.swift
  done
  lipo -create "$OUT/obj/PopkaTV-arm64" "$OUT/obj/PopkaTV-x86_64" -output "$APP/Contents/MacOS/PopkaTV"
fi
xcrun actool "$SRC/Resources/Assets.xcassets" --compile "$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target $MIN --app-icon AppIcon --output-partial-info-plist "$OUT/obj/assets.plist" >/dev/null
cp "$SRC"/Resources/Fonts/* "$APP/Contents/Resources/Fonts/"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
ID=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')
if [ -n "$ID" ]; then codesign --force --sign "$ID" "$APP" 2>&1 | grep -v "replacing existing" || true
else codesign --force --sign - "$APP"; echo "no Apple Development certificate: ad-hoc signature (this Mac only)"; fi
echo "$APP"
[ $RUN = 1 ] && open "$APP"
exit 0
