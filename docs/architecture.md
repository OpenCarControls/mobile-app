# Architecture

Flutter mobile app for an ESP32 car controller: BLE when near the car, the LAN on the same network, and an MQTT broker as a relay when remote. `contracts/` is a git submodule with the protobuf definitions and TOML metadata shared with the firmware.

Related docs: [BLE & pairing](ble.md) · [Firmware updates](firmware-update.md) · [Code generation](code-generation.md) · [Releases](releases.md)

## VehicleDefinition (`lib/models/vehicle_definition.dart`)
Abstract class tying constants, proto types, the dashboard description and the stub transport together. Concrete implementations live in `lib/cars/<vehicle>/` (currently `egmp` and `virtual_car`). Add a new one to `availableVehiclesProvider` (`lib/providers/selected_vehicle_provider.dart`) to register it.

Key methods: `decodeBasicState(bytes)`, `decodeAdvancedState(bytes)`, `buildHero(context, snapshot)`, `buildDebugDrawer()` (debug builds only), `createStubTransport()`, and `notificationRules`, the changes of the basic state the background check notifies about (see [Notifications](mqtt-relay.md#notifications)). A definition also returns its `skin` (see [Theming](ui-theming.md)).

It also describes the vehicle for the shared dashboard ([Vehicle description](ui.md#vehicle-description)): its display name and platform label, hero, display units, energy stores, header status line, climate, its tile catalog (`lib/models/tile_catalog.dart`) and a default layout per tier. Tiles carry data accessors and commands, not widgets, so the shared tile widgets draw every platform alike; only chart tiles and custom tiles (`CustomTileDefinition`, for a layout no shared tile has) bring their own builder, and a command tile may bring its own face (`CommandTileDefinition.content`) while the shared command behaviour (greying out, pending, failure) stays. A platform's simple tiles live together in its `catalog.dart`; each custom one (climate, energy, a chart, a custom tile, a command with its own face) gets its own file in the platform's `tiles/` folder, with the helpers only it uses. `test/vehicle_catalog_test.dart` checks every registered vehicle's catalog and layouts.

## Wire protocol
`AppToDevice` / `DeviceToApp` envelopes carry vehicle-specific bytes. The receiver decodes using `platform_id` (a CRC32 from the vehicle's `meta.toml`). The same wire format is used over BLE and MQTT. State fields are `optional` — always **merge** updates: `_masterState.mergeFromMessage(incoming)`.

## Transport (`lib/transport/car_transport.dart`)
```dart
abstract class CarTransport {
  TransportType get transportType; // ble | lan | mqtt | stub | http | none
  Stream<DeviceToApp> get messages;
  Future<void> send(AppToDevice message);
  void dispose();
}
```
*   `ble` / `stub` / `http` — full access (basic + advanced state/commands).
*   `lan` — the remote tier like MQTT (basic state and basic commands only), over the secure channel (see [LAN direct](#lan-direct)). Advanced and system commands stay Bluetooth-only: `TransportType.isRemote` and `TransportType.carriesSystemCommands` gate them, and `TransportType.link` (Bluetooth or remote) is what the UI names.
*   `mqtt` — the [MQTT relay](mqtt-relay.md): the secure channel through the broker the user set, the remote tier like the LAN (basic state and basic commands; advanced commands refused by the device, system commands by the app).
*   `none` — no link: out of Bluetooth and LAN reach, with no relay to use (no broker set, or remote access not set up yet). The UI is the remote tier's, offline; no command can be sent, and `send` throws. It is not `stub`, which stands in for a connected device.

**Selection order (debug):** HTTP (if `transportPreference == http` in `pairedVehicleProvider`) → BLE (if `BleReady`) → LAN (while `lanLinkProvider` holds a link) → the MQTT relay, when the vehicle has broker settings, a pinned device identity and an enrolled client key → `none`. The HTTP branch is compiled away in release builds via `kDebugMode`. Android allows cleartext (plain HTTP) traffic only in debug builds: `android:usesCleartextTraffic` lives in `android/app/src/debug/AndroidManifest.xml`, not the main manifest. `vehicleStateProvider` uses `ref.watch(carTransportProvider)` to re-subscribe on transport switch.

### LAN direct
The app reaches the device over TCP on the local network (contracts `docs/lan.md`), with the secure channel on the connection: `LanCarTransport` (`lib/transport/lan_transport.dart`) only returns once the handshake with the pinned device key succeeded, so an address is only a hint and a wrong host just fails. The constants come from `lan_constants.g.dart`.

*   **When:** `lanLinkProvider` searches while Bluetooth isn't ready, the vehicle has a pinned device identity and an enrolled client key, and the phone has a private IPv4 address on an interface that isn't mobile data. It only runs on Android and iOS. It searches again after 2 s, 5 s, 15 s, 30 s, then every minute while nothing answers, soon after the link drops, and right away when the app comes back to the foreground with no link. While Bluetooth is connecting (at app start, or right after it dropped) the first search waits `lanBluetoothGrace`, so a car in Bluetooth range isn't reached over the LAN first. It owns the link: `carTransportProvider` returns it but never disposes it, and the provider drops it when Bluetooth is ready again.
*   **Where** (`lib/transport/lan_discovery.dart`): only the address the user entered in settings (Wi-Fi address) when there is one, with no fallback (a wrong one stays wrong); otherwise the contract's order: an mDNS query for the service (a legacy unicast query to the mDNS group, so no multicast lock or plugin is needed, keeping instances whose `id` TXT is the device's key ID), the UDP broadcast probe naming the key ID, and the last known address. An address that failed isn't tried again in the same search. The address the link came up on, and the one the device reports in `SystemState.lan_address` over any local link, are kept as the last known address.
*   **Over the link:** the remote tier, like MQTT: the device sends the basic state only (as it changes, not throttled) and refuses advanced commands, and the app holds advanced commands back and refuses system commands before sending. Keepalives go out when the link is idle for `keepalive_seconds`. The device repeats its system state every `system_state_repeat_ms`, so the link is closed (and searched for again) when nothing arrives for `receive_timeout_ms`. The dashboard uses the remote tier and the pill says Remote; only the connection log names the transport ("Wi-Fi connected", "Wi-Fi link lost", and "Connected over Wi-Fi" in its panel).

## UI architecture
Every vehicle shares one dashboard, built from its description; the design is in [UI design](ui.md). Support for several paired vehicles (which changes the single-vehicle pairing state described here) is specified in [Other screens](ui-screens.md#vehicles).

Entry: `main.dart` loads `PairedVehicles` and the device ID at startup, then `AppEntryRouter` routes to `PairingWizardScreen` (unpaired) or `DashboardScreen` (paired). It reacts to `pairedVehicleProvider`, so unpairing returns to the wizard automatically. The wizard connects using the shared BLE service UUIDs, then picks the vehicle whose `platformId` matches the device's first message that carries one, so the stored `vehicleId` is always a supported `platformName`. The first-run wizard stays up after pairing for its set-up steps (`wizardSetupPendingProvider`), and takes the vehicle's skin as soon as it is paired. If the stored `vehicleId` isn't supported by the build, `selectedVehicleProvider` is null and the wizard is shown.

### Platform mismatch
**Several vehicles:** only the current vehicle has live links and live state. Switching rebuilds the providers that depend on its id, and each one ends the previous vehicle's link first: `bleConnectionProvider` waits for the old connection to be cancelled before connecting. Everything stored per vehicle is keyed by `storageKey`, which is the vehicle's id, so two vehicles of the same platform stay apart. An install from before several vehicles were supported migrates on first launch and keeps its platform name as its id, so what it had stored stays its own. Pairing a device that is already in the list replaces its entry, keeping its id, name and LAN address, and sends its broker settings to the device again (see [Pairing again](ble.md#pairing--connection-model)). Unpairing deletes everything stored for that vehicle.

If a paired device later reports a different non-zero `platform_id`, `vehicleStateProvider` ignores its messages and sets `VehicleSnapshot.mismatchedPlatformId`. The dashboard's banner slot then shows a banner that offers to unpair. The app never unpairs on its own.

### Key providers

| Provider | Purpose |
|---|---|
| `availableVehiclesProvider` | All supported vehicles |
| `selectedVehicleProvider` | Computed from `pairedVehicleProvider`; null when unpaired or the vehicle is unsupported |
| `pairedVehiclesProvider` | Source of truth for pairing state (`PairedVehicles`: the list and the current vehicle's id); pairs, switches, renames and unpairs |
| `pairedVehicleProvider` | The current vehicle's `PairedVehicleConfig?` |
| `initialPairedVehiclesProvider` | Pre-loaded state injected at startup |
| `currentVehicleNameProvider` | The user's name for the current vehicle, or its platform's |
| `vehicleListProvider` | Every paired vehicle with its name, platform, last known `VehicleSummary` and whether it is current, for the switcher and the Vehicles screen |
| `vehicleSummariesProvider` | Each vehicle's last known level, range and update, by `storageKey`, for the vehicle lists |
| `bleConnectionProvider` | BLE connection lifecycle (`BleConnecting`/`BleReady`/`BleDisconnected`) |
| `bleSourceDeviceIdProvider` | Stable per-device BLE ID (overridden at startup) |
| `carTransportProvider` | Active transport instance |
| `transportTypeProvider` | Cheap `TransportType` watch for UI gating |
| `themeModeProvider` | The user's theme mode (system, light, dark), saved in `SharedPreferences` |
| `initialThemeModeProvider` | Pre-loaded theme mode override injected at startup |
| `currentSkinProvider` | The current vehicle's skin, or the default one when no vehicle is known |
| `vehicleStateProvider` | `VehicleSnapshot` + `sendBasicCommand()` / `sendAdvancedCommand()` / `sendSystemCommand()` (BLE only, but for `GetStateKeyCommand`) / `applyLastKnownState()` |
| `sealedStateProvider` | The current vehicle's state key: fetches a new one when the device reports another epoch, and opens the broker's retained state as the last-known state. See [Last-known state](mqtt-relay.md#last-known-state) |
| `notificationSettingsProvider` | The vehicles with notifications on (Android), saved in `SharedPreferences`; schedules the background check |
| `canAccessStateProvider` | The device's CAN access state (`SystemState.can_access`), from the current connection only: null until reported on it, cleared on every transport or connection change, never cached |
| `canBusHealthProvider` | Each CAN bus's health by bus id (`SystemState.can_bus_health`): the device's status for the last few seconds and its counters since boot. From the current connection only, like `canAccessStateProvider`; BLE only. `AppEntryRouter` listens to it from the start, so the report sent when the app subscribes is kept for the settings |
| `canAccessActionsProvider` | Approves or withdraws vehicle control and toggles the developer write lock |
| `phoneAccessStateProvider` | What the device allows this phone (`SystemState.phone_access`): its trust level, whether the car has a validated phone, its validation session. From the current connection only, like `canAccessStateProvider` |
| `clientKeyEnrollmentProvider` | Enrolls this phone's client key with the device and pins the device identity, over Bluetooth once the phone is validated. `AppEntryRouter` listens to it from the start. See [Secure channel keys](#secure-channel-keys) |
| `deviceIdentityMismatchProvider` | The identity the device reported when it differs from the pinned one, for the dashboard banner; in memory only |
| `phoneValidationActionsProvider` | Lists the validation methods and the paired phones, and starts, answers or cancels a validation |
| `commandAvailabilityProvider` | Which commands the device accepts now (`SystemState.command_availability`), from the current connection only: null until reported on it, cleared on every transport or connection change and when the device goes quiet, never cached. Over the LAN and the relay it covers the basic commands |
| `deviceFirmwareProvider` | What the device reports about its firmware (`SystemState.firmware`), from the current connection only; also from a device of another platform. BLE only |
| `firmwareUpdateProvider` | The firmware update under way, or how the last one ended; installs and cancels. See [Firmware updates](firmware-update.md) |
| `availableFirmwareProvider` | The newest release for the current vehicle when it is newer than what the device runs |
| `devicePlatformSyncProvider` | Follows a device that was moved to another car. The app listens to it from the start |
| `developerOptionsProvider` | Whether older firmware versions are offered, saved in `SharedPreferences` |
| `pendingCommandsProvider` | The commands waiting for the vehicle's answer, kept across link changes |
| `vehicleHistoryProvider` | Recent values of the series the paired vehicle's tiles draw (charts, sparklines), sampled from live state only, in memory |
| `commandUiStateProvider` | `enabled`, `disabled` (greyed out) or `hidden` for one command, from the availability and the remembered unsupported commands |
| `unsupportedCommandsProvider` | The commands each vehicle reported `UNSUPPORTED`, saved in `SharedPreferences` |
| `savedLayoutsProvider` | The user's dashboard layouts, per vehicle and grid, saved in `SharedPreferences` |
| `dashboardLayoutProvider` | The layout a tier's grid shows on the current vehicle: the user's, cleaned up against the catalog, or the default |

`VehicleSnapshot` fields (`basicState`, `advancedState`) are typed as `GeneratedMessage`; the vehicle's catalog accessors cast them. They are decoded once per message and merged via `mergeFromMessage`.

Commands complete when a `CommandResponse` with the same `message_id` arrives, or fail after `commandResponseTimeout` (from the contracts, by transport: 15 s, 20 s over the relay). Command IDs start at a random value below 2^32 on each launch; relay heartbeats use IDs from 2^32 up so a response can never match a heartbeat. `CarTransport.send` throws `CarTransportException` when it can't send (e.g. the relay offline, or a system command on a remote link), so the UI shows the error at once instead of waiting for the timeout.

**When the link changes with a command in flight**, `pendingCommandsProvider` decides from the command's delivery kind (`VehicleDefinition.commandDelivery`, declared in the contracts' `meta.toml`; see the contracts' `docs/commands.md`). It outlives the link, unlike `vehicleStateProvider`'s subscription.
*   **A target value** (lock, charge limit) is sent again with the same `message_id`, once the vehicle was heard from on the new link: a basic command on any link, an advanced one only over Bluetooth. With no link yet it waits for one. The device drops it, unanswered, if it already got the first.
*   **Everything else**, system commands included, fails at once with `CarLinkLostException`. So does a target value the new link doesn't carry, one for a vehicle that is no longer the current one, and one still without an answer when the timeout of its first send runs out, which a resend doesn't extend.
*   `CarLinkLostException` means the result is unknown: the SnackBar says the command may or may not have gone through, the connection activity "Result unknown", and the state, which the device sends on every new link, shows what happened.

`debugOverrideBasicState()` (debug builds only) replaces the basic state locally; the E-GMP debug drawer uses it to exercise the UI and 3D animations.

### Vehicle control (CAN read-write)
The device only listens to the car until three things hold (firmware `docs/can.md`, "Read-write policy"): it has identified the car, the owner has approved control of that car, and, in development firmware builds, the developer write lock is unlocked (it locks again at every restart). The app reads why from `canAccessStateProvider` and changes it with `canAccessActionsProvider`, both over BLE only:

*   The dashboard's banner slot shows a banner when the car is identified but control isn't approved, or was approved for a different car, and opens the approval dialog. It comes after the platform-mismatch and bond-lost banners.
*   `showCanReadWriteApprovalDialog` shows the risks and only sends the approval once the owner ticks "I understand the risks". The approval belongs to the car the device is plugged into; the device keeps it across restarts and phone changes.
*   `CanAccessSection` shows the state and the reason in words (`canAccessSummary`), approving and withdrawing the approval, and the developer write lock switch when the firmware reports `dev_lock_available`. The settings screen shows it.

`CanBusHealthSection` (settings, Bluetooth only) lists each bus the device reports with its status in words (`canBusStatusLabel`, `canBusStatusHint`, e.g. "No valid frames: the device can't read this bus") and its counters: the frame rate over the last few seconds (`frames_per_second`), then errors, overruns and bus-offs since the device started. A bus whose driver doesn't report is absent (firmware `docs/can.md`, "Bus health").

`canAccessStateProvider` listens to the transport itself rather than reading `VehicleSnapshot.system`: the snapshot is restored across transport switches and cached across restarts, so its `can_access` could show "Control enabled" for a device that has since restarted read-only. The device repeats the access state every few seconds, so a new connection gets it quickly.

While the device is read-only it refuses basic and advanced commands with a failed `CommandResponse` whose message gives the reason (e.g. "command rejected: the device is read-only: the developer write lock is locked"); the command's future fails with a `CommandRejectedException`, which carries the whole `CommandResponse` and reads as that message. Tiles send commands through `sendVehicleCommand` (`lib/widgets/vehicle_command_feedback.dart`), which shows the reason in a SnackBar, with a "Review" action opening the approval dialog when control still needs approving.

The device never sends the car's VIN or fingerprint, so the dialog can't name the car.

### Phone validation
Pairing doesn't prove a phone is the owner's, so the device only accepts vehicle commands from a phone validated in the car (firmware `docs/ble.md`, "Phone trust"). Over BLE, every command is reported unavailable until then, and the dashboard stays on the remote tier. `PhoneValidationScreen` is the flow (see [Other screens](ui-screens.md#phone-validation)), on top of:

*   `phoneAccessStateProvider` holds the phone's trust level, whether the car has a validated phone, and its session. It listens to the transport itself, like `canAccessStateProvider`, for the same reason: a cached "validated" must never show. Its fields merge as usual, except the session, which replaces the previous one. The device reports the session whole and leaves it out once the phone has none, and zero values (no attempts left, no time left) aren't on the wire, so merging would keep old values.
*   `phoneValidationActionsProvider` sends `ListPhoneValidationMethods`, `StartPhoneValidation`, `SubmitPhoneValidationCode`, `CancelPhoneValidation` and `ListPairedPhones` through `sendSystemCommand`, so they are refused over MQTT without sending anything. They return what `CommandResponse.system_result` carries; `ListPairedPhones` gives `PairedPhoneInfo`s, with each phone's trust and which one is this phone.
*   A refused command throws `CommandRejectedException`. `validationSession` is the session and its attempts left after a wrong code; `validationRefusal` is the reason for any other refusal, with the cooldown left. `needsValidation` is true for `COMMAND_STATUS_CODE_REJECTED_NOT_VALIDATED`: a vehicle command from a phone that isn't validated or, once a phone is validated for this car, the approval or removing a validated phone. `sendVehicleCommand` then says the phone needs validating in the car. Since such commands are greyed out, the app only gets this when its availability is out of date.
*   The limits (`[ble.phone_validation]` in `transport.toml`) are generated with the other constants as `kBlePhoneValidation*`, for the instructions. The session messages carry the time and attempts left.
*   `phoneValidationMethodText` maps each `method_id` to the app's text, with a generic text per kind for an id the app doesn't know.

### Secure channel keys
The secure channel (contracts `docs/secure-channel.md`) lets the app reach the device off Bluetooth, over a link it doesn't trust (LAN, relay). It rests on two keys, both exchanged over the bonded Bluetooth link:

*   **The app's client key:** one X25519 key pair per install, made on first use by `ClientKeyStore` (`lib/secure/client_key.dart`) and kept in `flutter_secure_storage` (Android Keystore), never in `SharedPreferences`. Tests use an in-memory `SecretStore`.
*   **The device identity:** the device's X25519 public key and key ID (`SystemState.device_identity`, and the answer to `EnrollClientKey`). `PinnedDeviceIdentity.fromReport` (`lib/secure/device_identity.dart`) only accepts a 32-byte key whose key ID matches it. The app pins it per vehicle in `PairedVehicleConfig` (`devicePublicKey`, `deviceKeyId`), with the client key the device last accepted (`enrolledClientKey`), so unpairing forgets all three.

`clientKeyEnrollmentProvider` does the enrollment, over Bluetooth (and the debug HTTP transport) only. On each connection, once `phoneAccessStateProvider` reports the phone validated, it lists the paired phones and sends `EnrollClientKey` (kind phone, labelled with the phone's model, cut to `max_client_label_bytes`) when the device doesn't list this phone with a key, no identity is pinned, or the device last accepted another client key. A failure leaves it for the next connection. The device answers with its identity, which the app pins if it has none.

A reported identity that differs from the pinned one (the device was erased or replaced, or isn't the same device) is never pinned silently: `deviceIdentityMismatchProvider` holds it, nothing is enrolled, and the dashboard shows "The device has a new identity" with Unpair or Trust new identity. Trusting it pins the new key, forgets the enrolled client key and enrolls again.

### Secure channel session
`lib/secure/` holds the client side of the channel itself, pure Dart with no Flutter imports, so it runs in tests and can move to a background isolate. The LAN transport runs it over a socket; the relay transport will plug it in too.

*   `noise_ik.dart`: the `Noise_IK_25519_ChaChaPoly_BLAKE2s` initiator, synchronous on the `cryptography` package's Dart implementations (X25519, BLAKE2s, ChaCha20-Poly1305), with HMAC and HKDF written out as the Noise spec defines them. It refuses a low-order device key, like the device.
*   `secure_frames.dart`: building and parsing frames (anything malformed parses to null and is dropped), the 64-counter `ReplayWindow`, and the 2-byte length framing of stream transports (`encodeStreamFrame`, `StreamFrameDecoder`).
*   `secure_session.dart`: `SecureHandshake` (a random session ID and ephemeral key per handshake) gives a `SecureSession`, which seals `AppToDevice` and keepalives and opens frames into a `DeviceToApp`, a keepalive, or a drop with its reason. `SecureChannel` keeps a session up over any `SecureFramePipe`: it handshakes on first use, after the session idled out or ended, when the device answers a frame with "unknown session" (only a hint, so the old session stays meanwhile), and once a session passes `kSecureRehandshakeAt` (90 %) of its lifetime or message count, keeping the old session until the new one is up and still reading late frames on it. A handshake the device doesn't answer within `handshake_timeout_ms` fails with `SecureHandshakeTimeoutException`, whose text tells the user to connect over Bluetooth: the device stays silent for a key it doesn't know (the phone was removed or the device erased), and a wrong pinned key gives no usable answer either.

Tests check it against the contract's `docs/secure-channel-vectors.json`, read from the `contracts/` checkout, and against a fake device in `test/support/fake_secure_device.dart`.

### Command availability
The device decides which commands it accepts right now and reports it (firmware `docs/commands.md`, "Command availability"): `SystemState.command_availability`, over BLE and over MQTT (basic commands only), repeated every few seconds. The app greys out the tiles of commands the device doesn't accept, and the dashboard leaves out the tiles of commands reported `UNSUPPORTED` (not on this car; nothing sends that yet), so the tiles after them close the gap. They stay left out in every later connection (see below). A tap on a greyed-out tile (`CommandControl`) says why (`commandUnavailableReason`): first what the app knows from the transport and the access states (needs Bluetooth, control not approved, phone not validated), else the reason the device reports with the command (`basic_unavailable_reasons` / `advanced_unavailable_reasons`), a sentence shown as is. The car's rules stay in the firmware: a tile never works out a reason from the vehicle state. A report that carries a command without a reason clears the one it had. The device rejects an unavailable command with `COMMAND_STATUS_CODE_REJECTED_UNAVAILABLE` even if the app sends it anyway, and `sendVehicleCommand` shows its reason.

*   Commands are identified by their field number in the vehicle's `BasicCommand` / `AdvancedCommand` oneof. Each vehicle keeps them in `lib/cars/<vehicle>/command_ids.dart`, read from the generated messages with `commandId` so they can't drift from the contracts. Every command tile's key comes from there; a new command is greyed out over BLE until the device lists it.
*   Like `canAccessStateProvider`, `commandAvailabilityProvider` listens to the transport itself and never reads the cached snapshot, so a cached "available" can't enable a button. It is cleared when the device goes quiet for `stateLivenessTimeout`, the same time the vehicle state takes to go stale: 30 s, or 90 s (`receive_timeout_ms`) over the MQTT relay, where the device only repeats it every 30 s. Losing the connection clears it at once. What the device would reject is enforced on the device whatever the app shows.
*   `UNSUPPORTED` is about the car, so unlike the rest it is remembered per vehicle (`unsupportedCommandsProvider`), across connections and app runs: the tile stays out before the first report and while offline. This can only hide a command, never enable one. Only an `AVAILABLE` report takes a command back, because `UNAVAILABLE` is also what the device says over MQTT and to a phone that isn't validated.
*   Over BLE, the LAN and the relay a command is enabled only while the device says it accepts it, so the buttons are greyed out right after connecting until the first report. The stub and HTTP debug transports may not report anything, so there the buttons stay enabled and the device rejects what it can't do.

### Dashboard (`lib/screens/dashboard/`)
`DashboardScreen` is the one screen for every vehicle. It reads the current vehicle's description and shows the layout from `dashboardLayoutProvider` (the user's, else `VehicleDefinition.defaultLayout`) for the tier from `dashboardTierProvider`: **remote** over MQTT and the LAN, without a link, and for a phone not reported as validated, **Bluetooth** for a validated phone over BLE or HTTP and for the stub. `dashboardTierFor` gives the link's own tier. The connection pill names the link (`TransportType.link`), and the settings sections that need system commands follow `carriesSystemCommands`. Gate on the transport type, never on the vehicle.

*   **Tiles:** `catalogGridItems` turns the layout into `TileGrid` items. Over MQTT advanced tiles are left out; a tile whose command is `hidden` is left out on both tiers.
*   **Saved layouts:** stored per vehicle and `DashboardGrid` under `PairedVehicleConfig.storageKey`, the vehicle's id. They hold only tile ids and sizes; `sanitizeLayout` drops what the catalog no longer has when reading, and tiles a newer app adds are left to "Add a tile".
*   **Editing:** each `DashboardGrid` declares its `TileGridEditing`. `DashboardScreen` swaps in the edit controls (`tile_editing.dart`) and turns each edit into a saved layout. `TileGrid` handles the drag for items with `TileDragHandlers`, and items without them stay after those that have them.
*   **Remote tier:** the hero (`VehicleDefinition.buildHero`) sits in a box between the header and the frosted tile layer. `MeasureSize` reports the header's and the layer's heights; the box takes what is left, down to `kHeroMinHeight`, after which the layer scrolls over the hero. It follows the layer's height frame by frame, so it moves with the grid's own resize animation. On wide screens (`kWideLayoutMinWidth`) the hero fills the left column and the tiles move to a side column.
*   **Bluetooth tier:** a slim header over a full-screen grid, eight columns on wide screens.
*   **Switching tier:** when the link or the phone's trust changes, the screen cross-fades straight to the other tier (instantly with reduced motion).
*   **Header** (`DashboardHeader`): the vehicle name (`VehicleNameButton`, which opens the vehicle switcher), the level rows (`VehicleDefinition.energy`), the connection pill and the settings button; on the remote tier also the speed while driving and the status line. The pill says Remote (any remote transport) or Bluetooth while the state is live, with "Car asleep" when `VehicleSnapshot.isCarAsleep` (the car's data older than `kCarQuietAfter`), otherwise "Offline · Seen …", and its dot spins while `pendingCommandControlsProvider` has a command in flight.
*   **Vehicle switcher** (`vehicle_switcher.dart`): a popover anchored to the name, listing `vehicleListProvider`. The current vehicle's line follows its live connection (`connectionLabel`, as the pill); the others show their `VehicleSummary`. Switching calls `pairedVehiclesProvider.notifier.switchTo()`, and the providers rebuild for the new vehicle (see "Several vehicles" under [UI architecture](#ui-architecture)). The Vehicles screen (`lib/screens/vehicles_screen.dart`) lists the same entries.
*   **Stale values:** `StaleValues` marks values from a past snapshot (state not live, or for an advanced tile, advanced state not live); `TileSurface` and the header dim them. The hero dims itself from the snapshot.
*   **Banners:** `DashboardBannerSlot` shows the most important of: platform mismatch, Bluetooth bond lost, control not approved.
*   **Pull to refresh** (`pullToRefresh()`) works anywhere on the page: the whole page scrolls, even where the header and the hero stay put.
*   **Settings button:** opens `SettingsScreen` (see [Settings](ui-screens.md#settings)). It completes with whether the user chose Edit dashboard, and the dashboard then enters edit mode. The sections the device has to answer for are gated by tier, so they are hidden over MQTT.
*   **System commands without an answer:** the device only answers a phone removal to refuse it, so it goes through `sendUnansweredSystemCommand`, which completes once a refusal would have arrived rather than timing out. A restart is answered (before the device restarts), so it uses `sendSystemCommand`; firmware older than the restart command never answers it, and the app then says the firmware may be too old.
*   **Debug drawer:** in debug builds, a long press on the vehicle name opens `VehicleDefinition.buildDebugDrawer()` (E-GMP has one).

## 3D hero
E-GMP's hero (`EgmpHero` in `lib/cars/egmp/hero/`, returned by `buildHero`) renders the car with [Thermion](https://pub.dev/packages/thermion_flutter) (Filament) into a Flutter texture, so Flutter UI draws over and under it like any widget. [3D hero](ui-hero.md) has the design and the reasons for the choice.

The widget takes the snapshot from the dashboard and reads no providers, as the [hero interface](ui-hero.md#interface-proposal) asks. The parts are split three ways:
*   `EgmpScene` maps a snapshot to targets: camera view, part animation positions, lights, hazards, cable and charging glow.
*   `EgmpMotion` moves towards them one step at a time: the camera glide, parts at their animation's own speed, the glow's fade and scroll, the hazard blink. It holds no engine objects, so it is unit tested.
*   `EgmpHero` runs the loop from a `Ticker` and pushes only what changed to the engine. Once nothing moves it stops the ticker and pauses rendering. While only the glow or the hazards move, it renders at a lower rate. Thermion's rate is engine-wide, so heroes request one through `thermionFrameRate` and the engine runs at the highest request.

The texture only grows: a smaller box crops it (centred) and only the camera's projection changes, because reallocating it while the box animates stretches the old frame and flashes black. Thermion has no material lookup by name, so `GlbIndex` reads the names from the GLB's JSON chunk. The workarounds this needs are listed in [Notes for the Thermion hero](ui-hero.md#notes-for-the-thermion-hero).

The box stays empty while the engine starts (well under a second), and the car fades in once it has drawn the current state. Its texture is black until then, so it is mounted but hidden. If the engine fails, the hero shows the placeholder. When the state is stale, the whole hero is grayed out. With reduced motion on, the camera snaps between views and the charging glow shows without its fade and scroll.

Thermion ships Android native libraries for arm64 only, so release APKs are built for `android-arm64`. `flutter test` runs its build hook too, which compiles the native library for the Linux host; that needs clang, libc++ and the GL, GLES, EGL, DRM and GBM headers (in the dev container and CI). The runtime model is meshopt-compressed from an uncompressed export in `assets_src/` (see its README).
