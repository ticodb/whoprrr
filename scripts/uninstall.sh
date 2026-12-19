#!/bin/zsh
# Run as the logged-in user. Only removal of a system driver needs sudo.
set -eu
root=""
id=gg.tico.whopper
domain="gui/$UID"
support="$HOME/Library/Application Support"
data="$support/Whopper"
state="$support/Whoprrr Sound Recovery/$id.sound-guard"
agents="$HOME/Library/LaunchAgents"
yes_no() {
  local answer
  read -r "answer?$1 [y/N] " && [[ "$answer" == [yY] ]]
}
die() { print -u2 -- "$1"; exit 1; }
check_path() {
  local item="$1"
  [[ "$item" == /* && "$item" != / && ! -L "$item" && "${item:A}" == "$item" ]] ||
    die "Unsafe path. No further changes made. $item"
}
remove_file() {
  check_path "$1"
  [[ -e "$1" ]] || return 0
  [[ -f "$1" && -O "$1" ]] || die "Unexpected file or owner. $1"
  rm -f -- "$1"
}
remove_directory() {
  check_path "$1"
  [[ -d "$1" && -O "$1" ]] || die "Unexpected folder or owner. $1"
  rm -rf -- "$1"
}
loaded() {
  local result=0
  launchctl print "$domain/$1" >/dev/null 2>&1 || result=$?
  case "$result" in
    0) return 0 ;;
    3|113) return 1 ;; # ESRCH / service not found
    *) die "Could not check $1. Nothing else was removed." ;;
  esac
}

# Undo only live pairs in the write-ahead record. Restore displaced pairs
# only when their source is free. Different per-keyboard tables are unsafe.
undo_keys() {
  local live replacement
  live=$(hidutil property --get UserKeyMapping) || return 1
  replacement=$(osascript -l JavaScript - "$data/hid-recovery.json" "$live" <<'JS'
ObjC.import("Foundation")
function run(args) {
    const record = JSON.parse(ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(args[0], $.NSUTF8StringEncoding, null)))
    const src = "HIDKeyboardModifierMappingSrc", dst = "HIDKeyboardModifierMappingDst"
    function pair(a, b) {
        if (![a, b].every(x => Number.isSafeInteger(x) && x >= 0)) throw Error("Invalid key")
        return {src:a, dst:b}
    }
    const before = record.before.map(x => pair(x.src, x.dst))
    const applied = record.applied.map(x => pair(x.src, x.dst))
    let live
    for (const part of args[1].split(/^[^\n]*?UserKeyMapping[ \t]*/m).slice(1)) {
        const value = part.trim()
        if (!/^\([^()]*\)$/.test(value)) throw Error("Incomplete keyboard table")
        const rows = value === "(null)" ? [] : ObjC.deepUnwrap($(value).propertyList)
        const table = rows.map(row => {
            if (Object.keys(row).length !== 2 || !/^\d+$/.test(row[src]) || !/^\d+$/.test(row[dst])) throw Error("Invalid mapping")
            return pair(Number(row[src]), Number(row[dst]))
        })
        if (live && JSON.stringify(live) !== JSON.stringify(table)) throw Error("Different keyboard tables")
        live = table
    }
    if (!live) throw Error("No keyboard table")
    const ours = live.filter(x => applied.some(y => x.src === y.src && x.dst === y.dst))
    if (!ours.length) return ""
    const kept = live.filter(x => !ours.includes(x))
    const restore = before.filter(x => ours.some(y => y.src === x.src) && !kept.some(y => y.src === x.src))
    return JSON.stringify({UserKeyMapping:kept.concat(restore).map(x => ({[src]:x.src, [dst]:x.dst}))})
}
JS
  ) || return 1
  [[ -n "$replacement" ]] || return 0
  [[ "$(hidutil property --get UserKeyMapping)" == "$live" ]] || return 1
  hidutil property --set "$replacement" >/dev/null
}

[[ "$UID" != 0 && "$HOME" != / && -d "$HOME" && -O "$HOME" ]] || die "Run this as your Mac account, without sudo."
check_path "$HOME"
echo "Whoprrr uninstaller"
echo "Pause playback, return to standard playback and quit Whoprrr before continuing."
if pgrep -x -u "$UID" Whoprrr >/dev/null; then die "Quit Whoprrr first, then run this again."; fi
labels=("$id.sound-guard")
helpers=()
for version in {1..6}; do
  label="$id.sound-recovery-v$version"
  labels+=("$label")
  if (( version <= 2 )); then helpers+=("$state.v$version")
  else helpers+=("$root/Users/Shared/$label.$UID"); fi
done
if yes_no "Stop Whoprrr Sound recovery and remove its login jobs?"; then
  for label in "${labels[@]}"; do
    if loaded "$label"; then
      launchctl bootout "$domain/$label" || die "Could not stop $label."
      if loaded "$label"; then die "$label is still running."; fi
    fi
  done
  if pgrep -x -u "$UID" Whoprrr >/dev/null; then die "Quit Whoprrr and run this again."; fi
  for label in "${labels[@]}"; do remove_file "$agents/$label.plist"; done
  if yes_no "Delete the Sound recovery programs for this account?"; then
    for folder in "${helpers[@]}"; do
      check_path "$folder"
      [[ -d "$folder" ]] || continue
      [[ -O "$folder" ]] || die "Unexpected owner. $folder"
      remove_file "$folder/WhoprrrSoundGuard"
      rmdir "$folder" 2>/dev/null || true
    done
  fi
  if yes_no "Delete saved Sound recovery state for this account?"; then
    for suffix in lease ready lock quit; do remove_file "$state.$suffix"; done
  fi
else
  echo "Recovery can reopen Whoprrr. Stopping here."
  exit 0
fi
check_path "$data/hid-recovery.json"
if [[ -f "$data/hid-recovery.json" ]] && yes_no "Undo key replacements recorded by Whoprrr?"; then
  if undo_keys; then remove_file "$data/hid-recovery.json"
  else echo "Could not safely undo key replacements. Left them alone."; fi
fi
for driver in Sound Mic; do
  bundle="$root/Library/Audio/Plug-Ins/HAL/Whopper$driver.driver"
  check_path "$bundle"
  if [[ -d "$bundle" ]] && yes_no "Remove the Whoprrr $driver driver? This needs your password and briefly stops audio."; then
    check_path "$bundle"
    sudo rm -rf -- "$bundle"
    sudo killall coreaudiod
  fi
done
app="$root/Applications/Whoprrr.app"
check_path "$app"
if [[ -d "$app" ]] && yes_no "Move Whoprrr to the Trash?"; then
  check_path "$app"
  osascript -e 'on run argv' -e 'tell application "Finder" to delete POSIX file (item 1 of argv)' -e 'end run' "$app" >/dev/null
fi
if [[ -d "$data" ]] && yes_no "Delete Whoprrr data, including rules, recipes, key recovery records and clipboard history?"; then
  remove_directory "$data"
fi
display="$support/SamsungDisplayControl"
if [[ -d "$display" ]] && yes_no "Delete your saved display presets?"; then remove_directory "$display"; fi
if yes_no "Delete Whoprrr preferences?"; then defaults delete "$id" >/dev/null 2>&1 || true; fi
echo "Done. Remove permission entries in System Settings → Privacy & Security."
