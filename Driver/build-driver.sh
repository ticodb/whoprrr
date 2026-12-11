#!/bin/zsh
# Builds a universal HAL bundle and signs it with the local identity when available.
set -euo pipefail
cd "$(dirname "$0")"
NAME=WhopperMic
SOURCE=WhopperMic/WhopperMic.c
DEFINES=()
if [[ "${1:-}" == sound ]]; then
  NAME=WhopperSound
  DEFINES=(-DWHOPRRR_SOUND)
elif [[ "${1:-}" == probe ]]; then
  NAME=WhoprrrProbe
  SOURCE=probe/WhoprrrProbe.c
fi
OUT="${WHOPRRR_DRIVER_BUILD_DIR:-build}/$NAME.driver"
rm -rf "$OUT"; mkdir -p "$OUT/Contents/MacOS"
clang -bundle -O2 -Wall -Wextra "${DEFINES[@]}" -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
  -framework CoreAudio -framework CoreFoundation \
  -o "$OUT/Contents/MacOS/$NAME" "$SOURCE"
if [[ "$NAME" == WhopperSound ]]; then
  sed -e 's/WhopperMic/WhopperSound/g' -e 's/gg.tico.whopper.mic/gg.tico.whopper.sound/g' \
    -e 's/8F4A1B2C-5D3E-4F60-9A7B-2C1D0E9F8A71/92701478-DBD2-44D8-8C47-0CBFB4022534/g' \
    WhopperMic/Info.plist > "$OUT/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 5' "$OUT/Contents/Info.plist"
elif [[ "$NAME" == WhoprrrProbe ]]; then
  cp probe/Info.plist "$OUT/Contents/Info.plist"
else
  cp WhopperMic/Info.plist "$OUT/Contents/Info.plist"
fi
IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  LOCAL_IDENTITY="Whopper Local Signing"
  if security find-identity -p codesigning | grep -q "$LOCAL_IDENTITY"; then IDENTITY="$LOCAL_IDENTITY"; else IDENTITY="-"; fi
fi
codesign --force --sign "$IDENTITY" "$OUT"
echo "Built $OUT"
