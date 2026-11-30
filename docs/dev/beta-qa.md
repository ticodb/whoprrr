# Whoprrr 1.0 beta candidate

This branch integrates the native changes on top of beta 13 (`4928e0b`). The side-by-side QA app uses the bundle ID `gg.tico.whopper.qa.beta`, keeps its data in `Application Support/Whopper Beta QA`, and runs permission checks and enabled features when opened. It skips activation by default. Set `WHOPPER_NO_START=1` when launching a screenshot or review fixture. Fixtures can use a temporary data directory. macOS sees the QA build as a separate app for privacy grants. The production bundle ID, update feed and data directory are used by the normal build.

Build it with `WHOPRRR_QA=1 SIGN_IDENTITY=- scripts/build-app.sh`. For an EQ-only candidate, add `WHOPRRR_EQ_ONLY=1`. This preserves the mixer settings on disk and feeds an empty mixer configuration to the running EQ engine. The current build keeps the beta 13 audio transport.

## Audit coverage

| Audit | Native candidate | Remaining check or change |
| --- | --- | --- |
| R01 Signing and migration | A separate QA bundle verifies the packaging path. | Developer ID, notarization, clean install, beta migration and signed-to-signed test on a separate Mac. |
| R02 Mixer transitions | Capture warnings, retained settings and an EQ-only build option. | First-sample mute and attenuation tests, recovery to physical output and Whoprrr Sound implementation. |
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

## Whoprrr Sound architecture decision

[eqMac’s published driver architecture](https://github.com/bitgapp/eqMac) establishes that a virtual device can feed an app-managed playback pipeline. [Its release notes](https://github.com/bitgapp/eqMac/releases) also document choosing the capture method per output. Those sources establish the pattern. They do not provide comparable latency or proof of first-sample gain.

Use Whoprrr Sound as an opt-in input to the processing chain if the driver can identify and attenuate output clients before the mix. The app would handle EQ, plug-ins and routing to the physical device. Keep real-time driver work bounded and preallocated. Maintain a stable renderer when an app joins or leaves, and keep the existing tap backend available on per-output settings. Before selecting Sound as the Mac’s output, verify that it is connected to its chosen physical output. Restore the previous usable output on stop or crash, without overriding a newer choice the user made in Sound settings.

Confirm which clients Core Audio identifies before mixing, including shared helper processes and apps pinned to another output. Run known signal levels through joins, exits, rapid restarts, device changes, sleep, crash, uninstall and recovery. Check for first-sample gain escape, silence, duplicate playback and feedback. Measure xruns and end-to-end latency and compare combined RSS and CPU across Whoprrr, coreaudiod and effect hosts. Keep hardware, sample rate, buffer size, app count and plug-ins identical for the A/B comparison.

The existing Mic driver’s in-process loopback passed its bundle and sample tests on an M1. A fake host wrote, read and cleared 256 stereo Float32 frames per iteration. Five batches of 200,000 iterations yielded 0.345–0.423 µs per operation pair, with a median of 0.351 µs. This estimates buffer work in a hot loop. HAL scheduling, clock conversion, gain control, device switches, DSP and app/driver process overhead are outside that measurement.
