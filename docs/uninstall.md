# Uninstall

1. Pause playback. In **Audio → Playback**, choose **Return to standard playback** if Sound is running. Check that macOS shows your speakers or headphones as the output. If Playback is paused, stop audio in each app before choosing **Continue at Mac volume**.
2. Turn off **Open Whoprrr at login** if you enabled it. Quit Whoprrr normally so it can restore your keys.
3. From the Whoprrr source folder, run `zsh scripts/uninstall.sh` in Terminal as your Mac account. Type **y** and press Return to approve a step. Press Return to skip it. The script stops if you decline to remove the login jobs or if a job won’t stop.
4. Remove Whoprrr from **System Settings → General → Login Items & Extensions** and **Privacy & Security**. Check Accessibility, Input Monitoring, System Audio Recording, Microphone and Camera.

The script asks about the following items.

- Sound login jobs and their files in `~/Library/LaunchAgents`. It checks the original Sound job and versions 1 through 6 before deleting any files.
- Recovery programs for your account in `/Users/Shared` and older copies in `~/Library/Application Support/Whoprrr Sound Recovery`. A separate prompt covers the saved output and volume information in that folder.
- Key replacements left after a crash. The script uses Whoprrr’s saved record to undo matching replacements and restore the keys they displaced. It leaves other replacements alone. If the record is missing or the keyboards disagree, it leaves your keys unchanged. Keep your app data if you need the record for [troubleshooting](troubleshooting.md).
- The Sound and Mic drivers in `/Library/Audio/Plug-Ins/HAL`. Each removal asks separately and briefly interrupts audio for the whole Mac.
- The app in Applications, your rules, recipes and clipboard history in `~/Library/Application Support/Whopper`, display presets in `~/Library/Application Support/SamsungDisplayControl`, and preferences.

If you don’t have the source folder, you can remove the drivers before quitting. Choose **Remove driver** in **Audio → Playback → Driver settings** and in **Microphone**. Moving the app to the Trash alone leaves the background item and your saved data in place.
