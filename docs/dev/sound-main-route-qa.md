# Whoprrr Sound live QA

The PM runs the live checks and gives the owner a heads-up before tones or interruptions. The owner provides administrator approval for driver installs and Core Audio restarts. Use the ad hoc `~/Applications/Whoprrr Sound QA.app`. Its bundle ID is `gg.tico.whopper.qa.sound`. The app reads `~/Library/Application Support/Whoprrr Sound QA/audio.json`. Leave beta 27 at `/Applications/Whoprrr.app` and quit it before starting QA.

## Stage 1 proofs for Sound playback without the microphone indicator

The PM runs these proofs. Give the owner a heads-up before playing the tone and get administrator approval for the probe install and Core Audio restart. From the repo root, build both proof tools.

```sh
zsh Driver/build-driver.sh probe
swift build -c release --product audioprobe
```

### Proof 0 — Direct physical output

Keep the listening volume low. Use `list` to find the exact output UIDs of a duplex USB interface or headset and the Xiaomi speaker. Run the tone once per device and look for an audioprobe microphone attribution in Control Center while each tone is playing.

```sh
.build/release/audioprobe list
.build/release/audioprobe output-only '<duplex-output-uid>' --seconds 20 --level -50
.build/release/audioprobe output-only '<xiaomi-output-uid>' --seconds 20 --level -50
/usr/bin/log show --last 5m --info --predicate 'process == "ControlCenter" AND process != "log" AND eventMessage CONTAINS[c] "active attributions"'
```

Pass when both tones render and neither adds a microphone attribution for audioprobe. The duplex run must report at least one input stream and an all-off stream-usage result of OSStatus 0. Some duplex drivers still supply input buffer pointers. The probe counts these and plays the tone without reading their contents. An output-only device skips the stream-usage write. The probe has its own identity, so repeat the attribution check with Whoprrr itself in Stage 2.

### Proof 1 — Shared memory from the HAL plug-in

Return to standard playback on a physical output before installing the probe. This block starts the read-only reader before restarting Core Audio so it can attach within the 30-second window. Audio will briefly drop. Run the block as the normal user so only the install and restart commands run with administrator privileges.

```sh
(
  set -e
  probe="/Library/Audio/Plug-Ins/HAL/WhoprrrProbe.driver"
  sudo -v
  sudo -n test ! -e "$probe"
  sudo -n ditto Driver/build/WhoprrrProbe.driver "$probe"
  sudo -n chown -R root:wheel "$probe"
  sudo -n chmod -R go-w "$probe"
  .build/release/audioprobe shm-probe --seconds 40 &
  reader=$!
  sudo -n killall coreaudiod
  .build/release/audioprobe list
  wait "$reader"
)
/usr/bin/log show --last 5m --predicate 'subsystem == "gg.tico.whopper.probe" AND process != "log"'
```

Pass when the driver steps report errno 0, the normal user can map the object read-only, and a read-write open is denied. After the driver's unlink succeeds, a fresh read-only open must get `ENOENT` and the counter in the existing mapping must keep advancing. If setup fails before a header can be published, use the driver log to find the failing step. If Proof 1 fails, record the output and logs for the Mach-service fallback proof. Repeat Proof 1 on the oldest available supported macOS before shipping the transport.

Remove the probe at the next driver install, before that install's Core Audio restart.

```sh
sudo rm -r /Library/Audio/Plug-Ins/HAL/WhoprrrProbe.driver
```

## Stage 2 shared ring, driver 7

1. Start with beta 27’s Sound driver v3. Verify beta 28 asks for an update in **Playback → Driver settings** and leaves standard playback available. After step 0, force the QA driver-input path as in step 1. Verify playback, `readback=driverInput` and this line in Playback.

   > macOS shows the microphone light while Sound uses its backup path. Whoprrr isn't recording.

2. Clear the override and restart QA with driver 7. Keep Whoprrr Mic off, use the app’s normal identity, and play media. Check Control Center for microphone attribution to Whoprrr on Mac speakers, the Xiaomi speaker and a duplex USB output such as the RØDE PodMic USB. In the duplex case confirm audible output as well. Record whether any separate System Audio Recording attribution remains when an app is turned down and a mute hold is armed.
3. Confirm the panel line clears and logs show `readback=sharedRing`. Play the 100%, 8% and muted tones, including onset. Repeat on each physical output. Start and quit other media apps over five minutes, and start and end a call. Check for continuous playback, no renderer rebuild on client or call changes, and no new `sound route glitch` lines. Verify call audio bypasses effects while the main mix still uses them. Apply the driver-input renderer log in step 8 when explicitly testing the backup.
4. Repeat output switches, the restart and the crash check below. The PM runs these scenarios with the administrator approvals described above. A move to an eligible physical output keeps the ring attachment, even if the device rate changes. A Core Audio restart should log a fresh attachment and a gain-table write.
5. Compare driver input with the shared ring on driver 7 using the same output, rate, buffer size, media, effects and adjusted apps. Record CPU for the app, coreaudiod and the Core Audio driver service hosting WhopperSound. Compare measured click latency and advertised `latency_frames` and `safety_frames`. Capture `ring_delay_frames`, ring fill, epoch changes, underflow, overrun, writer gaps and resampler average and maximum nanoseconds. Take several steady-state samples on wired and Bluetooth outputs.

Use the app and driver log together. The driver emits export events from the Core Audio driver-service process.

```sh
log stream --style compact --info --predicate 'eventMessage BEGINSWITH "sound route "'
```

An attach should produce `sound route export attach`, `sound route export acknowledged`, `sound route ring attached` and a shared-ring renderer line. On replacement or stop, look for `sound route export revoked` and its reason. `sound route ring` samples a one-second window about every ten seconds during healthy playback. `sound route glitch` reports short reads, overruns, callback timing and effect failures as they occur. The `ring_fill_frames` sample is taken before rendering. With 512-frame driver and output buffers, the target is 1,280 frames plus eight frames of resampler delay. Judge the fill over several cycles.

A distribution driver checks the console user and valid signing identity against the app/helper allowlist and the compiled Apple Team ID. Set `WHOPRRR_TEAM_ID` explicitly when using a certificate hash. A named Developer ID Application identity supplies it automatically. Local and ad hoc builds check the console user and listed identifier. A process of the same user can sign itself with that identifier, and the check receives a PID without an audit token. Both builds of driver 7 allow `gg.tico.whopper.sound-guard`. Only the QA build (`WHOPRRR_QA=1`) also accepts the QA identifiers. Reinstall the matching driver when moving between QA and public builds, even if both say v7. Repeat the production attach and indicator checks on the oldest supported macOS available.

## 0. Prepare and install Sound v7

1. Select a physical stereo output in macOS Sound settings. Note the current input and alert output. Quit beta 27 and any QA copies. Keep the physical listening volume low. The owner runs this block with administrator access. It saves the installed Sound v3 and installs the QA app's embedded Sound v7. Leave Whoprrr Mic v3 in place.

   ```sh
   (
     set -e
     installed="/Library/Audio/Plug-Ins/HAL/WhopperSound.driver"
     backup="$HOME/.t3/scratch/whoprrr-sound-v3-live-backup/WhopperSound.driver"
     source_driver="$HOME/Applications/Whoprrr Sound QA.app/Contents/Resources/WhopperSound.driver"
     test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$installed/Contents/Info.plist")" = 3
     test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$source_driver/Contents/Info.plist")" = 7
     test ! -e "$backup"
     mkdir -p "$(dirname "$backup")"
     sudo ditto "$installed" "$backup"
     sudo rm -r "$installed"
     sudo ditto "$source_driver" "$installed"
     sudo chown -R root:wheel "$installed"
     sudo chmod -R go-w "$installed"
     sudo killall coreaudiod
   )
   ```

2. Open QA with **Audio → Playback → Use Whoprrr Sound by default** off. Compare ordinary playback and app levels to beta 27. Grant System Audio Recording in System Settings. Turn on the equalizer and play a short signal through standard playback to verify access. Leave effects and dynamics off during level measurements.
3. Open separate terminals for the playback log and the CPU check.

   ```sh
   log stream --style compact --info --predicate 'subsystem == "gg.tico.whoprrr" AND (eventMessage CONTAINS "sound route" OR eventMessage CONTAINS "build reason=" OR eventMessage CONTAINS "call bypass" OR eventMessage CONTAINS "bypass ready")'
   top -l 0 -stats pid,command,cpu | grep -E 'Whoprrr|coreaudiod'
   ```

   Each main-route reconcile queries output devices for every observed HAL process. At a 500 ms steady-state reconcile interval, 100 processes could mean about 200 property reads per second. Check CPU for both QA and coreaudiod during steady playback and switching.
4. Capture physical output at a fixed Mac volume and recorder gain. Play a steady left-channel reference in one app and a 0.100-peak right-channel test signal in a second app. Save the 100%, 8% and muted levels for each device. Use an external recorder or loopback measurement with enough resolution to see one buffer. Use 8% for each transition and repeat at mute. The nominal 8% right-channel peak is 0.008 before recorder scaling.

**Pass rule.** The turned-down signal must stay at or below the calibrated saved level from its first sample through every transition with QA active. A dip is acceptable.

### Abort rules

Stop and record the time, device, capture and relevant log lines before recovering.

| Trigger | Action |
| --- | --- |
| A peak above the saved level, or an audible muted app | Turn the Sound setting off. If it repeats, quit QA. |
| The default changes more than twice within 10 seconds without input, or Sound remains the default and silent for more than 5 seconds | Select a physical output in Control Center, then turn the Sound setting off. |
| Control Center's output list or Sound settings hangs for more than 5 seconds | With the owner's approval, run `sudo killall -9 coreaudiod`. End Bluetooth testing. If it repeats, restore v3. |
| The microphone selection changes or Whoprrr Mic stops metering RØDE | End the call and stop the calls step. |
| QA or coreaudiod stays above 20% CPU for more than 30 seconds | Stop and report the CPU readings with the route and process count. |
| Any unplanned coreaudiod crash or restart | End the session and restore v3. |

## 1. Verify driver input, then compare the QA tap

1. Quit QA and select driver input to establish the fallback baseline.

   ```sh
   defaults write gg.tico.whopper.qa.sound WhoprrrSoundReadback -string driverInput
   ```

2. Reopen QA, enable **Use Whoprrr Sound by default**, and allow its background item in **System Settings → General → Login Items & Extensions** if prompted. Retry from Playback. Confirm macOS shows Whoprrr Sound as the default media output and the input and alert output stay selected.
3. Test mute first at low physical volume with the reference playing. Repeat at 8%. Record the orange microphone indicator or any Microphone permission prompt. For latency, capture ten clicks from an A/V sync clip with simultaneous flashes and clicks. Subtract the standard playback baseline and compare the median. Record advertised latency and safety frames from the log.
4. Turn off Sound and confirm physical output resumes. Quit QA and repeat on the same device and rate with `tap` substituted for `driverInput` in the command. Look for `tap readback matched non-silent post-gain driver input` and `tap readback differed`. A mismatch is expected and uses driver input. Clear the override and use the shared ring for the remaining steps.

Expected logs include `sound route recovery agent ready`, `sound route renderer … readback=driverInput call_lane=false` or `readback=tap`, `sound route timing latency_frames=`, `sound route takeover output=`, and `sound route hand-back output=`.

### App attribution

1. Use the shared ring. Save 8% for Safari and Chrome. Quit both browsers while the independent reference plays. Start the QA helper’s read-only diagnostics in a second terminal.

   ```sh
   "$HOME/Applications/Whoprrr Sound QA.app/Contents/Helpers/WhoprrrSoundGuard" sound-diagnostics --seconds 60
   ```

2. Reopen Safari, load a page with a tone, and click play immediately when available. Repeat with an already-open tab, then repeat in Chrome. Test a muted Safari with Chrome at 8% and reverse the two settings. Keep the reference playing across the whole trial.
3. Repeat at 8% with an Electron app such as Slack or Discord and an app that uses WKWebView.
4. Match each helper PID to the diagnostics. A positive `lead_ms` means resolution preceded the first output callback. A helper that starts pending may fade upward once identified, up to its saved level. Verify the recorded peak and whether unrelated playback dipped. Log any unresolved or misattributed process and whether both browsers had different levels at the time.

Expected logs include `sound route pre-attributed app=` for a WebKit helper when the scan finds it, `sound route gain-pending client=` and `sound route gain-resolved client=` as applicable. Chrome’s prefix should resolve at registration. A default-following app opening or quitting should leave the Sound renderer running.

## 2. Switch wired outputs

1. Play both references on Mac speakers. Connect a USB stereo output, wait more than five seconds, then select it in Control Center. Confirm macOS returns to Whoprrr Sound and QA shows USB as the target. Reverse the switch and repeat from Whoprrr's output picker.
2. Select USB explicitly in a player while Sound targets Mac speakers. Verify the player uses its saved level and plays once. Switch the player back to the system default and verify its direct tap releases.
3. Run Sound on the speakers for more than five seconds with a muted app playing, then turn the Sound setting off. Verify the app stays muted during hand-back. Repeat at 8%.
4. Re-enable Sound. Select HDMI or DisplayPort and confirm Whoprrr uses standard playback. Check for a gain breach at the initial macOS switch and at Whoprrr's hand-back. Switch back to Mac speakers.

Look for `sound route hold ready` for the standing wired hold, and `sound route hand-back output=… hold=transition outcome=default confirmed` for a protected hand-back. Check that `sound route transition hold ready` comes before the switch and `sound route transition hold released … reason=standard mixer rendering` comes after the standard mixer starts rendering the held apps. With no clients to protect, hand-back reports `hold=not-needed`.

## 3. Hear unadjusted audio while another app is muted

1. On wired output, keep one saved app muted and playing. Run `say hi` in Terminal. Verify it is audible after classification and the muted app stays silent.
2. With a test endpoint, place a short controlled FaceTime test call. Verify that the other person is audible, the muted app stays silent and Whoprrr Mic remains selected. If available, test VoiceOver, Firefox media and Zoom audio under the same mute.
3. Record the levels and gain pending and resolved logs. Keep real FaceTime calls off while an app is muted until this controlled test passes. A source that stays silent after classification fails.

## 4. Restart Core Audio

1. With the owner present and a wired output selected, keep Sound as the default. Play the reference and the adjusted track. Use the saved 8% setting, then repeat with mute. Record the Sound device ID before and after if diagnostics show it.
2. With the owner’s approval, run `sudo killall -9 coreaudiod` at low physical volume. This interrupts audio on the Mac. Check that the transition hold is armed before a replacement renderer is built. Confirm Sound still owns or reclaims the default.
3. Verify the reference is audible, the adjusted app stays within its saved level, and the selected microphone stays latched. A temporary dip during the restart is acceptable. Silence after the renderer reports running fails. Switch wired outputs once in Control Center and confirm Sound reclaims the default within about 0.5 seconds. During the controlled call check, verify the call lane also recovers and bypasses effects.

If the first renderer or hold fails while devices are settling, expect `sound route fallback` and, if Sound still owns the default, a hand-back with `hold=transition` or `hold=not-needed`. Standard playback carries audio between attempts. Look for `sound route retry scheduled attempt=1 delay_ms=500`, then `sound route retry attempt=1`. Further transient failures use delays of 1000 and 2000 ms. A successful retry logs a new renderer, takeover and `sound route retry recovered attempt=`. If all three retries fail, `sound route retry exhausted` leaves the failure visible in Playback. Check that the adjusted app stays within its saved level through the fallback and takeover.

## 5. Sleep, wake and rate changes

1. Keep the two reference signals running on Mac speakers and put the Mac to sleep. Wake it and check that Sound resumes on the intended speakers, retains app levels and leaves the selected input in place. Repeat with USB connected before sleep. Save any AirPods wake check for step 7. Note any automatic default change on wake.
2. With adjusted playback running, use Audio MIDI Setup to switch an eligible wired output between 44.1 and 48 kHz. Confirm Sound follows the physical rate. Try changing Sound alone while its renderer is active and confirm the driver offers only the active rate. Restore the device’s original rate.

Expected logs include `sound route sleep` and, when macOS delivers it, `sound route wake`. Sound keeps its renderer and wired holds across sleep. Verify playback also recovers if the wake log is missing. A rate change reports the new `rate=` and updated timing. A dip during a rebuild is acceptable.

## 6. Crash recovery

1. Give the owner a heads-up. Verify that Sound is the default, the log says `readback=sharedRing`, and an adjusted source and a unity source are playing. Start the log stream described above. Find the exact app PID from its bundle path and send `kill -9` to that PID once.

   ```sh
   pgrep -fl 'Whoprrr.app/Contents/MacOS/Whoprrr$'
   kill -9 <Whoprrr-app-PID>
   ```

2. Expect `sound route recovery playing` with `readback=sharedRing`, the saved `volume_floor=` and `relaunch=requested`. Sound stays the default while the guard renders without effects. The replacement app's attach revokes the guard's reader. Look for `sound route export revoked`, `sound route recovery stopped reason=ring revoked`, and `sound route takeover ... inherited_default=true` from the new app PID. Check for continuous or briefly dipped audio at the saved level, no overlap, and no microphone or System Audio Recording attribution to the guard.
3. If output-only playback is unavailable, expect `sound route recovery waiting` with a reason such as `property missing`, an attach or layout error, or `gainTableUnavailable`. Sound remains selected while the app relaunches. A fresh renderer lease produces `sound route recovery agent ready protocol=6`. After five seconds, only a dead owner permits the guard to switch. With no adjustments it switches directly. For positive reductions it must save the original controls and confirm the lowest saved level on every channel before switching. Expect `sound route recovery handed back` with `volume_floor=`, `original_volume=`, `effective_volume=`, and `muted=`. With a mute, a zero level or no usable control, expect `sound route recovery waiting` with `reason=safe switch unconfirmed`. Check **Continue at Mac volume** in Playback after a failed restart. The guard keeps Sound selected and retries relaunching every 15 seconds while the owner is absent. Changing the default output ends the wait. On the next successful startup, `sound route recovery volume restored` confirms hardware restoration after the mixer is protecting levels.

4. After recovery, leave the output, playing apps and levels unchanged for a minute. The lease file's modification time and inode should stay the same. Change the quietest app's level and check that the floor updates. The v6 helper reads callback times from per-session notification state. The on-disk `renderedAt` stays at zero so older helpers treat the lease as expired.

The app migrates recovery jobs v1 through v5 to v6 when starting Sound. It unloads the old jobs and removes their plists and stable executables. The v6 executable stays in a per-user, owner-writable directory under `/Users/Shared`, where the Core Audio driver host can read its signature. The lease and ready state remain in private Application Support. A notice with `sound route transition hold pending ... reason=first tap buffer` before takeover means the tap has yet to confirm. A protected hand-back still requires confirmation.

## 7. Switch Bluetooth and AirPlay

1. After all wired steps pass, connect AirPods at low physical volume with the 8% and mute settings active. Let macOS select them automatically, then test manual selection. Check stereo playback through Sound. Measure the interval between the macOS selection and the Sound reclaim.
2. With an app muted and then at 8%, select AirPlay in macOS. Look for `outcome=default already changed` after the transition hold starts. Repeat by selecting AirPlay in Whoprrr, then repeat on Bluetooth, USB and built-in speakers. For app-initiated hand-back, watch for the standard mixer to prime and the transition hold to confirm before the default moves. If the mixer or hold is slow while Sound still renders, the panel should show that Sound is waiting and the default should remain Sound. `hold=pending` means mute has yet to confirm. An app-initiated switch with `hold=failed` is an error and requires a stopped Sound renderer. Stop if the default flaps or the captured level exceeds the saved level.
3. Switch back to a supported stereo output. Keep directly routed apps off AirPods during the calls step.

## 8. Calls with Whoprrr Mic and RØDE

1. On Mac speakers or USB, select Whoprrr Mic as input and RØDE as its source. Confirm Whoprrr Mic is armed. Set a clearly audible EQ profile and play background music. Place a WhatsApp test call with speaker output set to system default, with a second person or test endpoint available to check echo.
2. Verify the call audio bypasses EQ and effects while the music keeps them. Check the call’s app level. Confirm Whoprrr Mic stays selected and its input meter continues to respond to RØDE. End the call and check normal playback returns. Repeat with RØDE selected directly as the call app’s microphone, and verify that the app retains the user-selected input.
3. Repeat with AirPods output and Whoprrr Mic input. Stereo should keep the separate lane. Test AirPods hands-free last, with owner approval and at a low physical volume. Keep apps with direct output routing off the AirPods. If the device enters hands-free, confirm macOS takes output back and the selected microphone stays latched. Watch for turned-down audio exceeding its saved level on hand-back.

Expected logs include `call bypass started`, `sound route call lane active=true`, `readback=driverInput call_lane=true` and `sound route call lane active=false`. For hands-free fallback, expect `sound route fallback … reason=Bluetooth hands-free`, a hand-back with `hold=transition` if Sound owned the default, and `bypass ready`. The transition hold should stay active in call mode and release after a compatible mixer resumes. The orange indicator can appear during a call. Compare the indicator after the call with the result from step 1.

## 9. Restore beta 27

1. If QA still runs, turn off **Use Whoprrr Sound by default**. Select the original physical output and confirm playback. Quit QA and beta 27. Disable `gg.tico.whopper.qa.sound.sound-recovery-v6` in **System Settings → General → Login Items & Extensions**. Clear the override with `defaults delete gg.tico.whopper.qa.sound WhoprrrSoundReadback`.
2. The owner runs the following block to restore Sound v3. Leave Whoprrr Mic v3 in place.

   ```sh
   (
     set -e
     installed="/Library/Audio/Plug-Ins/HAL/WhopperSound.driver"
     backup="$HOME/.t3/scratch/whoprrr-sound-v3-live-backup/WhopperSound.driver"
     test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$backup/Contents/Info.plist")" = 3
     test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$installed/Contents/Info.plist")" = 7
     sudo rm -r "$installed"
     sudo ditto "$backup" "$installed"
     sudo chown -R root:wheel "$installed"
     sudo killall coreaudiod
   )
   ```

3. Open `/Applications/Whoprrr.app` and confirm beta 27, its original mixer settings, the physical output and the original microphone selection.
