#!/bin/zsh
# Builds a universal HAL bundle and signs it with the local identity when available.
set -euo pipefail
cd "$(dirname "$0")"
NAME=WhopperMic
SOURCE=WhopperMic/WhopperMic.c
DEFINES=()
FRAMEWORKS=(-framework CoreAudio -framework CoreFoundation)
IDENTITY="${SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
  LOCAL_IDENTITY="Whopper Local Signing"
  if security find-identity -p codesigning | grep -q "$LOCAL_IDENTITY"; then IDENTITY="$LOCAL_IDENTITY"; else IDENTITY="-"; fi
fi
if [[ "${1:-}" == sound || "${1:-}" == sound-export-test ]]; then
  NAME=WhopperSound
  DEFINES=(-DWHOPRRR_SOUND)
  if [[ "$1" == sound-export-test ]]; then
    NAME=WhopperSoundExportTest
    DEFINES+=(-DWHOPRRR_SOUND_EXPORT_TEST)
  else
    if [[ "${WHOPRRR_QA:-0}" == 1 ]]; then DEFINES+=(-DWHOPRRR_QA); fi
    FRAMEWORKS+=(-framework Security -framework SystemConfiguration)
    TEAM="${WHOPRRR_TEAM_ID:-}"
    TEAM_SUFFIX='\(([A-Z0-9]{10})\)$'
    if [[ -z "$TEAM" && "$IDENTITY" != "-" && "$IDENTITY" != "Whopper Local Signing" ]]; then
      if [[ "$IDENTITY" == "Developer ID Application: "* && "$IDENTITY" =~ "$TEAM_SUFFIX" ]]; then
        TEAM="${match[1]}"
      else
        echo "Set WHOPRRR_TEAM_ID when signing Sound with a distribution identity." >&2
        exit 1
      fi
    fi
    if [[ -n "$TEAM" ]]; then
      if [[ ! "$TEAM" =~ '^[A-Z0-9]{10}$' ]]; then
        echo "WHOPRRR_TEAM_ID must be a ten-character Apple Team ID." >&2
        exit 1
      fi
      DEFINES+=("-DWHOPRRR_TEAM_ID=\"$TEAM\"")
    fi
  fi
elif [[ "${1:-}" == probe ]]; then
  NAME=WhoprrrProbe
  SOURCE=probe/WhoprrrProbe.c
fi
OUT="${WHOPRRR_DRIVER_BUILD_DIR:-build}/$NAME.driver"
rm -rf "$OUT"; mkdir -p "$OUT/Contents/MacOS"
clang -bundle -O2 -Wall -Wextra "${DEFINES[@]}" -arch arm64 -arch x86_64 -mmacosx-version-min=14.0 \
  "${FRAMEWORKS[@]}" \
  -o "$OUT/Contents/MacOS/$NAME" "$SOURCE"
if [[ "$NAME" == WhopperSound* ]]; then
  DRIVER_ID=gg.tico.whopper.sound
  if [[ "$NAME" == WhopperSoundExportTest ]]; then DRIVER_ID+=.export-test; fi
  sed -e "s/WhopperMic/$NAME/g" -e "s/gg.tico.whopper.mic/$DRIVER_ID/g" \
    -e 's/8F4A1B2C-5D3E-4F60-9A7B-2C1D0E9F8A71/92701478-DBD2-44D8-8C47-0CBFB4022534/g' \
    WhopperMic/Info.plist > "$OUT/Contents/Info.plist"
  if [[ "$NAME" == WhopperSoundExportTest ]]; then
    /usr/libexec/PlistBuddy -c 'Set :CFPlugInFactories:92701478-DBD2-44D8-8C47-0CBFB4022534 WhopperSound_Create' "$OUT/Contents/Info.plist"
  fi
  /usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 7' "$OUT/Contents/Info.plist"
elif [[ "$NAME" == WhoprrrProbe ]]; then
  cp probe/Info.plist "$OUT/Contents/Info.plist"
else
  cp WhopperMic/Info.plist "$OUT/Contents/Info.plist"
fi
codesign --force --sign "$IDENTITY" "$OUT"
echo "Built $OUT"
