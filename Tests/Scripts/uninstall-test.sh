#!/bin/zsh
# Exercise only a sandbox copy. There is no root override in the real uninstaller.
set -eu
source_script="${0:A:h:h:h}/scripts/uninstall.sh"
scratch=$(mktemp -d "${TMPDIR:?}/whoprrr-uninstall.XXXXXXXX")
scratch=${scratch:A}
trap 'rm -rf -- "$scratch"' EXIT
grep -qx 'root=""' "$source_script"
cat > "$scratch/test" <<'STUBS'
set -eu
export HOME="$sandbox/home"
export PATH="$sandbox/empty"
pgrep() { return 1; }
launchctl() {
  echo "$*" >> "$sandbox/log"
  if [[ "$1" == print ]]; then [[ -f "$sandbox/${2:t}" ]] || return 113
  elif [[ "$1" == bootout && ! -f "$sandbox/fail" ]]; then /bin/rm -- "$sandbox/${2:t}"
  else return 1; fi
}
hidutil() {
  if [[ "$2" == --get ]]; then /bin/cat "$sandbox/live"
  else print -r -- "$3" >> "$sandbox/writes"; fi
}
osascript() {
  if [[ "$1" == -l && "$2" == JavaScript ]]; then /usr/bin/osascript "$@"
  else print -r -- "$*" >> "$sandbox/log"; fi
}
rm() {
  [[ "${@: -1}" == "$sandbox"/* && ! -e "$sandbox/gg.tico.whopper.sound-recovery-v5" ]] || exit 91
  /bin/rm "$@"
}
rmdir() { [[ "$1" == "$sandbox"/* ]] || exit 92; /bin/rmdir "$1"; }
sudo() {
  case "$1" in
    rm) shift; rm "$@" ;;
    killall) echo "simulated restart" >> "$sandbox/log" ;;
    *) exit 93 ;;
  esac
}
defaults() { print -r -- "$*" >> "$sandbox/log"; }
STUBS
sed 's/^root=""$/root="$sandbox"/' "$source_script" >> "$scratch/test"
export sandbox="$scratch/root"
base="$sandbox/home/Library"
state="$base/Application Support/Whoprrr Sound Recovery/gg.tico.whopper.sound-guard"
keys="$base/Application Support/Whopper/hid-recovery.json"
drivers="$sandbox/Library/Audio/Plug-Ins/HAL"
mkdir -p "$sandbox/empty" "$base/LaunchAgents" "${keys:h}" "${state:h}" "$drivers"/Whopper{Sound,Mic}.driver
touch "$state".{lease,lock,ready,quit} "$state.keep" "$sandbox/fail"
for v in {1..6}; do
  label="gg.tico.whopper.sound-recovery-v$v"
  touch "$base/LaunchAgents/$label.plist" "$sandbox/$label"
  if (( v <= 2 )); then dir="$state.v$v"; else dir="$sandbox/Users/Shared/$label.$UID"; fi
  mkdir -p "$dir"; touch "$dir/WhoprrrSoundGuard"
done
touch "$dir/unrelated"
echo '{"before":[{"src":42,"dst":23}],"applied":[{"src":42,"dst":99}]}' > "$keys"
echo '1 UserKeyMapping ({ HIDKeyboardModifierMappingSrc = 42; HIDKeyboardModifierMappingDst = 99; }, { HIDKeyboardModifierMappingSrc = 4; HIDKeyboardModifierMappingDst = 5; })' > "$sandbox/live"
run_fake() { /bin/zsh -f "$scratch/test" <<< "$1" >/dev/null; }
run_fake n
[[ -f "$keys" && ! -f "$sandbox/writes" && -d "$drivers/WhopperSound.driver" ]]
if run_fake y; then exit 1; fi
[[ -f "$state.lease" && -f "$dir/WhoprrrSoundGuard" ]]
rm "$sandbox/fail"
run_fake $'y\ny\ny\nn\ny\ny\nn\nn'
[[ -f "$keys" && ! -f "$sandbox/writes" && -f "$dir/unrelated" && -f "$state.keep" ]]
[[ ! -e "$state.lease" && ! -e "$state.lock" && ! -e "$state.ready" && ! -e "$state.quit" && ! -d "$drivers/WhopperSound.driver" && ! -d "$drivers/WhopperMic.driver" ]]
[[ "$(grep -c '^bootout ' "$sandbox/log")" == 7 ]]
[[ -z "$(find "$base" "$sandbox/Users" \( -name '*.plist' -o -name WhoprrrSoundGuard \) -print)" ]]
echo '2 UserKeyMapping (null)' >> "$sandbox/live"
run_fake $'y\nn\nn\ny\nn\nn'
[[ -f "$keys" && ! -f "$sandbox/writes" ]]
sed -i '' '2d' "$sandbox/live"
run_fake $'y\nn\nn\ny\nn\nn'
[[ ! -e "$keys" ]]
grep -q 'MappingSrc":4,"HIDKeyboardModifierMappingDst":5' "$sandbox/writes"
grep -q 'MappingSrc":42,"HIDKeyboardModifierMappingDst":23' "$sandbox/writes"
if grep -q '99' "$sandbox/writes"; then exit 1; fi
run_fake $'y\ny\ny\nn\nn'
mkdir "$sandbox/foreign"
touch "$sandbox/foreign/WhoprrrSoundGuard"
ln -s "$sandbox/foreign" "$sandbox/Users/Shared/gg.tico.whopper.sound-recovery-v3.$UID"
if run_fake $'y\ny'; then exit 1; fi
[[ -f "$sandbox/foreign/WhoprrrSoundGuard" ]]
echo "Uninstall sandbox checks passed"
