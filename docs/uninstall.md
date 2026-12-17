# Uninstall

Use the steps below if you use Whoprrr Sound or have key replacements from other apps. The current `scripts/uninstall.sh` clears all key replacements without asking and leaves Sound installed.

1. Pause audio. In **Audio → Playback**, choose **Return to standard playback** if Sound is running. Confirm your speakers or headphones are selected in macOS. Under **Driver settings**, choose **Remove driver**. If you installed Whoprrr Mic, choose **Remove driver** in **Microphone** too. Each removal briefly interrupts audio.
2. Quit Whoprrr normally so it can restore your keys. If a key stays remapped, see [troubleshooting](troubleshooting.md).
3. If you used Sound, remove its background item for your account. In Terminal, run `launchctl bootout "gui/$(id -u)/gg.tico.whopper.sound-recovery-v5"` if the job is loaded. After it stops, move these items to the Trash if present. Replace `<uid>` with the number printed by `id -u`. Leave other users’ folders alone.
   - `~/Library/LaunchAgents/gg.tico.whopper.sound-recovery-v5.plist`
   - `/Users/Shared/gg.tico.whopper.sound-recovery-v5.<uid>/`
   - Files beginning with `gg.tico.whopper.sound-guard` in `~/Library/Application Support/Whoprrr Sound Recovery/`
4. Delete `/Applications/Whoprrr.app`.
5. Delete your data: `~/Library/Application Support/Whopper` and `~/Library/Application Support/SamsungDisplayControl`.
6. Remove the *Open at login* entry if you enabled it (System Settings → General → Login Items).
7. Remove Whoprrr from Accessibility, Input Monitoring, System Audio Recording, Microphone and Camera in System Settings → Privacy & Security.
