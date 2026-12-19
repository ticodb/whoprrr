#!/bin/zsh
# Builds build/Whoprrr.app (arm64, menu bar only). QA also uses release optimization.
# Set WHOPRRR_QA_DEBUG=1 with WHOPRRR_QA=1 for the debug fixture runner.
#
# Signing, chosen by SIGN_IDENTITY:
#   unset            the local identity "Whopper Local Signing" if it exists (scripts/make-signing-identity.sh), else ad-hoc.
#                    A stable identity keeps Accessibility / Input Monitoring grants across rebuilds; ad-hoc does not.
#   "-"              ad-hoc (what public beta zips use; macOS asks again for permissions after each update).
#   "Developer ID Application: Name (TEAMID)"   a real certificate: hardened runtime + timestamp, ready to notarize.
set -euo pipefail
cd "$(dirname "$0")/.."
LOCAL_IDENTITY="Whopper Local Signing"
VERSION="$(cat VERSION)"
LABEL="${RELEASE_LABEL-beta 28}"
CONFIG=release
APP_NAME=Whoprrr
BUNDLE_ID=gg.tico.whopper
QA=false
MIXER=true
SOUND=true
if [[ "${WHOPRRR_QA:-0}" == 1 ]]; then
  if [[ "${WHOPRRR_QA_DEBUG:-0}" == 1 ]]; then CONFIG=debug; fi
  APP_NAME="Whoprrr Beta QA"
  BUNDLE_ID=gg.tico.whopper.qa.beta
  LABEL="1.0 beta QA"
  QA=true
  if [[ "${WHOPRRR_SOUND_QA:-0}" == 1 ]]; then
    APP_NAME="Whoprrr Sound QA"
    BUNDLE_ID=gg.tico.whopper.qa.sound
    LABEL="Sound QA"
  elif [[ "${WHOPRRR_CALL_QA:-0}" == 1 ]]; then
    APP_NAME="Whoprrr Call QA"
    BUNDLE_ID=gg.tico.whopper.qa.call
    LABEL="Call QA"
  elif [[ "${WHOPRRR_NOTIFY_QA:-0}" == 1 ]]; then
    APP_NAME="Whoprrr Notify QA 2"
    BUNDLE_ID=gg.tico.whopper.qa.notify2
    LABEL="Notify QA 2"
  elif [[ "${WHOPRRR_REBUILD_QA:-0}" == 1 ]]; then
    APP_NAME="Whoprrr Rebuild QA"
    BUNDLE_ID=gg.tico.whopper.qa.rebuild
    LABEL="Rebuild QA"
  fi
fi
if [[ "${WHOPRRR_EQ_ONLY:-0}" == 1 ]]; then MIXER=false; SOUND=false; fi
BUILD="${BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
SIGN="${SIGN_IDENTITY-}"
# Sparkle (automatic updates). The public EdDSA key is safe to commit; the private key lives only in the
# login Keychain of the machine that publishes releases (Sparkle's generate_keys). Override for a rotated key.
SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-WSpaAANVXwS41b7h8DzlmD/8HTZzcN8O0aisoEaXfmA=}"
SPARKLE_FEED_URL="${SPARKLE_FEED_URL:-https://whoprrr.app/mac/appcast.xml}"
if [[ -z "$SIGN" ]]; then
  if security find-identity -p codesigning 2>/dev/null | grep -q "$LOCAL_IDENTITY"; then SIGN="$LOCAL_IDENTITY"; else SIGN="-"; fi
fi

# SwiftPM can add absolute build-machine search paths in addition to the system Swift runtime.
# Remove those before signing so dyld finds bundled frameworks on Macs without Xcode.
remove_build_rpaths() {
  local binary="$1" rpath
  while IFS= read -r rpath; do
    case "$rpath" in
      /usr/lib/swift|/usr/lib/swift/*) ;;
      /*) install_name_tool -delete_rpath "$rpath" "$binary" ;;
    esac
  done < <(otool -l "$binary" | awk '
    $1 == "cmd" && $2 == "LC_RPATH" { nextIsPath = 1; next }
    nextIsPath && $1 == "path" {
      sub(/^[[:space:]]*path[[:space:]]+/, "")
      sub(/ \(offset [0-9]+\)$/, "")
      print
      nextIsPath = 0
    }
  ')
}

swift build -c "$CONFIG" --product Whopper
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Whopper"
APP="${WHOPRRR_BUILD_DIR:-build}/$APP_NAME.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Whoprrr"
remove_build_rpaths "$APP/Contents/MacOS/Whoprrr"
# Sparkle.framework from the SwiftPM artifact, embedded with symlinks intact; the binary finds it via an rpath.
SPARKLE_FW="$(find .build/artifacts -maxdepth 6 -path '*macos-arm64_x86_64/Sparkle.framework' -type d | head -1)"
[[ -d "$SPARKLE_FW" ]] || { echo "Sparkle.framework not found: run 'swift package resolve'" >&2; exit 1; }
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_FW" "$APP/Contents/Frameworks/Sparkle.framework"
otool -l "$APP/Contents/MacOS/Whoprrr" | grep -q "@executable_path/../Frameworks" \
  || install_name_tool -add_rpath "@executable_path/../Frameworks" "$APP/Contents/MacOS/Whoprrr"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleExecutable</key><string>Whoprrr</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD}</string>
  <key>WhoprrrReleaseLabel</key><string>${LABEL}</string>
  <key>WhoprrrQA</key><${QA}/>
  <key>WhoprrrSoundEnabled</key><${SOUND}/>
  <key>WhoprrrMixerEnabled</key><${MIXER}/>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHumanReadableCopyright</key><string>Copyright © 2026 Tico Ituarte. MIT License.</string>
  <key>NSCameraUsageDescription</key><string>Whoprrr uses a camera that sees both screens to match their brightness and color. Frames are analysed locally and never saved or sent anywhere.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Whoprrr captures the system sound so its equalizer and effects can process it. Audio is processed live and never recorded or sent anywhere.</string>
  <key>NSMicrophoneUsageDescription</key><string>Whoprrr Mic opens your microphone when an app uses the virtual mic or when you test it in setup. Whoprrr processes the audio on this Mac and does not upload it.</string>
  <key>NSCameraUseContinuityCameraDeviceType</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleURLTypes</key><array><dict>
    <key>CFBundleURLName</key><string>gg.tico.whopper.activation</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>CFBundleURLSchemes</key><array><string>whoprrr</string></array>
  </dict></array>
  <key>NSLocalNetworkUsageDescription</key><string>Whoprrr looks for Android TVs on your network when you choose Add a TV.</string>
  <key>NSBonjourServices</key><array><string>_androidtvremote2._tcp</string></array>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeName</key><string>Whoprrr shared setup</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Owner</string>
    <key>LSItemContentTypes</key><array><string>gg.tico.whoprrr.setup</string></array>
  </dict><dict>
    <key>CFBundleTypeName</key><string>Whoprrr backup</string>
    <key>CFBundleTypeRole</key><string>Viewer</string>
    <key>LSHandlerRank</key><string>Owner</string>
    <key>LSItemContentTypes</key><array><string>gg.tico.whoprrr.backup</string></array>
  </dict></array>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>gg.tico.whoprrr.setup</string>
    <key>UTTypeDescription</key><string>Whoprrr shared setup</string>
    <key>UTTypeConformsTo</key><array><string>public.json</string></array>
    <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>whoprrr-setup</string></array></dict>
  </dict><dict>
    <key>UTTypeIdentifier</key><string>gg.tico.whoprrr.backup</string>
    <key>UTTypeDescription</key><string>Whoprrr backup</string>
    <key>UTTypeConformsTo</key><array><string>public.json</string></array>
    <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>whoprrr-backup</string></array></dict>
  </dict></array>
  <key>SUFeedURL</key><string>${SPARKLE_FEED_URL}</string>
  <key>SUPublicEDKey</key><string>${SPARKLE_PUBLIC_KEY}</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUScheduledCheckInterval</key><integer>86400</integer>
</dict></plist>
PLIST

if [[ "$QA" == true ]]; then
  # Recognize file extensions in open panels while leaving Finder's handlers to production.
  /usr/libexec/PlistBuddy -c "Copy :UTExportedTypeDeclarations :UTImportedTypeDeclarations" "$APP/Contents/Info.plist"
  for key in CFBundleURLTypes CFBundleDocumentTypes UTExportedTypeDeclarations SUFeedURL SUPublicEDKey SUEnableAutomaticChecks SUScheduledCheckInterval; do
    /usr/libexec/PlistBuddy -c "Delete :$key" "$APP/Contents/Info.plist"
  done
fi

# Virtual microphone driver, embedded so the app can install it on request.
if [[ "${WHOPRRR_REUSE_DRIVERS:-0}" != 1 ]]; then
  ./Driver/build-driver.sh >/dev/null
fi
cp -R "${WHOPRRR_DRIVER_BUILD_DIR:-Driver/build}/WhopperMic.driver" "$APP/Contents/Resources/"

if [[ "$SOUND" == true ]]; then
  if [[ "${WHOPRRR_REUSE_DRIVERS:-0}" != 1 ]]; then
    SIGN_IDENTITY="$SIGN" ./Driver/build-driver.sh sound >/dev/null
  fi
  SOUND_DRIVER="${WHOPRRR_DRIVER_BUILD_DIR:-Driver/build}/WhopperSound.driver"
  if [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SOUND_DRIVER/Contents/Info.plist")" != gg.tico.whopper.sound ]]; then
    echo "Refusing to bundle a non-production Sound driver." >&2
    exit 1
  fi
  if [[ "$QA" == false ]] && grep -aFq 'gg.tico.whopper.qa.' "$SOUND_DRIVER/Contents/MacOS/WhopperSound"; then
    echo "Refusing to bundle a QA Sound driver in a public build." >&2
    exit 1
  fi
  SOUND_DRIVER_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$SOUND_DRIVER/Contents/Info.plist")"
  if [[ "$SOUND_DRIVER_VERSION" != <-> ]] || (( SOUND_DRIVER_VERSION < 7 )); then
    echo "Whoprrr Sound needs driver v7 or newer. Rebuild the Sound driver before bundling it." >&2
    exit 1
  fi
  cp -R "$SOUND_DRIVER" "$APP/Contents/Resources/"
  swift build -c "$CONFIG" --product audioprobe
  mkdir -p "$APP/Contents/Helpers"
  cp "$(dirname "$BIN")/audioprobe" "$APP/Contents/Helpers/WhoprrrSoundGuard"
  remove_build_rpaths "$APP/Contents/Helpers/WhoprrrSoundGuard"
  # Keep the old plist available to SMAppService.unregister() during migration.
  mkdir -p "$APP/Contents/Library/LaunchAgents"
  GUARD_LABEL="$BUNDLE_ID.sound-guard"
  cat > "$APP/Contents/Library/LaunchAgents/$GUARD_LABEL.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$GUARD_LABEL</string>
  <key>BundleProgram</key><string>Contents/Helpers/WhoprrrSoundGuard</string>
  <key>ProgramArguments</key><array>
    <string>WhoprrrSoundGuard</string><string>sound-guard-agent</string><string>$GUARD_LABEL</string>
  </array>
  <key>ProcessType</key><string>Background</string>
</dict></plist>
PLIST
fi

# Sparkle's nested code, signed inside-out (XPC services, Autoupdate, Updater.app, then the framework) with the
# same identity as the app. A real identity also gets the hardened runtime and a timestamp.
SPK="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
if [[ "$SIGN" == "-" || "$SIGN" == "$LOCAL_IDENTITY" ]]; then SPK_OPTS=(); else SPK_OPTS=(--options runtime --timestamp); fi
if [[ "$SOUND" == true ]]; then
  codesign --force "${SPK_OPTS[@]}" --sign "$SIGN" "$APP/Contents/Resources/WhopperSound.driver" >/dev/null
  codesign --force "${SPK_OPTS[@]}" --sign "$SIGN" --identifier "$GUARD_LABEL" "$APP/Contents/Helpers/WhoprrrSoundGuard" >/dev/null
fi
for part in "$SPK/XPCServices/Installer.xpc" "$SPK/XPCServices/Downloader.xpc"; do
  codesign --force "${SPK_OPTS[@]}" --preserve-metadata=entitlements --sign "$SIGN" "$part" >/dev/null
done
codesign --force "${SPK_OPTS[@]}" --sign "$SIGN" "$SPK/Autoupdate" >/dev/null
codesign --force "${SPK_OPTS[@]}" --sign "$SIGN" "$SPK/Updater.app" >/dev/null
codesign --force "${SPK_OPTS[@]}" --sign "$SIGN" "$APP/Contents/Frameworks/Sparkle.framework" >/dev/null

if [[ "$SIGN" == "-" || "$SIGN" == "$LOCAL_IDENTITY" ]]; then
  codesign --force --sign "$SIGN" "$APP/Contents/Resources/WhopperMic.driver" >/dev/null 2>&1
  codesign --force --sign "$SIGN" "$APP" >/dev/null
  if [[ "$SIGN" == "-" ]]; then echo "Signed ad-hoc: macOS will re-ask for permissions after every update." >&2; else echo "Signed with stable local identity: $SIGN"; fi
else
  codesign --force --options runtime --timestamp --sign "$SIGN" "$APP/Contents/Resources/WhopperMic.driver" >/dev/null
  codesign --force --options runtime --timestamp --entitlements Resources/Whoprrr.entitlements --sign "$SIGN" "$APP" >/dev/null
  echo "Signed for distribution: $SIGN (notarize next: see docs/releasing.md)"
fi
codesign --verify --deep --strict "$APP"
echo "Built: $APP  (version ${VERSION} ${LABEL}, build ${BUILD})"
