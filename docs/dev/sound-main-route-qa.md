# Whoprrr Sound live QA

Run these sessions with the owner present. Use the ad hoc `~/Applications/Whoprrr Sound QA.app`. Its bundle ID is `gg.tico.whopper.qa.sound`. The app reads `~/Library/Application Support/Whoprrr Sound QA/audio.json`. Leave beta 27 at `/Applications/Whoprrr.app` and quit it before starting QA.

## Prepare once

1. In macOS Sound settings, select a physical stereo output and note the current input and alert output. Quit other Whoprrr copies. Save any installed Sound driver before replacing it. Run the following only when that driver exists.

   ```sh
   backup="$HOME/.t3/scratch/whoprrr-sound-live-backup"
   mkdir -p "$backup"
   sudo ditto /Library/Audio/Plug-Ins/HAL/WhopperSound.driver "$backup/WhopperSound.driver"
   ```

2. Open QA. Confirm **Audio → Playback → Use Whoprrr Sound by default** is off. Compare ordinary playback and app levels to beta 27. Expand **Driver settings** and choose **Install driver** or **Update driver**. Use the embedded Sound driver build 4. Confirm the restart with the owner. Leave the existing Whoprrr Mic driver in place.
3. A new QA bundle triggers a System Audio Recording prompt on first launch. Allow it for Whoprrr Sound QA in System Settings. Turn on the equalizer and play a short signal through standard playback so the app can verify access. Keep effects and dynamics off during level measurements. Start at a low physical listening volume.
4. Record the playback and Core Audio logs in a terminal.

   ```sh
   log stream --style compact --info --predicate 'subsystem == "gg.tico.whoprrr" AND (eventMessage CONTAINS "sound route" OR eventMessage CONTAINS "build reason=" OR eventMessage CONTAINS "call bypass" OR eventMessage CONTAINS "bypass ready")'
   ```

5. Capture the physical output at a fixed Mac volume and recorder gain. Play a steady left-channel reference in one app and a 0.100-peak right-channel test signal in a second app. Save the 100%, 8% and muted levels as references for each device. Use an external recorder or loopback measurement with enough sample resolution to see a single buffer. Use the 8% setting for each transition and repeat at mute. The nominal 8% right-channel peak is 0.008 before recorder scaling.

**Pass rule for every session with Whoprrr active.** The turned-down signal stays at or below the calibrated saved level from its first sample and through the transition. A dip is acceptable. A peak above the calibrated reference or any attributable signal from a muted app fails. Stop the session if Core Audio ceases responding, the wrong microphone becomes selected, or a gain breach occurs. Record the device, capture time and log lines before changing the setup.

## 1. Verify the tap readback gain first

1. Quit QA and choose the Sound-device tap.

   ```sh
   defaults write gg.tico.whopper.qa.sound WhoprrrSoundReadback -string tap
   ```

2. Reopen QA, enable **Use Whoprrr Sound by default**, and allow the background item under **System Settings → General → Login Items & Extensions** if prompted. Retry from Playback. Confirm that macOS shows Whoprrr Sound as the default media output and that the already-selected input and alert output stay the same.
3. Test a muted app first, at low physical volume, while the independent reference plays. Then repeat with the app set to 8%. Keep both tracks playing. Look for `tap readback matched non-silent post-gain driver input` and record any `tap readback differed` lines. Whoprrr only uses a tap buffer that matches the driver buffer sample for sample. A mismatch, capture failure or unverified layout uses driver input. Record a fallback as a tap failure even when the audible levels pass.
4. Record whether macOS displays the orange mic indicator or asks for Microphone access. Use an A/V sync clip with simultaneous flashes and clicks. Record ten clicks against the screen with the same external capture setup, subtract the standard playback baseline and compare the median delay. Record the advertised output latency and safety frames from the log.
5. Turn off the setting and confirm physical output resumes. Quit QA, repeat with `driverInput` substituted for `tap` in the command, and compare on the same device and rate. Continue with driver input if the tap did not match or the owner reports a regression.

Expected logs include `sound route recovery agent ready`, `sound route renderer … readback=tap call_lane=false` or `readback=driverInput`, `sound route timing latency_frames=`, `sound route takeover output=`, and `sound route hand-back output=`. The renderer log names the configured readback. The match and mismatch lines show which buffers passed the runtime check.

### Safari and Chrome attribution

1. Use the readback that passed step 1. Save 8% for Safari and Chrome. Quit both browsers while the independent reference plays. Start the QA helper’s read-only diagnostics in a second terminal.

   ```sh
   "$HOME/Applications/Whoprrr Sound QA.app/Contents/Helpers/WhoprrrSoundGuard" sound-diagnostics --seconds 60
   ```

2. Reopen Safari, load a page with a tone, and click play immediately when available. Repeat with an already-open tab, then repeat in Chrome. Test a muted Safari with Chrome at 8% and reverse the two settings. Keep the reference playing across the whole trial.
3. Match each helper PID to the diagnostics. A positive `lead_ms` means resolution preceded the first output callback. A helper that starts pending may fade upward once identified, up to its saved level. Verify the recorded peak and whether unrelated playback dipped. Log any unresolved or misattributed process and whether both browsers had different levels at the time.

Expected logs include `sound route pre-attributed app=` for a WebKit helper when the scan finds it, `sound route gain-pending client=` and `sound route gain-resolved client=` as applicable. Chrome’s prefix should resolve at registration. A default-following app opening or quitting should leave the Sound renderer running.

## 2. Switch wired outputs before Bluetooth

1. Play both reference signals on Mac speakers. Connect a USB stereo output. In Control Center, select USB. Confirm macOS switches back to Whoprrr Sound promptly and QA shows USB as the playback target. Reverse the switch. Repeat from Whoprrr’s output picker and verify macOS keeps Sound selected.
2. Select USB explicitly in a player while Sound targets the Mac speakers. Verify the player uses the saved level and plays once. Switch the player back to the system default and verify its direct tap releases. Select HDMI or DisplayPort and confirm Whoprrr uses standard playback. Switch back to the Mac speakers.
3. After the wired checks pass, connect AirPods at low physical volume with the 8% and mute settings active. Let macOS choose them automatically, then test manual selection. Check stereo playback comes back through Sound. Stop at the first excess peak. Measure the interval between macOS selecting AirPods and Whoprrr reclaiming the default.
4. Select AirPlay in macOS. Verify the standard mixer is ready before macOS hands back. Switch back to a supported stereo output. Do not combine an app directly routed to AirPods with a call in this session.

Expected logs include `sound route hold ready` for wired transitions, `sound route takeover output=`, `sound route renderer output=`, `sound route direct output=`, and `sound route fallback` or `sound route hand-back` for standard playback. Check for a gain breach or double playback at each transition.

## 3. Hear unadjusted audio while another app is muted

1. On wired output, keep one saved app muted and playing. Run `say hi` in Terminal. Verify it is audible after classification and the muted app stays silent.
2. With the owner and a test endpoint, place a short controlled FaceTime test call. Verify that the other person is audible, the muted app stays silent and Whoprrr Mic remains selected. If available, test VoiceOver, Firefox media and Zoom audio under the same mute.
3. Record the levels and gain pending and resolved logs. Keep real FaceTime calls off while an app is muted until this controlled test passes. A source that stays silent after classification fails.

## 4. Restart Core Audio

1. With the owner present and a wired output selected, keep Sound as the default. Play the reference and the adjusted track. Use the saved 8% setting, then repeat with mute. Record the Sound device ID before and after if diagnostics show it.
2. With the owner’s approval, run `sudo killall -9 coreaudiod` at low physical volume. This interrupts audio on the Mac. Wait for a new renderer and confirm Sound still owns or reclaims the default.
3. Verify the reference is audible, the adjusted app stays within its saved level, and the selected microphone stays latched. A temporary dip during the restart is acceptable. Silence after the renderer reports running fails. During the controlled call check, verify the call lane also recovers and bypasses effects.

## 5. Calls with Whoprrr Mic and RØDE

1. On Mac speakers or USB, select Whoprrr Mic as input and RØDE as its source. Confirm Whoprrr Mic is armed. Set a clearly audible EQ profile and play background music. Place a WhatsApp test call with speaker output set to system default, with a second person or test endpoint available to check echo.
2. Verify the call audio bypasses EQ and effects while the music keeps them. Check the call’s app level. Confirm Whoprrr Mic stays selected and its input meter continues to respond to RØDE. End the call and check normal playback returns. Repeat with RØDE selected directly as the call app’s microphone, and verify that the app retains the user-selected input.
3. Repeat with AirPods output and Whoprrr Mic input. Stereo should keep the separate lane. Test AirPods hands-free last, with owner approval and at a low physical volume. If the device enters hands-free, confirm macOS takes output back and the selected microphone stays latched. Watch for turned-down audio exceeding its saved level on hand-back.

Expected logs include `call bypass started`, `sound route call lane active=true`, `readback=driverInput call_lane=true` and `sound route call lane active=false`. For hands-free fallback, expect `sound route fallback … reason=Bluetooth hands-free`, a hand-back if Sound owned the default, and `bypass ready`. The orange indicator can appear during a call. Compare the indicator after the call with the result from step 1.

## 6. Sleep, wake and rate changes

1. Keep the two reference signals running on Mac speakers and put the Mac to sleep. Wake it and check that Sound resumes on the intended speakers, retains app levels and leaves the selected input in place. Repeat once with USB or AirPods connected before sleep. Note any automatic default change on wake.
2. With adjusted playback running, use Audio MIDI Setup to switch an eligible wired output between 44.1 and 48 kHz. Confirm Sound follows the physical rate. Try changing Sound alone while its renderer is active and confirm the driver offers only the active rate. Restore the device’s original rate.

Expected logs include `sound route sleep` and, when macOS delivers it, `sound route wake`. Sound keeps its renderer and wired holds across sleep. Verify playback also recovers if the wake log is missing. A rate change reports the new `rate=` and updated timing. A dip during a rebuild is acceptable.

## 7. Crash and login hand-back

1. Verify Sound is the macOS default and audio is playing. Find the exact QA app PID by its bundle path, then kill that one process without killing beta 27 or Core Audio.

   ```sh
   pgrep -fl 'Whoprrr Sound QA.app/Contents/MacOS/Whoprrr'
   kill -KILL <QA-app-PID>
   ```

2. Confirm the background agent restores the former physical output. Check the macOS Sound selection and play a short signal. Use one of the Mac’s speakers as a fallback if the original hardware is gone. With QA killed, the Mac plays at its native levels. Use low physical volume during this check.
3. After the single kill passes, relaunch QA. If the owner approves, sign out and back in with Sound active or reboot during the QA session. Before launching QA again, confirm the Mac can play through a physical device. If the owner tests killing both processes, confirm launchd restarted the agent before testing for sound.

Expected log after a kill is `sound route hand-back output=… reason=renderer heartbeat expired`. A relaunched agent logs `sound route recovery agent ready`. Persistent silence or a remaining Sound default fails.

## Restore beta 27

1. If QA still runs, turn off **Use Whoprrr Sound by default**. Select the original physical playback device in macOS and confirm playback. Quit QA and disable its background item in **System Settings → General → Login Items & Extensions**. Clear the test override with `defaults delete gg.tico.whopper.qa.sound WhoprrrSoundReadback`.
2. If no older Sound driver was present, remove the QA Sound driver through **Playback → Driver settings → Remove driver** before quitting QA. If updating an existing Sound driver, restore the backup after both apps exit. Verify the target path before running these owner-only commands.

   ```sh
   backup="$HOME/.t3/scratch/whoprrr-sound-live-backup/WhopperSound.driver"
   test -d "$backup" || exit 1
   sudo rm -r /Library/Audio/Plug-Ins/HAL/WhopperSound.driver
   sudo ditto "$backup" /Library/Audio/Plug-Ins/HAL/WhopperSound.driver
   sudo chown -R root:wheel /Library/Audio/Plug-Ins/HAL/WhopperSound.driver
   sudo killall coreaudiod
   ```

3. Open `/Applications/Whoprrr.app` and confirm beta 27, its original mixer settings, the physical output and the original microphone selection.
