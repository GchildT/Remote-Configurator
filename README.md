# Betaflight Settings Dashboard for EdgeTX

## Screenshots

Captured on a 480x320 color touchscreen radio.

| Home screen | The drone follows the real one |
|---|---|
| ![Home screen with page tiles and status panel](docs/screenshots/home.png) | ![Home screen with the 3D drone turned and tilted](docs/screenshots/home-tilted.png) |

| Launch from the Tools menu | Profiles |
|---|---|
| ![BFDash in the EdgeTX Tools menu](docs/screenshots/shot-01.png) | ![Profiles screen with PID and rate profile buttons](docs/screenshots/profiles.png) |

| PIDs | Motor |
|---|---|
| ![Simplified-tuning sliders with live P/I/D preview](docs/screenshots/pids.png) | ![Motor settings](docs/screenshots/motor.png) |

| Rates | Curves |
|---|---|
| ![Rates grid](docs/screenshots/rates.png) | ![Rate curve graph and throttle settings](docs/screenshots/curves.png) |

| Filters: Gyro | Filters: D Term |
|---|---|
| ![Gyro filter settings](docs/screenshots/filters-gyro.png) | ![D Term filter settings](docs/screenshots/filters-dterm.png) |

| VTX |
|---|
| ![Every band and channel on one screen](docs/screenshots/vtx.png) |

An EdgeTX Tools LUA script for reading and writing Betaflight settings (PID
simplified-tuning sliders, rate profiles, gyro/D-term filters, VTX config,
throttle/motor settings) over MSP-over-CRSF telemetry, without needing a USB
connection to Betaflight Configurator.

Originally built for and verified on a Jumper T15 (EdgeTX 2.9+, 480x272
color touchscreen). The layout uses no hardcoded screen-size numbers and
sizes its layout (tiles, rows, status line) from the radio's actual
`LCD_W`/`LCD_H`, so it also works on other EdgeTX color-screen radios of
480px width and 272px height or larger -- including RadioMaster's 480x320+
color radios -- confirmed compatible on real hardware. A touchscreen is used
for all editing, but its absence is handled gracefully: every touch-input
code path is nil-guarded, so on a non-touch radio the script still loads and
displays live FC data correctly; only editing values requires a touchscreen
for now.

## Requirements

- EdgeTX 2.9 or later, color LCD radio, 480px wide x 272px tall or larger
- ExpressLRS (CRSF) link with MSP-over-telemetry enabled
- Betaflight running MSP API 1.44 or later -- this covers Betaflight 4.5.3
  through the current calendar-versioned releases (e.g. 2026.6.1). The
  script checks `MSP_API_VERSION`, not the firmware version string, so it
  stays compatible with future Betaflight releases as long as they don't
  remove or reorder the MSP fields this project depends on.
- A touchscreen, to edit values (the script runs and displays data without
  one, but editing is touch-only for now)

## Home screen

BFDash opens on a home screen with six tiles -- **PIDs, Rates, Filters, VTX,
Motor, Profiles** -- beside a status panel showing the craft name, Betaflight
version, active PID and rate profiles and armed state. Battery voltage and link
quality are along the top when the radio has those sensors.

The panel has a 3D wireframe quad that follows the real drone's roll, pitch and
heading (`MSP_ATTITUDE`). It starts out pointing away from you; tap it to reset
that direction. It only updates while disarmed and on the home screen.

Every other screen has a back button, with **Undo** and **Save** at the top.
Going back with unsaved edits asks "Leave without saving?".

## Pages

- **PIDs** -- the 8 "PID Tuning Sliders" (Damping, Tracking, Stick Response,
  Dynamic Damping, Drift/Wobble, Pitch Damping, Pitch Tracking, Master
  Multiplier), labeled/ordered to match Betaflight Configurator exactly.
  Split layout: sliders on the left, a live per-axis P/I/D/D-Min/FF preview
  on the right (via `MSP_CALCULATE_SIMPLIFIED_PID`, computed by the FC
  without saving anything).
- **Rates** -- all 4 rate types (Betaflight/RaceFlight/KISS/Actual/
  QuickRates), Roll/Pitch/Yaw x Sensitivity/Max Rate/Expo grid, with the
  same per-type display scaling Configurator uses.
- **Curves** -- a continuation of Rates: both tabs edit the SAME underlying
  `MSP_RC_TUNING` buffer through one shared backing module
  (`pages/ratesShared.lua`), the same architecture as the two Filters sub-tabs,
  so an edit on one and an edit on the other can never clobber each other on
  save. A live Roll/Pitch/Yaw rate-curve
  graph, plotting stick position against output deg/s exactly the way
  Configurator's own "Rates Preview" chart does -- the curve math
  (`getBetaflightRates`/`getRaceflightRates`/`getKISSRates`/
  `getActualRates`/`getQuickRates`) is ported line-for-line from
  betaflight-configurator's `src/js/RateCurve.js`, verified against hand-
  derived values in a smoke test. Below/beside it: Throttle Limit (type +
  %), Throttle MID, Hover Point, and Throttle EXPO, laid out the same
  grouping as Configurator's own Throttle section. Hover Point
  (`thrHover8`) only exists on MSP API 1.47+ (confirmed against
  betaflight-configurator's MSPHelper.js) -- on an older FC that field
  reads "N/A" and is skipped on save, since the byte simply isn't in that
  FC's response at all.
- **Filters > Gyro (global filters)** -- the profile-INDEPENDENT half of
  Betaflight's Filter Settings screen (`gyroConfig()` is one global struct
  shared by all 4 PID profiles). Order matches Configurator's own screen:
  Gyro Filter Multiplier (a graphical slider, styled like the PIDs page's
  sliders), Gyro Lowpass 1 & 2 (with filter type), Gyro Notch Filters 1 & 2,
  Gyro RPM Filter, and Dynamic Notch Filter.
- **Filters > D Term (profile filters)** -- the profile-DEPENDENT half (these
  fields live in the currently-active PID profile slot). Order: D Term
  Filter Multiplier (graphical slider), D Term Lowpass 1 (with a
  STATIC/DYNAMIC mode row -- there's no separate "mode" byte in the
  firmware, it's inferred from whether the dynamic-min field is non-zero,
  same as Configurator), D Term Lowpass 2, D Term Notch Filter, and Yaw
  Lowpass Filter.

  Both tabs are plain always-visible rows -- no on/off switches; dialing a
  cutoff/count/harmonics field down to 0 is what disables it on the FC
  itself (Betaflight's own convention). The two Filter Multiplier sliders
  work exactly as they do in Configurator: moving one sends
  `MSP_CALCULATE_SIMPLIFIED_GYRO`/`DTERM` to the FC, which computes and
  returns the resulting lowpass cutoffs from that multiplier -- this tool
  never computes that math itself, only applies what the FC reports back.
  Each slider can be adjusted either by tapping to focus it and turning the
  jog dial, or by dragging a finger directly across the slider bar (the
  value jumps straight to wherever the touch lands, like a real slider).

  Despite being two tabs, both edit the SAME underlying `MSP_FILTER_CONFIG`
  buffer (Betaflight has no separate MSP command per section) through one
  shared backing module (`pages/filtersShared.lua`), one shared state key,
  and one shared load/save cycle -- so an edit on one tab and an edit on the
  other can never clobber each other on save, and switching tabs never
  triggers a redundant reload.
- **VTX** -- every band and channel as a grid of frequencies, with power levels
  and pit mode underneath. Bands, frequencies and power names are read from the
  flight controller's VTX table. With no table, the standard A/B/E/F/R bands are
  shown, picking one sends the plain frequency, and power levels aren't offered
  (check which frequencies are legal where you fly).
- **Motor** -- Throttle Boost, Motor Output Limit, Dynamic Idle Value, Dynamic
  Damping Gain, Dynamic Damping Advance (D Max), Vbat
  Sag Compensation %, Thrust Linearization % -- all plain fields, 0 = off for
  the last two.

## PID and rate profiles

Betaflight tracks the active **PID profile** and the active **rate profile**
as two entirely separate sets of 4 slots each (`PID_PROFILE_COUNT` and
`CONTROL_RATE_PROFILE_COUNT` are both 4, confirmed against firmware source)
-- each is its own `MSP_SELECT_SETTING` call, and switching one does not
switch the other. Both are read from the flight controller on connecting
(`MSP_STATUS_EX`) and switched from the **Profiles** screen. PIDs, Filters and
Motor use the PID profile, Rates and Curves use the rate profile, and VTX is
global.

Tapping a profile number opens a confirmation overlay before anything happens
("Switch to PID profile 2 now? This takes effect on the flight controller
immediately, not just in this tool.") -- only tapping **Switch** there actually
sends the switch. That's deliberate: a profile switch takes effect on the FC
right away (it's not a local preview), so a pilot browsing tabs/slots on the
bench shouldn't be able to switch the live profile as the side effect of one
tap. Once confirmed, the switch lives in the FC's RAM until you press
**Save** -- an `EEPROM_WRITE` is what makes it survive a power cycle, the same
as it works in Betaflight Configurator. Until you save, the just-switched
profile's box shows orange instead of blue and the status line reads "Profile
switched -- Save to keep" (if you never save, the FC just reverts to
whichever profile was last actually persisted, next time it powers up).

## Editing

- Tap a row (label or value -- the whole row is one tap target) to focus it,
  then turn the radio's jog dial to adjust; tap again to unfocus. On the VTX
  screen, tap a channel or power level directly.
- Nothing is written to the flight controller until you press **Save** --
  editing only stages the change locally. **Save** opens a confirmation first;
  confirming writes every changed page, persists the active PID/rate profile
  and commits it all to EEPROM in one flow. **Undo** discards unsaved edits (it
  does not revert an already-switched profile).
- One tap acts once: EdgeTX reports finger down, finger up (at position 0,0)
  and "tap" separately, and only finger down is used.
- Editing is blocked outright while the flight controller reports ARMED, and
  arming while either confirmation overlay is open drops it back to idle
  automatically (neither overlay has sent anything to the FC yet at that
  point).

## Safety / connection behavior

- Arm status is read from EdgeTX's own decoded "FM" telemetry sensor
  (Betaflight's CRSF FLIGHT_MODE frame), not guessed from anything this
  script sends itself. Unknown/stale telemetry always fails safe to ARMED
  (locked), never the other way around -- including the one genuinely
  ambiguous case, the fixed "!FS!" failsafe-mode text, which Betaflight
  sends with no arm/disarm suffix at all.
- If the flight controller goes quiet for about 4s or more while connected
  (unplugged, swapped for a different craft, powered off) -- no flight-mode
  telemetry and no MSP replies -- the app resets itself to its just-launched
  state, drops cached settings, edits and in-flight operations, and retries the
  connection. The home screen then says the link dropped.

## Testing status

This tool has only been bench-tested (props off) -- no in-flight testing of
settings changes has been performed. Within that scope, it's been verified
on real hardware (a Jumper T15 and RadioMaster radios, against Betaflight
firmware from 4.5.5 through 2026.6.1) across a full round of fixes and
feature additions: connecting, editing and saving every tab (PIDs with the
live preview, Rates, both Filters tabs including the Filter Multiplier
sliders, VTX, Motor), disconnect/reconnect between different flight
controllers, and switching PID/rate profiles with Save persisting the
switch across a power cycle -- all confirmed working as expected by a
project maintainer as of this writing.

A subsequent round of UX changes -- confirmation overlays before a profile
switch or a Save actually reaches the FC, friendlier save/connection error
text, an editing hint in the footer, and a clearer Hover Point
not-available message -- has since been bench-tested end to end and confirmed
working as expected (the Hover Point message is the one exception: it only
shows on firmware older than MSP API 1.47, and no such flight controller was
available to exercise it).

The home-screen redesign, live drone, VTX grid and touch fix were bench-tested
on a 480x320 radio against Betaflight 2026.12.2 and confirmed by a project
maintainer.

The tool is now being shared with a wider group of pilots for further
feedback -- if you hit something odd, please open an issue with what
radio/firmware you're on and what you saw.

## Known limitations

- Both Filters sub-tabs always show every field (no collapsing),
  since D-Term Lowpass 1's STATIC/DYNAMIC row is the one case where a
  field's meaning genuinely depends on another field's value; everything
  else is just a plain row.
- Non-touch navigation (jog-dial-only, no tap-to-focus) isn't implemented --
  EdgeTX doesn't expose a portable "confirm" key to Lua scripts across all
  supported radios, so a touchscreen is currently required to select which
  field the dial edits.

## Installation

Copy the contents of `src/SCRIPTS/` from this repo to the `/SCRIPTS/` folder
on your radio's SD card, so you end up with:

```
/SCRIPTS/TOOLS/BFDash/main.lua
/SCRIPTS/TOOLS/BFDash/...
```

Launch it from the radio's Tools menu (long-press SYS or the model's Tools
shortcut, depending on radio layout).

## Development

Run the pure-Lua test suite (transport, codec, and state logic — no radio
hardware required):

```bash
lua tests/run_all.lua
```

UI and radio-link behavior (`main.lua`, `pages/*.lua`) can only be verified on
the physical radio bench-connected to a flight controller — see the plan in
`docs/superpowers/plans/2026-09-09-betaflight-settings-dashboard.md` for the
bench-test checklist per page.

Every MSP wire-format assumption in this codebase is verified directly
against Betaflight firmware source (`src/main/msp/msp.c` and related headers)
at the relevant tag, and against betaflight-configurator's own source for UI
terminology and enable/mode logic -- never guessed. When extending a page,
follow that same pattern: fetch the actual source for the MSP command(s)
involved before writing byte offsets.
