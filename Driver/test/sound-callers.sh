#!/bin/zsh
# Inspect both signed drivers offline. Never load the bundles into Core Audio.
set -eu
cd "${0:A:h:h}"
scratch=$(mktemp -d "${TMPDIR:?}/sound-callers.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
export SIGN_IDENTITY=- WHOPRRR_DRIVER_BUILD_DIR="$scratch"
binary="$scratch/WhopperSound.driver/Contents/MacOS/WhopperSound"
for qa in 0 1; do
  WHOPRRR_QA="$qa" ./build-driver.sh sound
  grep -aFq 'identifier "gg.tico.whopper"' "$binary"
  grep -aFq 'identifier "gg.tico.whopper.sound-guard"' "$binary"
  if (( qa )); then
    for name in beta sound call notify2 rebuild; do
      grep -aFq "identifier \"gg.tico.whopper.qa.$name\"" "$binary"
      grep -aFq "identifier \"gg.tico.whopper.qa.$name.sound-guard\"" "$binary"
    done
  elif grep -aFq 'gg.tico.whopper.qa.' "$binary"; then
    echo "QA caller found in public Sound driver" >&2
    exit 1
  fi
done
echo "Public and QA Sound callers passed"
