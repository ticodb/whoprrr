# Whoprrr 1.0 beta candidate

This branch integrates the native changes on top of beta 13 (`4928e0b`). The side-by-side QA app uses the bundle ID `gg.tico.whopper.qa.beta`, keeps its data in `Application Support/Whopper Beta QA`, and runs permission checks and enabled features when opened. Activate with your Whoprrr key to test backup ownership and Picklsss. Open the documents from Backups or Picklsss inside the beta. Set `WHOPPER_NO_START=1` when launching a screenshot or review fixture. Fixtures can use a temporary data directory. macOS sees the QA build as a separate app for privacy grants. The production bundle ID, update feed and data directory are used by the normal build.

Build the optimized QA bundle with `WHOPRRR_QA=1 SIGN_IDENTITY=- scripts/build-app.sh`. Add `WHOPRRR_QA_DEBUG=1` for debug fixtures. For an EQ-only candidate, add `WHOPRRR_EQ_ONLY=1`. This preserves the mixer settings on disk and feeds an empty mixer configuration to the running EQ engine. The app starts with the Core Audio tap route. Whoprrr Sound is a session-only QA option under Audio.

## Audit coverage

| Audit | Native candidate | Remaining check or change |
| --- | --- | --- |
| R01 Signing and migration | A separate QA bundle verifies the packaging path. | Developer ID, notarization, clean install, beta migration and signed-to-signed test on a separate Mac. |
| R02 Mixer transitions | Capture warnings, retained settings, an EQ-only build option and optional Whoprrr Sound routing. | Verify first-sample attenuation, recovery and resource usage on real hardware. |
| R03 Drawer navigation | Back returns to the drawer, and opening the main window is a separate action. | Test tab order and focus return in the real menu-bar window. |
| R04 Quick actions | Layout tiles announce the action and destination. | Test keyboard access and pointer discoverability for every quick row. |
| R05 Accessible controls | Named feature switches, quick switches, mixer controls, clipboard filter, and window and plugin buttons. | VoiceOver and Full Keyboard Access pass. |
| R06 Offline activation | The key screen explains internet renewal and valid offline use. | Decide the expired-pass local backup export policy. |
| R07 First useful feature | Start with Windows skips the equipment scan and asks only for Windows permissions. | First-run timing and resume with a skipped grant. |
| R08 Permissions | Allowed and Checked are separate statuses. Repair actions name the grant. | macOS permission denial, restarts, and no-signal scenarios on real hardware. |
| R09 Recipe save scope | The changes popover calls out live-only edits and keeps existing include, save-as and undo actions. | Verify failed writes and data recovery on a test profile. |
| R10 Gear reconnection | Device publishers settle for 1.1 seconds before matching recipes. | Dock, sleep and wake verification. |
| R11 Mixer status | Saved levels appear when capture is inactive. Offline channels have a separate group. | Verify actual route status against captured audio. |
| R12 Clipboard destination | Verify the original app and pasteboard change count before sending paste to that process. Tab can move focus. | Exercise a target change and reactivation in two real apps. |
| R13 Display feedback | Status precedes controls. Existing hardware readback remains in use. | Test missing DDC replies, unplug mid-write and restore. |
| R14 Backups | File restore describes exclusions and the restore point. | Add detailed per-section file restore comparison and verify interruption handling. |
| R15 Shared setup | Review identifies the recipe destination. Existing grouped fit, apply and undo remain in use. | Test the real setup service and ambiguous-device flow. |
| R16 Windows | Named run, star and reset actions. | Check target feedback for a window with no active focus. |
| R17 Remap rules | Warn on duplicate active trigger and scope. Escape ends keyboard learning. | Expand conflict analysis to overlapping scopes. Test real keyboard capture. |
| R18 Devices and TV | Pairing uses an action heading that names the TV. | Validate discovery, authorization and resume against a real test TV. |
| R19 Appearance | EQ band labels use the standard caption size. | Run contrast, text expansion, themed and compact layout checks. |
| R20 Input performance | Coalesced mixer writes with live gain updates and a backup/quit flush. Clipboard results are queried off the main thread. | Profile during gestures. Move TIFF conversion off the main thread. |
| R21 Motion | Static save indicator. | Assess whether milestone feedback needs a new placement. |
| R22 Virtual mic | Input and destination are visible alongside processing controls. | Exercise missing driver, source disconnect and destination-app selection. |
| R23 Updates and diagnostics | Accurate update states and redacted audio state codes. | Check clean-update and offline-feed UI in a signed build. |
| R24 Window size | Main sidebar scrolls independently. | Verify the minimum-height window with all features enabled. |

## Whoprrr Sound QA route

[Apple’s HAL driver sample](https://developer.apple.com/documentation/CoreAudio/creating-an-audio-server-driver-plug-in) documents the virtual device interface.

[eqMac’s published driver architecture](https://github.com/bitgapp/eqMac) establishes that a virtual device can feed an app-managed playback pipeline. [Its release notes](https://github.com/bitgapp/eqMac/releases) also document choosing the capture method per output. Those sources establish the pattern. They do not provide comparable latency or proof of first-sample gain.

Install and start the driver from Audio → Whoprrr Sound. Audio playback apps using the macOS default output feed the virtual device. The driver checks the Core Audio client's bundle ID against the saved levels before the mix. The app plays the stereo mix through the existing EQ, Audio Units and dynamics to the selected physical device. A helper watches the app and restores the previous media output if the session ends while Sound still owns it. The input and alert output selections are independent.

Gain matching in this build uses the client bundle ID Core Audio reports. A browser helper that reports a different bundle ID needs separate attribution. Apps routed directly to another device bypass this path. The app verifies the stereo buffer layout and checks that callbacks have started before switching the default output.

Confirm which clients Core Audio identifies before mixing, including shared helper processes and apps pinned to another output. Run known signal levels through joins, exits, rapid restarts, device changes, sleep, crash, uninstall and recovery. Check for first-sample gain escape, silence, duplicate playback and feedback. Measure xruns and end-to-end latency and compare combined RSS and CPU across Whoprrr, coreaudiod and effect hosts. Keep hardware, sample rate, buffer size, app count and plug-ins identical for the A/B comparison.

Run `Driver/build-driver.sh sound` and `Driver/build/driver_test Driver/build/WhopperSound.driver --sound --bench` after compiling the driver test as described in [Building](../building.md). In a fake host, five batches of 200,000 iterations took a median of 0.438 µs per 256 stereo frames with one attenuated client and loopback. The driver reserves 256 KiB for stereo samples and timestamp tags. These figures cover only driver work. Real playback measurements need the app, Core Audio, physical output and recovery helper.

### Compare the playback routes

Use the same optimized QA bundle, physical output, source, EQ, effects, dynamics, app levels, and microphone use in both captures. Let playback settle before starting each capture. The collector checks the default route and measures Whoprrr, Core Audio, the Sound guard when present, and any Audio Unit hosts. It leaves device selections and audio settings as set.

```sh
python3 scripts/sample-audio-resources.py "/Applications/Whoprrr Beta QA 3.app" standard standard.json
# Enable Whoprrr Sound with the same physical output, then wait for playback to settle.
python3 scripts/sample-audio-resources.py "/Applications/Whoprrr Beta QA 3.app" sound sound.json
```

Alternate routes for repeated captures. Compare the CPU of Whoprrr, Core Audio, and the guard together. Inspect Audio Unit hosts separately unless you can attribute them to Whoprrr. Report physical memory footprint by process. Verify playback continuity and first-sample attenuation alongside CPU before changing the default.
