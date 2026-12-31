# UI design

The target design for the dashboard: one shared look and structure for every vehicle platform, built from tiles, with a remote (basic) tier and a Bluetooth (basic + advanced) tier. Platforms choose the tiles, their default layout and a skin. They never provide their own screen.

> **Status:** the shared dashboard is built (see [Architecture](architecture.md#dashboard-libscreensdashboard)) with each platform's default layouts. E-GMP's hero renders with Thermion; the virtual car uses the placeholder. Not built yet: the hero's driving scene (see [3D hero](ui-hero.md)).

Related: [Other screens](ui-screens.md) (setup wizard, phone validation, connection activity, settings, vehicles) · [Theming & skins](ui-theming.md) · [3D hero](ui-hero.md) · [Mockups](ui/mockups/README.md) · [Architecture](architecture.md)

## Principles
*   **One UI, many cars.** Layout, components, states and motion are shared. A platform provides its tiles, their default layout, its level type, its hero and its [skin](ui-theming.md).
*   **Remote first, Bluetooth supercharged.** Over MQTT the screen is calm and Tesla-app-like: the car and a few basic tiles. Over BLE the car steps back and the screen becomes a dense, customisable tile dashboard, in the spirit of the S3XY Buttons app. Same components, more on screen.
*   **Tiles are the unit.** A tile can show state, send a command, or both. There are no state-only and control-only kinds; a lock tile can show the lock state, a stat tile can include a button. A tile's *content* can depend on state (the Battery tile reads differently when idle, charging or exporting power), but the *set* of tiles never changes with state: nothing appears or disappears by itself.
*   **The state drives the picture.** The hero is never rotated by the user. Vehicle state picks the camera and animations (see [3D hero](ui-hero.md)).
*   **No guessing.** Show only what the active transport can deliver and what the vehicle reports. Never show a stale value as live.
*   **Energy-agnostic.** The header has a level and a range. The level is a battery or a fuel tank, so ICE and hybrid vehicles fit without a different layout.

## Decisions
| Decision | Why |
|---|---|
| A single shared dashboard instead of one screen per platform | Per-platform screens drifted into a patchwork and each needed its own polish. Platforms keep control through tiles, order and [skin](ui-theming.md). |
| The Bluetooth tier has no hero by default; the car can come back as a "Car view" tile | In the car you don't need the picture, and it takes space the dashboard can use. As a tile, the same 3D widget serves users who want it. |
| One tile system for both tiers, with a different default layout and tile set for each | One component, one editor, one persistence model. Remote shows basic tiles over the hero; Bluetooth adds advanced tiles. |
| Real-time 3D hero, camera locked and state-driven (remote tier) | The camera moves between views and parts animate (doors, lights, charge port). Pre-rendered layers would need a full image set per camera position. See [3D hero](ui-hero.md). |
| On the remote tier, tiles scroll over the hero on a frosted layer | The car fills the free space and the tiles can cover it when there are many. |
| Level indicator is a battery or tank glyph beside the percentage | It matches the number's size and works for fuel. Range stays, smaller, because some users want it. The Battery tile repeats it with the charging detail (the repetition is kept for now). |
| Four tiles per row; state shown by fill and icon rather than a status line | Icon + title + status text in a small box was too much. |
| Climate is one bar; target temperature and extras appear only when climate is on | They need climate on. Inside and outside temperature are always visible. |
| No contextual tiles | Tiles that appear and disappear by state make the layout unpredictable. Contextual *content* inside a stable tile gives the same information. |
| Light and dark themes, Material 3 foundations with a custom skin layer | Familiar widgets, but shapes and colours are ours to vary per platform. |
| Over Bluetooth, only a phone the device reports as validated gets the Bluetooth tier | Until then the phone can't send commands, so the calm remote layout comes first, and the banner says how to get the rest. It is the default on every connection, because the app never remembers trust. |
| When the tier changes, the screen cross-fades straight to the other one | Waiting for the user would leave the wrong tier on screen, with tiles the new transport can't serve. A short fade (none with reduced motion) keeps the reshape from being jarring. To revisit after use on a phone. |
| Editing is decided per grid, and the remote grid is locked for now | The remote tier will likely split into a small editable grid of quick commands and a lower grid that may stay locked. Until then it has one grid, so it stays locked. |
| Pull-to-refresh works anywhere on the dashboard | The whole page scrolls, even where the header and the hero stay put, so there is no separate gesture target. |

## The two tiers
| | Remote (MQTT, and BLE or HTTP until the device reports this phone as validated) | Bluetooth (validated phone over BLE or HTTP; stub in debug) |
|---|---|---|
| Hero | Yes, behind the tiles | No (optional Car view tile) |
| Header | Vehicle name, level row, status line, speed while driving | Small vehicle name, one slim level row |
| Tiles | Basic tiles only | Basic and advanced tiles |
| Default layout | Four buttons and climate | Battery, buttons, climate, stats and charts |
| Editing | Locked for now | Edit tile at the end of the grid |
| System commands (settings: device, advanced) | No | Yes |

Gate on the transport type, never on the vehicle (see the transport gating in [Architecture](architecture.md)). Over MQTT, advanced tiles are left out, not shown disabled. The tier only sets the dashboard's layout: the connection pill and the Bluetooth sections of settings follow the real link, so a phone that isn't validated still sees "Bluetooth" and can reach **Validate this phone**.

![Remote, light](ui/images/remote-light.png)
![Bluetooth, dark](ui/images/ble-dark.png)

## Screen anatomy

### Remote tier
Three layers, back to front.

1.  **Hero** (back). The 3D car (or its placeholder) in a box between the header and the tiles, centred in it.
2.  **Tile grid** (middle). A scrolling, frosted layer over the hero. When short, it rests at the bottom of the screen. When tall, it scrolls over the hero.
3.  **Header** (front). Pinned and translucent, so scrolled tiles blur out underneath.

**Hero box**
*   The box spans the full width (16 dp side padding) and the height between the header and the top of the tiles. The car is centred in it and scaled to fit its width, so it never clips.
*   When the tiles grow (climate unfolds, tiles are added) the box shrinks and the car moves up with it, animated, staying centred.
*   The box has a minimum height. Below it, the box stops shrinking and the tiles scroll over the hero.
*   The hero is a separate widget behind a small interface; the dashboard only gives it a box. See [3D hero](ui-hero.md).

![Remote, climate on](ui/images/remote-light-climate-on.png)

### Bluetooth tier
Two layers: a pinned translucent header over a full-screen scrolling tile grid. There is no hero layer, and the grid starts right under the header.

![Bluetooth, light](ui/images/ble-light.png)

### Wide layouts
*   **Remote:** the hero fills the left column with the header over it; the tiles move to a fixed-width solid side column that scrolls on its own.
*   **Bluetooth:** the grid uses the full width with eight columns, so tile spans keep their meaning and more tiles fit per row.

![Tablet](ui/images/tablet-ble-dark.png)

## Header

### Remote header
*   **Vehicle name** with a chevron: tap to switch vehicle (see [Vehicles](ui-screens.md#vehicles)).
*   **Connection pill** and a **settings** button.
*   **Level row:** a battery or tank glyph (filled to the level), the level in %, the range in a smaller muted style. While driving, the **speed** sits at the right of this row.
*   **Status line**, only when it has something to say.

| Status condition | Text |
|---|---|
| Driving | `Driving` (the speed appears in the level row) |
| Charging | `Charging · 7.2 kW · 1 h 05 to 80%` (time to the limit, plus time to 80% on DC) |
| Otherwise | nothing (there is no "Parked" state) |

### Bluetooth header
*   The vehicle name in small muted text, with its chevron, above one row.
*   The row: the level glyph, the level in %, the range, then the connection pill and the settings button. There is no status line or speed here; the Battery and Speed tiles carry them.

### Connection pill
| State | Pill |
|---|---|
| Connected remotely (the LAN, MQTT, later the relay) | `● Remote` (accent dot) |
| Connected over BLE | `● Bluetooth` (accent dot) |
| Connected, but the car hasn't sent data for 15 s (asleep, or its bus silent) | `● Bluetooth · Car asleep` (or `● Remote · Car asleep`) |
| Not connected / state is stale | `● Offline · Seen 12 min ago` (neutral dot): when the device last vouched for the state |

*   The pill doesn't name the remote transport; the connection log panel does.
*   While connected there is no update text; it only appears when not connected. "Seen" is when the device last sent the state, which it repeats while unchanged: it doesn't mean the car changed then. The connection activity popover adds since when the car is asleep and since when the state is unchanged ("Locked since 23:24"), from the ages the device sends (contracts `docs/state-freshness.md`).
*   While a command is being sent, the dot becomes a small spinning ring until the response arrives. This is the app-wide "sending" indication; individual tiles pulse as well.
*   Tapping the pill opens the connection activity popover (see [Connection activity](ui-screens.md#connection-activity)).

### Level indicator
EV: a battery glyph. ICE: a fuel-pump/tank glyph with the fill. Hybrids show both, one row each. The level number is the primary text and the range is secondary. Distances and speeds follow the unit the car displays (km or miles). A tap on the level to swap percent and range is a possible later addition.

## Tiles

### The grid
*   Four columns on phones (eight on the wide Bluetooth layout), 8 dp gaps. Every row has the same height: 64 dp, scaled with the system font size. The mockups draw rows at varying heights; that isn't part of the design.
*   A tile spans any whole number of columns and rows.
*   Tiles are laid out in order, flowing left to right and filling gaps (a dense flow), so a mixed set of sizes packs without avoidable holes.
*   A tile can change size at runtime, always by whole rows or columns. Whoever owns the grid (the dashboard) sets the new span, and the tiles after it slide away or back. The same goes for leaving a tile out, as for a command the car doesn't have.
*   The grid scrolls vertically under the pinned header. On the Bluetooth tier it is the whole screen.

### Tile types
*   A **tile** displays a state or a constant value.
*   A **command tile** can also show a state, and tapping it sends a command.
*   An **advanced tile** has its own UI and logic. It can have several buttons that send different commands, and it can resize itself. Climate is one. A chart is another, built per chart rather than as one generic graph tile.

### Kinds and sizes
Each kind declares the sizes it supports; bigger sizes show more.

| Kind | Sizes (columns × rows) | What it shows |
|---|---|---|
| Command | 1×1, 2×1 | An icon and, by default, a one-word title. Its state is shown by fill and icon change (lock open or closed). At 2×1 it also shows a caption with the state. |
| State | 1×1, 2×1, 2×2 | A value with a label. 2×1 adds a sparkline; 2×2 adds a large value, a note and a chart. A value that needs attention (a low 12V battery) turns to the danger colour, with a warning icon next to the label. |
| Battery or Fuel | 4×1, or 4×3 when open | Level, range and charging state in one tile (see below). When the car's charge limits can be set, a tap opens it to set them. |
| Climate | 4×1, or 4×3 when on | The climate bar and, when on, the target and extras. |
| Car view | 2×2, 4×2 | The 3D hero as a tile. |

Kinds are layouts. What a tile shows is up to the platform, so a command tile can carry a live value, a state tile can have a button and so on. The mockups contain only examples; the real tiles are designed per platform.

### Content can depend on state
A tile may show different content by state while keeping its place and size. The Battery tile is the example:

| State | Battery tile |
|---|---|
| Not charging | The level in %, the range, and the level bar with a tick at the AC charge limit |
| Charging | `Charging · 7.2 kW`, the time to the limit (`1 h 05 to 80%`), and the same bar with a tick at the limit that applies, AC or DC |
| Exporting power (V2L) | Not mocked; it should show the outgoing power in the same place |

### Charge limits
A tap on the Battery tile opens it, and a tap on its top row closes it. This only lasts until the app restarts, and the tile is closed while the layout is edited. Open, it has two sliders on the level bar, on the bar's own 0 to 100 % scale: AC above and DC below, each a tall handle with its limit (`AC` over `80%`). Dots on the bar mark the limits the car accepts, and the handles snap to them.

*   Dragging moves a handle by as much as the finger moves, from anywhere on its side of the bar. Letting go sends the limit. A tap does nothing, so a stray one can't change a limit.
*   The handle stays where it was left and pulses until the car answers, which can take several seconds: the device answers once the car reports the new limit. If the car doesn't take it, the handle goes back, red for a moment, and a message says why.
*   Greyed out like any command when it isn't available; a tap or a drag then says why. When the car can't set limits at all, the tile doesn't open.
*   Closed, the tick is the AC limit, or the DC one while DC charging.

### Command tile states
| State | Look |
|---|---|
| Idle | Frosted surface |
| On / active | Accent-container fill |
| Pending | Border in the accent colour and a pulsing fade until the `CommandResponse` arrives (or the timeout, 15 to 20 s). The connection pill spins too. |
| Unavailable | Greyed out and does nothing, while the device reports the command unavailable ([command availability](architecture.md)) or it can't be sent over this transport. A tap opens the [phone validation](ui-screens.md#phone-validation) when that is what's missing. Otherwise it gives the reason: control isn't approved, it needs Bluetooth, or the one the device reports ("The car isn't in Ready."). Without any it says "Not available right now". |
| Error | The tile flashes red and shakes, and a snackbar gives the reason. Not mocked. With reduced motion it holds a red border briefly instead of shaking. |

*Titled* (default) and *icon-only* buttons are both supported, per platform with a user override in settings. Icon-only buttons still need an accessible label that includes the state (for example "Doors, locked").

### Climate tile
One bar the height of a button row. It always shows the title, "Inside 19.5° · Outside 12°" and a power button. While a command is pending only the power button pulses; the temperatures stay.

When climate is on, the tile grows by two rows and a panel unfolds under the bar:
*   A full-width target-temperature stepper (− value +).
*   A row of small icon buttons for the platform's climate extras (windshield defrost, rear defrost, steering-wheel heater, seat heating). Seat heating shows its level (off/low/medium/high) as three dots and carries an L or R tag.

The extras are part of the same climate command, so they are only offered while climate is on. Which extras exist, and which side is the driver's, come from the vehicle description. Confirm per car whether the car accepts them with climate off. The tile is the only one that cannot be resized.

![Bluetooth, climate on](ui/images/ble-dark-climate-on.png)

### Default layouts and persistence
*   Every platform ships a default layout for each tier, so nobody starts with an empty screen. Defaults reference tiles by stable id.
*   The user's layout is saved per vehicle and per grid. Switching vehicle switches layout.
*   A new app version that adds tiles does not insert them into a saved layout. They show up in the "Add a tile" list.
*   "Reset" restores the platform's default.

### Editing
Each grid is locked, or editable implicitly or explicitly. An **explicit** grid ends with a small tile with a dotted border and a pencil. On both kinds, holding a tile starts editing, and the same hold can go on to drag it.

In edit mode:

*   Every tile gets a dashed outline and is dimmed under an overlay holding an **×** (remove) and, if the tile has more than one size, a **size badge** (for example `1×1`). The two sit in opposite corners so that their touch targets stay apart on a 1×1 tile. Tapping the badge cycles through the sizes the kind supports.
*   Hold a tile and drag to move it; the other tiles reflow as it passes. Commands do not run while editing.
*   One 2×1 tile at the end of the grid holds **+**, **Done** (check) and **Reset** (undo arrow), so they always share a row. On an implicit grid it is only there while editing. A hint line follows it.
*   **+** opens the **Add a tile** sheet: the tiles not on the dashboard, for example the Car view tile or a stat that was removed. A tile whose command the car lacks is greyed out there, the only place it can be seen.
*   Every change is saved at once. Reset asks for confirmation, then leaves edit mode.
*   Pull-to-refresh is off while editing.
*   The last tile of an implicit grid can't be removed, since there would be nothing left to hold.

Because dragging alone is not accessible, every tile also has "Move earlier" and "Move later" screen-reader actions, and every control has a label. Dragging doesn't scroll the page yet, so a move past the screen edge takes more than one drag.

The screenshot predates the single controls tile and the sheet.

![Edit mode](ui/images/ble-dark-edit.png)

## States and edge cases
*   **Not connected / stale.** The pill says Offline and when the device was last seen. **Car asleep:** while connected, the pill says so once the car hasn't sent data for 15 s; the values are then what it last reported. Values from the last snapshot stay on screen but must not look live (dim them, or mark them). This overlaps with [Show stale or asleep vehicle state](https://github.com/OpenCarControls/mobile-app/issues/29).
*   **Command pending.** The tile that sent the command pulses and the pill's dot spins. Other tiles stay usable unless the platform forbids concurrent commands.
*   **Unavailable commands.** The device reports which commands it accepts right now, and the app greys out the rest (done in [#56](https://github.com/OpenCarControls/mobile-app/pull/56)). See the Unavailable state in [Command tile states](#command-tile-states).
*   **Banners.** One banner slot sits at the top of the tile area on both tiers, under the header, in the accent container colours with an icon, a title, one sentence and one action. Only the most important banner shows, in this order:

    | Banner | When | Action |
    |---|---|---|
    | Wrong vehicle platform | The device reports a different platform (`vehicleStateProvider` sets `mismatchedPlatformId`) | Unpair |
    | The device has a new identity | The device reports a key other than the one pinned for this vehicle (`deviceIdentityMismatchProvider`, see [Secure channel keys](architecture.md#secure-channel-keys)) | Unpair, or trust the new identity |
    | The device no longer knows this phone | Repeated early drops (`bleBondLostProvider`) | Help, or pair again (keeps the vehicle's settings) |
    | Control isn't approved | The car is identified but the CAN read-write approval is missing or for another car (`canAccessNeedsApproval`) | Review: the approval dialog |
    | Validate this phone | This phone is bonded but not validated in this car ([phone validation](ui-screens.md#phone-validation)) | Validate: the validation flow |
    | Can't reach the car remotely | The [MQTT relay](mqtt-relay.md#errors) is the link and reports a problem: broker unreachable or refusing, certificates, or the device not answering | Broker settings |

    The approval and validation banners only show over Bluetooth, since both are BLE-only. While either shows, vehicle command tiles are greyed out.
*   **Charging.** The charge-port tile is on, the Battery tile shows the charging state, and on the remote tier the hero shows the cable and the port glow and the status line shows the charging text.
*   **Driving.** On the remote tier the hero shows the car on an advancing road, the speed is shown at the top right and the status line says Driving; charging text is hidden. On the Bluetooth tier a Speed tile shows the speed.
*   **Units.** Distance, speed, temperature and tire pressure follow the car's units (km/miles, °C/°F, psi/kPa/bar). The climate target steps in the car's own steps (for example 1 °F). Keep the existing formatting helpers' behaviour.
*   **Pull to refresh.** Pulling anywhere on the dashboard retries the BLE connection, as before; "Reconnect Bluetooth" in the connection popover offers the same action.
*   **Settings.** The settings button opens the settings screen, replacing the old overflow menu (see [Settings](ui-screens.md#settings)). Debug-only entries and the debug drawer (a long press on the vehicle name) stay behind `kDebugMode`.

![Driving](ui/images/driving.png)
![Offline](ui/images/offline.png)
![Control not approved](ui/images/ble-approval-needed.png)

## Vehicle description
Each platform declares what the shared screen shows, in its `VehicleDefinition` (see [Architecture](architecture.md#vehicledefinition-libmodelsvehicle_definitiondart)):

*   **Identity:** display name, platform label, [skin](ui-theming.md), hero builder ([3D hero](ui-hero.md)).
*   **Energy:** one or two levels, each battery or fuel, with accessors for the level and the range.
*   **Tile catalog:** every tile the platform offers, each with a stable id, a kind, the sizes it supports, its tier (basic or advanced), a label, an icon and accessible label, its content builder (value, caption, chart data) and its command, if any. A tile may show state, send a command, or both.
*   **Default layouts:** an ordered list of `(tile id, size)` for each tier.
*   **Climate:** whether present, target range and step (in °C and the car's own steps), the inside and outside temperature accessors, and the list of extras (id, icon, kind: toggle or leveled, side tag).
*   **Header:** the level and range for the header row, and the status line for the remote tier.
*   **Icons:** a tile's or extra's icon is a Material Symbol or a custom vector drawing, each with an on and an off look, since Material Symbols has nothing for the trunk, the frunk or a car window. Icons belong to the tile, not the skin.
*   **History:** chart tiles and state sparklines draw series the app records from live state, in memory, for the last 30 minutes. Nothing stores them across app runs yet.

Rules from the repo that still apply: merge incoming state with `mergeFromMessage`, take `source_device_id` from `bleSourceDeviceIdProvider`, import UUIDs and IDs from generated constants, and keep debug-only paths behind `kDebugMode`.

The tiles themselves are designed one by one for each platform; the mockups only show the system they live in.

## Not yet placed
The old per-vehicle screens showed things the mockups do not place. The platform catalogs now offer them all as tiles, though not every one is in a default layout: odometer, per-door and per-window state, frunk and trunk state, and the advanced E-GMP values (gear, power state, pack voltage, the battery power chart). Gaps left by the move from the old per-vehicle screens, to look at later:

*   The E-GMP Battery tile (`battery_preconditioning`, 1×1, Bluetooth only) shows the battery temperature large (the average of the coldest and warmest modules), with a heating coil and the preconditioning state under it (Disabled, Starting, Enabled), whether the car or the device started it. The coil turns orange (the `heat` token) while the heater is on. A tap starts or stops the device's manual preconditioning; while the car preconditions on its own the tile is greyed out and a tap says so. It replaces the pack temperature chart and the preconditioning state tile.
*   The E-GMP command tiles (doors, charge port, lights, windows) and the climate tile are left out of the catalog until the firmware implements their commands; a Temperature tile shows the cabin and outside temperatures side by side meanwhile. The definitions are kept, ready to add back.
*   The E-GMP Windows tile closes the windows when any is open and vents them otherwise, where the old dashboard asked with a vent-or-close sheet. The windows are to be reworked.
*   V2L shows as "Exporting power" in the status line and the Battery tile, which is not mocked (the old screen said "V2L Active").
*   The fuel glyph has no fill yet, since no platform has a tank.
*   Stale tiles are dimmed but screen readers aren't told; the pill says the state is offline.

Still to come as catalog entries: the further E-GMP values ([#35](https://github.com/OpenCarControls/mobile-app/issues/35)) and tire pressures and the 12 V battery ([#34](https://github.com/OpenCarControls/mobile-app/issues/34)).

## Accessibility
*   Touch targets are at least 44 dp. The vehicle name and the edit tile need padding to reach this; the mockups draw them small.
*   Text contrast 4.5:1, large text and component boundaries 3:1. Skins must pass (see [Theming](ui-theming.md#contrast)).
*   Every icon-only control has a label; stateful tiles announce their state.
*   Colour is never the only state indicator. Fill is paired with an icon change or text.
*   Honour the system's reduce-motion setting: no pulsing, spinning, shaking, scrolling road or camera glide.
*   Editing needs a non-drag way to move tiles.
*   The tile grid must stay reachable with large system font sizes (it scrolls; on the remote tier the hero box shrinks to its minimum).

## Mockups and screenshots
The mockups are in [`ui/mockups`](ui/mockups/README.md); the screenshots were rendered from them. They are a design reference, not pixel specs: icons and glyphs are demo drawings, all values are made up and the real UI uses standard icons.

| | |
|---|---|
| ![Remote, dark](ui/images/remote-dark.png) Remote, dark | ![Bluetooth, driving](ui/images/ble-driving.png) Bluetooth, driving (Speed tile, Battery tile without charging) |
| ![ICE, remote, icon-only buttons](ui/images/ice-remote-icon-buttons.png) ICE, remote, icon-only buttons | ![ICE, Bluetooth](ui/images/ice-ble-dark.png) ICE, Bluetooth (fuel tile and level) |

Design explorations that led to these choices:

![Level indicator options](ui/images/ideas-level-indicator.png)
Level indicator options. A (battery glyph beside the number) was chosen.

![Control button options](ui/images/ideas-control-buttons.png)
Control button options. Both were kept: A (icon-only) and B (icon + title) are a per-platform choice, B by default.

## Open questions
*   Tap on the level to swap percent and range?
*   Do the climate extras work with climate off on each car? (Assumed no.)
*   Per-tile configuration is not designed.
*   Is 64 dp the right row height? Stat tiles fit one line of label and a value, and 2×2 tiles are shorter than the mockups draw them.
*   Should the remote tier's first row be a separate grid with its own row height, as quick command shortcuts?
*   The level and range appear in both the header and the Battery tile. Keep, or drop one?
*   Is the remote hero box minimum height right on small phones and with large fonts?
