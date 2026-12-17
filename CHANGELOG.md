# Changelog

All notable changes to Whoprrr. Versions follow [Semantic Versioning](https://semver.org); betas are labelled `0.9.0 beta N`.

## 0.9.0 beta 28

You can adjust your Mac’s volume alongside individual apps and choose Whoprrr Sound for everyday playback.

### Sound

- Pause playback, then open Audio → Playback → Driver settings and choose Update driver. Sound needs driver v7, and audio stops briefly during the update.
- With Equalizer on, turn on Use Whoprrr Sound by default to start Sound each time you open Whoprrr. Leave it off and choose Try Whoprrr Sound for one session.
- If Sound stops, Whoprrr may turn down your Mac until it can restore your app levels. If playback pauses, stop audio in your apps. Choose Continue at Mac volume in the menu bar or in Audio → Playback. Muted apps may play again.
- When you quit Whoprrr, it stays closed and playback returns to your Mac volume. Pause muted or quiet apps before quitting or updating.

### Playback

- Sound normally plays without lighting the microphone indicator. If it needs another way to play, Playback explains why the light is on.
- Keep this Mac awake prevents idle sleep while Whoprrr’s audio is on. It starts off and applies only to this Mac.

### Mixer

- In App volumes, use Mac volume to adjust or mute your speakers. With Sound on, the volume keys and Control Center work on supported outputs too.
- If your display controls its own volume, choose Open display volume when available.

### Windows

- Drag a snapped window to restore its original size. You can turn this off in Windows.
- Windows warns you when Rectangle or Magnet is also running and tells you when an app won’t let you move or resize a window.

### Keys and mouse

- After a crash, reopen Whoprrr to undo key replacements it left behind. Rules that are still on apply again.

### Known issues

- While Sound is on, another program in your Mac account could pose as Whoprrr and listen without macOS asking you.
- On a busy Mac, Sound tries again up to three times if startup takes too long. If it stays off, wait until your Mac is less busy, then choose Retry Whoprrr Sound in Audio → Playback.
- Opening an app you turned down can still cause a brief dip in other audio.
- If you go back to beta 27, restore its Sound driver too.

## 0.9.0 beta 27

Sound no longer cuts out when an app quits.

### Sound

- Apps playing at full volume no longer interrupt other sound when they start.

### Known issue

- Opening an app you've turned down can still cause a short dip in all sound. This keeps it from playing too loud.

## 0.9.0 beta 26

The Bluetooth speaker microphone warning opens the app using that mic.

### Call audio

- Click the Bluetooth speaker microphone warning to open the app using that mic so you can switch microphones.
- The first warning now appears as soon as you allow Whoprrr to send notifications.

## 0.9.0 beta 25

Bluetooth speakers switch to call mode without freezing, and Whoprrr warns you when a call uses the speaker’s mic.

### Call audio

- Whoprrr leaves WhatsApp, FaceTime and Zoom call audio alone and keeps other apps at the lower volumes you set.
- Fixed a sound freeze when a Bluetooth speaker switches to call mode.
- Whoprrr now tells you when a call uses your Bluetooth speaker’s built-in microphone, which lowers sound quality.
- The Whoprrr Mic driver now reports its input source to macOS.

## 0.9.0 beta 24

- Copy your Trial ID from the menu bar panel, About, Help or the pause screen if you need to write to us.
- Whoprrr picks up trial extensions automatically. If we reset your trial, open Whoprrr and choose **Start free trial** to begin again.

## 0.9.0 beta 23

- Whoprrr is now free to try for 14 days. On a new Mac, start the trial from the first screen, with no account and no card. When it ends, Whoprrr pauses and keeps your settings; buy once and it picks up where you left off. If you already bought Whoprrr, nothing changes for you.

## 0.9.0 beta 22

- Whoprrr now checks its macOS permissions only when something could have changed, such as when you open it or your Mac wakes, instead of every few seconds. Less background work, same behaviour. While a permission guide is open, it still notices a new grant right away.

## 0.9.0 beta 21

- Smoother, still-fast transitions. The menu bar panel opens and closes with a quick fade, opening a section grows it in one motion instead of snapping, and switching to the main window cross-fades. Disclosure rows, the settings finder and restore messages animate too. With Reduce Motion on, movement becomes a simple fade.

## 0.9.0 beta 20

- Whoprrr uses much less CPU while it sits in the menu bar. The menu bar panel no longer keeps redrawing after you close it, which mattered most with the microphone on.

## 0.9.0 beta 19: new prices in Extras

### Extras

- **Extras shows how many devices use your key.** A Single device order says "1 of 1 used". The Combo (up to 5 devices, Macs and TVs in any mix, with Picklsss, the shelf of setups other people shared) says "N of 5 used" and explains how to swap a device for free when it is full.
- **Single device orders can add Picklsss for $5** (paid once, for every device on the key) or upgrade to The Combo. The upgrade price is worked out on your order page after crediting what you paid.
- **Beta orders keep their original offers** and their places: 3 Macs and 3 TVs for each app you own, plus any extras you bought.

### Beta notes

- Pause playback before updating. The app is ad hoc signed while Apple notarization is pending. macOS may ask you to renew permissions after updating.

## 0.9.0 beta 18: one look across the app

### Settings search

- **Search settings is a field at the top of the window.** Click it or press Command-K to open a list of pages and settings. Press Return to open one and Escape to close. Command-K also works from the menu-bar panel.

### Look

- **Light, dark or the same as your Mac.** One icon at the top of the window steps through the three. Your choice is remembered.
- **One main button per page.** Other buttons are outlined, and Help and Pin to Quick controls are plain links at the bottom. Sliders, checkboxes and menus use the same violet as the switches.
- **Quick controls no longer offers to pin pages it already shows.**

### Keys and mouse

- **One list by device.** Rules and button assignments sit together under Any mouse, your mouse and Keyboard. A rule limited to certain keyboards or apps says so on a second line. Edit and delete are in each rule's menu.

### Restore and import

- **Restore points show what differs.** Each one says how many lines differ from now. Restore asks once, and a message with Undo follows.
- **Recent restores opens a panel** with the last four restore points.

### Shared setups

- **Search comes first,** with a list on the left for For your gear, By device, All setups, Popular, New and the kinds.

### Permissions and Extras

- **Permissions shows what is allowed at a glance.** Allowed items show a check, the next needed one has the button, and granted but unused permissions are folded away.
- **Extras puts Already paid? at the top.**

### Beta notes

- Pause playback before updating. The app is ad hoc signed while Apple notarization is pending. macOS may ask you to renew permissions after updating.

## 0.9.0 beta 17: find the typing language

### Settings search

- **Find the typing language.** Press Command-K and search for "language" or "keyboard language". The result opens the recipe in use, where you choose the language that recipe switches to.

### Beta notes

- Pause playback before updating. The app is ad hoc signed while Apple notarization is pending. macOS may ask you to renew permissions after updating.

## 0.9.0 beta 16: simpler effect presets

### System effects

- **One place for effect presets.** Open Audio, choose System effects, then select **Effect presets** to save your current effects or apply a saved preset.
- **Update any saved preset.** Review the saved and current effects before replacing the preset. Use **Undo** to restore the previous version.
- Each effect preset saves the Audio Units, compressor, and limiter. You can also copy effects from another recipe.

### Beta notes

- Pause playback before updating. The app is ad hoc signed while Apple notarization is pending. macOS may ask you to renew permissions after updating.

## 0.9.0 beta 15: playback and microphone

### Audio

- **Whoprrr Sound follows your Mac’s volume.** Use the Mac’s volume controls for listening level and the Mixer to balance individual apps. Audio shows the active playback route, physical output and status when Sound hands playback back to the Mac.
- **Whoprrr Mic opens the physical mic on demand.** It starts when a call or recording app uses Whoprrr Mic, or when you run the mic test. Whoprrr processes mic audio on this Mac. Use the driver update option if setup asks for it.
- **Save and reuse microphone settings and effects.** Save a mic preset or an Audio Unit preset. Effect controls show the parameter names and values the plug-in reports. Use **Plugin window** for the plug-in’s own controls, when available.
- **Less work during playback.** Whoprrr skips unused audio level measurements and reduces compressor work while the signal is below threshold.

### Settings and recovery

- **Find settings** with Command-K, pin frequently used sections in Quick controls, and use focused Audio views for playback, equalizer, mixer and effects.
- **Review a restore before applying it.** See which settings will change, then undo or redo from Recent restores. Clipboard history remains available from Extras.

### Beta notes

- Whoprrr Sound is opt-in. Apps that choose their own output device can play directly to that device. Some browser audio can appear under a helper process.
- Pause playback before updating. The app is ad hoc signed while Apple notarization is pending. macOS may ask you to renew permissions after updating.

## 0.9.0 beta 14: Sound, effects, and device cabinets

### Added

- **Whoprrr Sound (opt-in).** In Audio, install the Sound driver and choose **Try Whoprrr Sound**. It adjusts audio from apps that use the Mac’s default output before sounds are mixed. Installation requires administrator approval and briefly interrupts playback. **Return to standard playback** brings back the previous output. Close other copies of Whoprrr before starting Sound.
- **Audio Unit controls.** Open **Controls** on an effect to adjust its exposed parameters or choose a factory preset. Open **Plugin window** for the vendor’s interface.
- **Device cabinets.** Browse Recipes as a cabinet or a list. Browse Picklsss by the devices listed on the shelf, then open a setup to see what fits your Mac.

### Fixed

- Choose any saved preset from **Replace a saved copy…** and confirm the replacement in the main window.
- Backups and shared setup files open from their pages. Restore points stay visible when the current library is empty.
- Guided permission repair can recognize manually granted permissions and continue after a successful system audio check.

### Beta notes

- Sound is off at launch. Apps routed straight to a specific device play there directly. Some browser audio can be attributed to a separate helper process.
- The download is ad-hoc signed. macOS may ask you to renew permissions for this build.

## 0.9.0 beta 13: a ceiling for new audio

Released 2026-11-29.

### Fixed
- **Bursts on shared mixer routes.** When the mixer captures playback through a single shared tap, it reduces bursts from new audio it has yet to identify. It caps gain after effects at the lowest positive saved app level, with a 10% floor for the added ceiling. **This can turn down all audio on the shared route, including system sounds, even if the app with the saved level is closed.** Muting an app, setting it to 0%, or resetting it can lift only this added ceiling, and any resulting gain increase ramps up. This protection does not help while another app has its own mixer route.

### Beta notes
- Beta 12 said turned-down apps no longer jump to full volume when apps or tabs change. That claimed too much: it can still happen, for example while another app has its own mixer route.
- Quitting or updating Whoprrr returns apps to their own full volume. Pause playback before you update.
- Public beta builds remain ad-hoc signed. macOS can require permissions to be renewed after an update, and the mixer does not work until you allow System Audio Recording again.

## 0.9.0 beta 12: quiet stays quiet

Released 2026-11-29.

### Fixed
- **Sudden loud playback.** The mixer added temporary mute holds for adjusted apps during route changes. A hold can be unconfirmed, and a new route can start before every adjusted stream is covered. Brief dips and full-volume bursts are still possible.

### Beta notes
- Quitting or updating Whoprrr returns apps to their own full volume. Pause playback before you update.
- Public beta builds remain ad-hoc signed. macOS can require permissions to be renewed after an update, and the mixer does not work until you allow System Audio Recording again.

## 0.9.0 beta 11: it saves itself

Released 2026-11-29.

### Added
- **Autosave.** Changes save into the recipe in use two seconds after you stop. The mark in the title bar shows it, with Put back for each section and Keep changes. A setting the recipe does not hold is only added when you say so.
- **Backups page.** Whoprrr keeps restore points on this Mac by itself. See what would change, restore all or part of a point, and undo it. Export and open backup files from the same page.
- **Copy from.** Take a section's settings from another recipe, a copy you saved, a built-in curve or the shelf. Saved copies can be updated, with Undo.
- **Share one section** to Picklsss or a file, and filter the shelf by kind.

### Changed
- **Recipes** shows the one in use first and folds the rest away. Gear, typing language, sharing and the earlier version are inside each recipe, with Edit and Delete beside its name.
- **The menu-bar panel stays put** when you open a section or the main window, and dialogs you start come to the front.
- **Fit notes are quieter.** Settings carry no tested or untested badge; you are told only when your gear differs, or something stays off and why.
- **Microphone input** is on the Microphone page. Keep speakers awake lists Bluetooth speakers.
- **System sounds** follow the system volume and are no longer a separate fader in the mixer.

### Fixed
- **Sudden loud playback.** An app turned down in the mixer stays quiet while the equalizer changes its audio route.
- Sound sent to another output, such as a notification, is no longer pulled onto the equalized one.
- The equalizer starts as soon as you allow System Audio Recording, without reopening Whoprrr.
- A Picklsss update no longer replaces changes you made to your copy without asking.

### Beta notes
- Public beta builds remain ad-hoc signed. macOS can require permissions to be renewed after an update.

## 0.9.0 beta 10: setup that lets you go

Released 2026-11-27.

### Fixed
- **Renewed permissions put features back to work.** Once the grants a paused feature needs are renewed and on, Windows, Keys and the rest resume without passing a test first.
- **The taste test is now optional checks.** A check that can't confirm a feature no longer pauses it while its permissions are on; only a real denial or a skipped grant does. Closing the window mid-check no longer leaves the checks stuck, and you can stop them and continue at any time.
- **Setup in the menu-bar drawer** shows a compact summary instead of a clipped copy of the setup window.

### Beta notes
- Public beta builds remain ad-hoc signed. macOS can require permissions to be renewed after an update.

## 0.9.0 beta 9: your setup, close at hand

Released 2026-11-27.

### Added
- **Per-app mixer.** Turn down or mute apps playing sound, including browser helpers. Paused apps stay available, dormant audio clients stay out of the list, and recipes remember your adjustments.
- **Typing language per recipe.** Choose an enabled keyboard input source, enable an installed source, or leave the language alone. A manual language switch takes precedence until you reapply a recipe.
- **Full backups.** Back up all recipes, presets and per-device settings. Restore previews what gets replaced and keeps a recovery copy first. Newer-format backups are refused without modifying them.
- **Picklsss milestones** celebrate your first take, first accepted setup, first keep, and the ranks and takes that follow.

### Changed
- **One permission assistant** handles setup and repairs. It explains the action first, opens one system step at a time, keeps Finder behind manual-add help, and resumes after a restart. Success stays in the guide until you choose Done or Continue.
- **A pinned save bar** names the sections you’ve edited and offers preset and recipe saves, Put back, and Undo. Press ⌘S to update the active recipe.
- **One preset menu per section** combines built-ins and your presets, marks edits, and offers Update, Save as new, and Manage presets. Press ⌘U to update a personal preset.
- **Full controls inside the menu-bar drawer.** Open a section and return to the overview without switching Spaces. The main window opens on the current Space and closes the drawer when requested.
- Audio effects use a persistent searchable picker. The recipe Switch button appears only when two or more recipes are available.
- The menu-bar update line shows what the latest check found.

### Fixed
- Fader moves, mute, and reset reuse the audio route and smoothly change gain instead of rebuilding it.
- Older preset libraries migrate to the catalog format. Unreadable libraries stay untouched with a timestamped copy, and cannot be overwritten by a subsequent save.
- Snap previews update only when their position changes and skip Whoprrr’s own windows.
- System Audio Recording shows the macOS permission state when it can be read. Shared Picklsss uploads remain compatible with the current sharing format.

### Beta notes
- Public beta builds remain ad-hoc signed. macOS can require permissions to be renewed after an update.
- The new native permission handoff and restart path still need a hands-on check after updating. An intermittent drag flicker could not be reproduced; snap-preview safeguards are included.

## 0.9.0 beta 8: make it a combo from the app

Released 2026-11-27.

### Fixed
- **Make it a combo** on the Extras page (was "The Combo") adds Whoprrr TV to a Mac order for $2, the difference to the Combo price. Before, its Add button opened a page that only offered Frrries and Picklsss.
- Each **Add** on the Extras page opens your order's purchase page with just that item ticked.

## 0.9.0 beta 7: guided setup, activate from your order page, Add a TV

Released 2026-11-27.

### Added
- **Activate this Mac** on your order page hands Whoprrr a one-time setup code. The app can still activate with the key from your receipt.
- **Add a TV** under Extras finds Android TVs on your network, verifies and installs Whoprrr TV, then opens it with a setup code from your order.
- **Setup** takes this Mac from activation through a gear scan, recipe, permission guide and taste test in one window. It picks up where you left off and keeps the settings of any parked feature.
- **After an update**, Whoprrr checks permissions quietly while your features keep running, and offers to renew only grants that clearly stopped working. The check never shows a macOS prompt or presses keys, and gives up after a few seconds. **Reset and ask again** clears a single supported grant for Whoprrr, only when you press it.

## 0.9.0 beta 6: the version in the menu-bar panel

Released 2026-11-27.

### Changed
- **The menu-bar panel shows which version you have.** The bottom line now reads, for example, "0.9.0 beta 6 (build 34)" in place of "Check for Updates…". Press it to open the About page. It is violet while you have the latest version and turns to the notice yellow, with "Update available", when a newer one is out.
- **Updates are offered on the About page.** A new Updates card says "Up to date" with "Check now", or names the newer version with an Install button. Whoprrr asks the update feed quietly, at most once an hour, and only while automatic update checks are on.
- **One way into Settings from the panel**: the gear at the top right (⌘,). The second "Settings…" button at the bottom is gone.

## 0.9.0 beta 5: buy Picklsss straight from the app

Released 2026-11-27.

### Changed
- **"Get Picklsss" opens a page for this purchase.** Whoprrr sends its pass to whoprrr.app and gets back a one-time link to a small page, "Add to your order". It shows your order number, a hidden form of your email and the name of this Mac, and never your key. There you can tick Picklsss ($4, setups other people shared, paid once) and Frrries ($4, 4 more devices), pay, and come back. The link works for 10 minutes and ends after one payment. If the link has timed out, press the button again.
- **Whoprrr notices a purchase made somewhere else.** When you open the Picklsss page or the Extras page and the extra is not on this Mac yet, Whoprrr asks for a fresh pass in the background, at most once every 10 minutes. Before, it learned about a purchase after "Check now" or within about a week.
- Coming back from paying with nothing found now says "Not on your key yet. If you just paid, give it a moment." beside "Check now".

### Fixed
- If whoprrr.app cannot be reached when you press "Get Picklsss", Whoprrr says so ("Could not reach whoprrr.app. Check your connection and try again.") and offers "Find my order by email instead", which opens the page beta 4 opened. Buying does not depend on the new link.
- The project builds again on GitHub's build machines: one long expression in the shared-setups code was split into smaller steps. Nothing about how it behaves changes.

## 0.9.0 beta 4: recipes like documents, and Picklsss (shared setups)

Released 2026-11-27.

### Added
- **Recipes behave like documents**: while the active recipe differs from your settings, the main window shows a save bar on every page (Save, Save as new recipe, Put back). It waits until you have left the settings alone for 2 seconds; until then only a small "Cookin'" label shows. After saving there is a confirmation with Undo, and every recipe keeps the version from before its last save: "Go back to the version before…" in its menu swaps the two, so going back can itself be undone.
- **Unsaved changes are never dropped**: closing the window asks nothing and the change stays live, also after a quit. The next time the window opens it lands on the page that changed with a reminder, until you save or put back. When gear changes would switch recipes automatically and the current one has unsaved changes, Whoprrr asks first (save then switch, switch without saving, or stay).
- **Gear is stored by role and model** (for example microphone, "RØDE PodMic USB") as well as what this Mac needs to recognise it, so a recipe file makes sense on another Mac. `recipes.json` now has a `formatVersion`. An older file is converted on first launch and the original is kept beside it as `recipes.backup-v1.json`; a file that cannot be read is kept aside as `.bad` and never overwritten.
- **Picklsss, the shelf of setups other people shared**: a page with tabs For your gear, Popular and New, and search. Browsing needs no extra and sends nothing about your gear (ranking is done on your Mac). Open one to see every line with a fit label judged against *your* gear, match their devices to yours, review a before and after, and apply with "Cookin'". The result is an ordinary recipe, with two ways back in its menu (before your last save; the author's original as fitted) and one button that puts everything back. Take one part on its own into your presets. Plugins are never downloaded or installed; a missing one is a link you may click.
- **The extra**: taking needs the shared-setups extra ($4, paid once, free if a setup you share is accepted). Everything up to and including the review is free; the lock appears at the first action that changes your Mac. Paying happens in the browser; Whoprrr re-checks its pass when it comes to the front and on "Check now", then carries on where you were.
- **Share as a picklsss…**, **Send as a file…** and **Share the update** in a recipe's menu: what goes, what is always left out, a switch per part, limits checked per line before anything is sent. "My shared setups" shows each one's state; updates are a separate step with a note; taking down asks first.
- **Count what you keep** (opt-in, asked once, changeable on the Extras page): 7 days after a take, one yes or no is sent, worked out on your Mac. **Kitchen time**, for people who share only, is counted once a day. The once-a-day shelf round (notices, the day-7 answer, kitchen time) usually runs with the update check, and keeps running for people who use shared setups when automatic update checks are off.
- **Notices**: an update is offered with the author's note and a before and after (a plain choice between yours and the new one); a setup removed because its author can no longer share is announced with "Put back".
- **Did it work? / Something is off** after taking, reusing the gear scan's report.
- **`.whoprrr-setup` files** are registered with the app. Opening one runs the checker every time and refuses a hand-edited file; a file made under your own key always opens free.
- **Extras page**: what your order includes, what can be added, devices, the count switch, "Check now".
- Debug builds: `WHOPRRR_SCRIPT` runs JSON steps and takes screenshots for end-to-end checks; the display presets now follow `WHOPPER_DATA_DIR` too.

### Changed
- "Update with my current settings" in a recipe's menu and the "Active, changed" chip are replaced by the save bar.

### Known limits
- The shared-setups extra ($4) cannot be bought yet: its "Get Picklsss" button opens the "Find your downloads" page, and the website does not offer the extra until it goes on sale. Browsing, opening, reviewing and sharing work; taking a setup onto your Mac stays locked until then, unless a setup you shared was accepted.

## 0.9.0 beta 3: recipes no longer look changed when they are not

### Fixed
- A recipe you had not touched could show **Active, changed** after Whoprrr was quit and opened again, when its window settings had more than one switched-off shortcut or a custom set of drawer layouts (the starter recipe from the gear scan has one). Those lists were saved in a different order each launch and compared letter for letter. They are now saved in a fixed order, and recipes saved before this update compare correctly too. Nothing about your settings changes.

## 0.9.0 beta 2: gear scan and activation

### Added
- **Gear scan and starter recipe**: first launch looks at the connected screens, audio devices and Logitech gear, labels each as tested, checked, untested or not available, and proposes one recipe to review. Nothing changes before Apply, and one button puts everything back. Also under Recipes, "Scan my gear".
- **Activation**: Whoprrr asks for your key on first launch and keeps a pass for this Mac. It is checked offline at every launch and refreshed by itself about once a week; features stay off without a valid pass. Debug builds can skip the check (`WHOPPER_LICENSE=skip`) or point at a test server.
- **Fit report**: after setup, an optional one-press report of what worked on your gear (models and results only; the text is shown first).

## 0.9.0 beta 1: first public beta

### Added
- **Recipes**: save your whole setup for a set of gear (display, mic, speakers, Logitech devices) and switch with one click, or let Whoprrr switch automatically when the gear is connected.
- **Presets** on every settings panel.
- **External displays**: detects monitors that answer DDC/CI and selects the one you have automatically; brightness, contrast and RGB with verified writes, presets, and camera-assisted matching against the MacBook panel.
- **Windows**: Rectangle-compatible shortcuts, halves/quarters/thirds, cycling, gaps, drag-to-edge snapping, restore, move across displays.
- **Clipboard**: searchable history, pins, snippets, images and files, plain-text paste, per-app ignore list; skips password-manager copies.
- **Keys and mouse**: rule engine with remaps, tap-vs-hold, Hyper, layers, per-app and per-keyboard rules, text and key-sequence outputs (numpad decimal, accents), mouse buttons, Logitech HID++ buttons, system actions (Mission Control and more), Karabiner import, emergency off (⌃⌥⇧⌘⎋).
- **Audio**: system-wide equalizer per output device without a driver (Core Audio process tap), compressor and limiter, Audio Unit plugins on the system output, mic pinning, Bluetooth keep-alive.
- **Microphone**: "Whoprrr Mic" virtual device with gain, high-pass, gate, compressor, equalizer and Audio Unit plugins for every app.
- Every mouse and Logitech button has an Assign menu with everyday actions (navigation, tabs, edit, scrolling, media, system). The mouse's Back and Forward buttons do Back and Forward in every app: Whoprrr presses the app's own Back/Forward menu item, which is the same on every keyboard layout (a Spanish layout has ⌘Ñ and ⌘´ instead of ⌘[ and ⌘]), and only falls back to a key shortcut when an app has no such menu item.
- **Automatic updates** (Sparkle 2): a daily check for a newer version, "Check for Updates…" in the menu-bar panel, and a switch in Features. Updates are verified with an EdDSA signature.
- Menu-bar panel for quick actions, main window for setup, About page with diagnostics and acknowledgments.

### Known limits
See [docs/known-issues.md](docs/known-issues.md). Notably: builds are not notarized, VST3 plugins are not hosted, and several features were only exercised on one reference setup.
