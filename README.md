# Display Mini

**v0.4.1 — Blood rewrite.** Display Mini is a compact macOS menu-bar utility for controlling
display brightness, volume, contrast, input, resolution, refresh rate and presets. This release
is a clean-room [Blood](https://github.com/anomalyco/blood) **v0.0.25** rebuild of the original
Swift app: pure Blood core logic, a thin native AppKit menu-bar shell (`NSStatusItem` +
`NSPopover`, no `pkg/ui`), and an Objective-C/C FFI bridge for Apple-only display, monitor and
power APIs.

## Requirements

- macOS 15 or later on Apple Silicon
- Blood 0.0.25 (`blood --version`)
- Xcode Command Line Tools (clang / Objective-C toolchain and `codesign`)

## App details

- Bundle: `Display Mini.app`, version `0.4.1`, bundle ID `dev.albert.DisplayMini`
- Menu-bar agent: `LSUIElement = true` (no Dock icon, no app menu takeover)
- Config: `~/Library/Application Support/DisplayMini/config.json`
- Recovery log: `~/Library/Application Support/DisplayMini/recovery.log`
- Bundled helper: `m1ddc` under `Contents/Helpers/` (MIT; see `vendor/m1ddc-LICENSE.txt`,
  `vendor/m1ddc-SOURCE.txt` and `THIRD_PARTY_NOTICES.md`)
- Previous Swift releases remain in git history and are tagged `v0.3.0-swift` (last Swift
  `main` commit), `v0.3.0` and `v0.1.0`.

## Architecture

- `core.blood` — pure Blood core: brightness math, software dimming threshold, DDC timing and
  probes, presets and progress tokens, linked brightness selection, personalization and
  favorites, schedules and high-water occurrences, editable shortcuts, Keep Displays Awake
  state, resolution preview (15 s Keep/Revert), display identity and recovery, built-in panel
  wake budget, unplug auto-recovery state machine, and diagnostics.
- `bridge.blood` + `bridge.m` — `extern service MacBridge` declarations plus the thin
  Objective-C/C bridge: CoreGraphics display enumeration, modes and refresh selection;
  DisplayServices native brightness via `dlopen`; SkyLight enable/disable via `dlopen`;
  IOKit power assertions; Carbon global hotkeys; software dimming overlay windows; bundled
  `m1ddc` runner for external DDC brightness/volume/contrast/input and probes; built-in panel
  wake helper mode (`--wake-built-in-panel`); display-reconfiguration observers (3) with
  automatic recovery when the last physical external display unplugs (ignoring macOS’s headless
  virtual fallback display and pausing during display sleep); and the native AppKit popover UI.
- `app.blood` — application state, JSON persistence, action dispatch from the AppKit shell,
  and a JSON snapshot that drives native popover re-rendering. Business logic, state machines
  and persistence stay in Blood; AppKit only presents controls and forwards actions.
- `core_tests.blood` — 27 Blood tests: 21 unit tests, 3 `verify.property` properties, and
  3 `verify.Model` exhaustive model checks (resolution Keep/Revert, ownership-tracked
  recovery, and unplug auto-recovery budget). Hardware calls are never used by tests.

## Build, test, and package

```sh
export PATH="$HOME/.local/bin:$PATH"
blood --version       # 0.0.25
blood test            # 27 tests
blood check
blood lint            # 0 findings
blood build --release -o app
./scripts/package.sh  # runs all gates, builds, ad-hoc codesigns and verifies the bundle
```

Output bundle: `dist/Display Mini.app`.

## Size, speed and measured footprint

Measured on an Apple Silicon Mac running macOS 27 (Dec 2026), compared with the previous
Swift 0.3.0 app:

- App bundle: **0.9 MB** (832 KB binary), down from 2.9 MB for Swift 0.3.0.
- Physical footprint (Activity Monitor memory): **~42–43 MB**, down from 48–50 MB for Swift.
- Idle CPU: **~0.2%**; cold launch to process visible: **~0.26 s**.
- DDC and system calls are off the UI path; hardware paths are isolated behind `MacBridge`.

## UI and menu-bar behaviour

The status item uses the `display` SF Symbol with the tooltip `Display Mini` and toggles a
transient `NSPopover` (`NSVisualEffectView` popover material) matching the original Swift
popover layout: Displays and Advanced tabs, per-display brightness/volume/resolution/DDC/
resolution-keep-revert controls, linked brightness, Keep Displays Awake, preset schedules,
per-display refresh rate/contrast/input with confirmation, and footer buttons for Presets,
Shortcuts, Restore Displays, Refresh and Quit. Opening the popover refreshes displays from the
bridge.

## Feature summary

- Brightness math with 20% software threshold and combined brightness state; native
  DisplayServices brightness when available; external DDC brightness/volume/contrast/input via
  bundled `m1ddc` with verified readback; software dimming overlay fallback.
- Display identity and hardware matching; duplicate-monitor disambiguation; editable display
  names; favorite resolutions; 15-second resolution Keep/Revert preview with session-scoped
  restore; refresh-rate variants.
- Brightness presets (save/apply/rename/delete, up to 12); linked brightness (`All screens` /
  `Selected screens`); preset schedules (daily / weekdays / weekends, local time, high-water
  day guard, add/edit/toggle/delete); editable global shortcuts via Carbon.
- Keep Displays Awake for 15/30/60 minutes using an IOKit assertion with OS timeout;
  per-display Standard/Slow DDC timing; owned disconnect and restore.
- Built-in panel wake using `IOMobileFramebuffer`; disconnected displays stay visible with
  their switch OFF and a “Disconnected — toggle on to reconnect” note; owned disconnects
  persist UUID, display ID, name and built-in flag in `config.json` across relaunch.
- Automatic recovery: CoreGraphics, AppKit, workspace sleep/wake and IOKit display-link
  observers detect when the last physical external display unplugs while the lid is open and
  the Mac is awake, then wake and re-enable the built-in Retina panel through
  `IOMobileFramebuffer` plus SkyLight with a bounded, backed-off five-attempt budget. A
  lifetime `NSProcessInfo` activity assertion and `NSAppSleepDisabled` prevent App Nap timer
  throttling; display sleep pauses recovery instead of burning wake attempts.
- Caveats: DDC input switching removes the link by nature and only confirms command delivery,
  not a post-switch readback.
- Local QA hooks (environment-gated, off by default): `DM_QA_TAB`, `DM_QA_PANEL`,
  `DM_QA_ACTIONS` and `DM_QA_SCREENSHOT` let automated verification open a panel, dispatch
  actions through the same Blood action handler as UI controls, or write a PNG of the popover
  content.
