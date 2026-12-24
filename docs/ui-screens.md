# Other screens

The screens around the [dashboard](ui.md): the setup wizard, phone validation, the connection activity popover, settings and the paired phones, and vehicle switching and management. They share the dashboard's components, tokens and [skin](ui-theming.md). The mockups are in [`ui/mockups`](ui/mockups/README.md).

> **Status:** the setup wizard, phone validation, the connection activity and settings are built; the rest are designs, not the current behaviour. The wizard's overhaul ([#27](https://github.com/OpenCarControls/mobile-app/issues/27)) will add more set-up steps than the approval shown here.

## Setup wizard
The wizard (`PairingWizardScreen`) pairs a vehicle and then sets it up (see [BLE & pairing](ble.md)). After pairing it waits for the device to report its CAN access, and the car to be identified, up to 20 s. Then it shows, in order, only the steps this device and phone need:

1.  **Unlock the developer write lock**, when the device reports the lock (development firmware) and it is locked. It doesn't wait for the car; once unlocked, the wizard waits for the car again. Without it, development firmware sends nothing to the car, the validation's code on the cluster included.
2.  **Allow control**: the CAN read-write approval, when this car needs it and this phone may give it.
3.  **Validate this phone**: opens [Phone validation](#phone-validation). The steps after it need a validated phone, so skipping it ends the wizard.
4.  **Wi-Fi**, when the device has Wi-Fi: **Set up Wi-Fi** opens [Wi-Fi](#wi-fi), which comes back on its own once the device is on the network set there (or with its **Continue** button). Once a network is set, the step shows it and its status, with **Continue** and **Change network**.
5.  **Remote access**, when the device is on Wi-Fi (or has one set) or on LTE: **Set up a broker** opens [MQTT broker](#mqtt-broker), which comes back once the broker is saved; **Home Wi-Fi only** (LAN direct, which always runs on Wi-Fi) or, with LTE only, **Bluetooth only** skips it. Once a broker is set, the step shows it, with **Continue** and **Change broker**.
6.  **Notifications** (Android), once the vehicle has a broker and they are off: what they say and how often the app checks, with **Turn on notifications**.

Every step but the last has **Not now** or **Skip**. If the car isn't identified in time, or the app is closed, settings and the dashboard's banners offer the same steps.

*   **Frame:** the step title, **Help** at the top right (as today's app bar), and a segmented progress bar with a step label ("Step 2 of 4 · Pair"). A large icon medallion in the middle, a title and one short paragraph, and full-width buttons at the bottom. The stages are Find, Pair, Set up (the steps up to the validation) and Connect (Wi-Fi, remote access and notifications).
*   **Steps in the mockup:**
    *   *Prompt:* "Put your device in pairing mode", with the button and the power-cycling case explained the way [Help](ble.md) does it, then **Start**.
    *   *Scanning:* pulsing rings around the Bluetooth icon, the time remaining, **Cancel**. Under it, the OpenCar devices Android is still paired with that the app has no vehicle for, if any: tapping one goes to *Found* without waiting for the scan.
    *   *Found:* the device name and id in a card, a note when the phone had a stale bond (the existing text, shortened), **Pair** and **Cancel**.
    *   *Set up: allow control.* The CAN read-write approval, with the existing risks text in a card and **Allow control** enabled only once "I understand the risks" is ticked. **Not now** skips it.
    *   *Timed out:* a danger-coloured medallion, the plain explanation from today's wizard (a device paired before may no longer recognise this phone), **Try again** and **Help**, and the same list of devices as *Scanning*.
    *   *Pairing* (waiting for the system dialog) looks like scanning with different text and is not mocked.
*   **Order:** the approval comes before the validation, because a validation method that shows a code on the car's display needs it. Everything the wizard offers can be done later from [settings](#settings) and from the dashboard's banners, so skipping never strands the user.
*   **Adding another vehicle:** the same wizard, with a close button and the heading "Add a vehicle". The first run has no close button, because there is nothing to go back to.
*   **Pairing again** (from the [lost-bond banner](ui.md)): the same wizard, with a close button, the heading "Pair again" and a note to forget the device in Android's Bluetooth settings first. It keeps the vehicle and its settings (see [BLE & pairing](ble.md#pairing--connection-model)).
*   **Skin:** before the vehicle is known the wizard uses the default skin. Once a platform is detected (the existing `platform_id` match), its skin can take over for the rest of the flow.
*   **Kept from today:** the connect retry, the pairing-window timeout, the stale-bond handling and the HTTP form behind `kDebugMode` (not mocked).

Messages say what to do, not what failed technically.

![Setup wizard](ui/images/wizard.png)

## Phone validation
Vehicle commands need a *validated* phone: one whose owner proved, in the car, that it is theirs, by something a stranger near the car can't do ([#60](https://github.com/OpenCarControls/mobile-app/issues/60)). A paired phone that isn't validated can use everything else (state, system commands, and the approval before any phone is validated), on the [remote layout](ui.md#the-two-tiers) with its command tiles greyed out. Validation is BLE only and belongs to the car: moving the device to another car, removing the phone's bond or resetting the bonds means validating again.

The flow is a full-screen modal with a close button, the vehicle name and, while a session runs, the time left.

1.  **Choose a method.** A short explanation ("Prove you're in the car") and the car's methods as cards, in the order the device lists them. Each card has an icon, a title and one sentence. A method the device reports as unavailable is greyed out, with no reason from the device; the card's sentence says what the method needs. The list is read again every few seconds, so a method lights up when the car allows it. When the method needs the CAN read-write approval (a code on the cluster does) and this phone can give it, the card says so, with **Review**, which opens the approval. **Not now** closes the flow.
2.  **Code entry** (a code shown in the car). A row of `code_length` digit boxes, a numeric keypad, and the session's time left. It submits by itself once every digit is in. A wrong code turns the boxes and the message red: "Wrong code. 2 attempts left." **Show a new code** starts the session again, and the car shows a new code; **Cancel** ends it.
3.  **In-car action.** Numbered instructions for the method, "Waiting for the car…", the time left and **Cancel**. The app waits for the session to end, and moves on by itself.
4.  **How it ended:**

| Ending | Screen |
|---|---|
| Validated | "This phone is validated", **Done** |
| Too many wrong codes, or a start refused during the cooldown | "Too many wrong codes", the cooldown left, during which no phone can start again; **Close** |
| Timed out | "Time's up", **Start again** and **Close** (not mocked) |
| Another phone is validating | "Another phone is validating", **Try again** and **Close** |
| Cancelled, or the car changed | Back to the method list (not mocked) |

*   **Text:** every method's title, description and instructions come from the app, keyed by `method_id` (for example `virtual_car.cluster_code`, `virtual_car.button`), with a generic text per method kind for an id the app doesn't know. No text comes from the device. The instructions in the mockup ("Press the OK button on the steering wheel") are an example.
*   **Numbers:** the session length, code length, attempts and cooldown come from the contract (`[ble.phone_validation]` in `transport.toml`) for the instructions; the time, attempts and cooldown left come from the session itself.
*   **Refusals:** the device says why it refused a command in `PhoneValidationRefusal`, and the app words it. Closing the flow during a session cancels it.
*   **Entry points:** the "Validate this phone" banner on the dashboard, a tap on a tile greyed out because the phone isn't validated, the **Validate** action on a command the device refused for that reason, the Car access section in settings, and the Paired phones screen.

![Phone validation](ui/images/phone-validation.png)

## Connection activity
Tapping the connection pill on the dashboard opens a small popover anchored to it (the dashboard is dimmed behind). It answers "what is the app doing with my car?" in plain words.

*   **Header:** the current state (for example "Connected over Bluetooth") and how long it has been connected, when the device was last seen, since when the car is asleep (when it is) and since when the state is unchanged ("Unchanged since 23:24"), plus a close button.
*   **Actions:** **Reconnect Bluetooth** (the same action as pull-to-refresh; off while Bluetooth is connected) and **Share log**.
*   **The log:** newest first, grouped by day, each entry an icon, a short title, an optional detail line and the time.

| Logged | Example |
|---|---|
| Connection changes | "Bluetooth connected", "Bluetooth link lost · Switched to remote", "Wi-Fi connected", "Wi-Fi link lost · Switched to remote", "Remote connected" |
| Commands sent and what came of them | "Unlock doors · Done", "Lock doors · Done · sent remotely", "Climate on · No answer from the vehicle" |
| Not logged | State updates, heartbeats and other routine traffic |

*   Failures use the danger colour on the detail line only, with the icon; colour is not the only cue.
*   It is not a technical log: no UUIDs, message ids or error codes in the list.
*   A footer states what is and is not listed.

*   **Remote connected** means the vehicle answered over MQTT, the moment the pill changes to "Remote", not that the broker was reached. It is logged again when the vehicle comes back after going quiet.
*   **Commands** are logged by what the tap asked for ("Unlock doors"), when the result is known. Tapping a greyed-out control is logged as refused, since nothing was sent.
*   **Local to this phone:** the log records only what this phone saw and did. It is not synced with the vehicle or other phones, so a command from another phone or something done in the car doesn't appear.
*   **Retention:** the last 200 entries per vehicle. They survive an app restart and are deleted when the vehicle is unpaired.
*   **Share log:** plain text with the listed lines and their dates and times, the app version and the vehicle's platform name. It leaves out the custom vehicle name, device id, broker address, credentials and raw error text.
*   Commands whose result is unknown after a transport change can be added as another result once [Resend or report pending commands when the transport changes](https://github.com/OpenCarControls/mobile-app/issues/23) is done.

![Connection activity](ui/images/connection-activity.png)

## Settings
Opened from the settings button in the dashboard header. A back button and the title, a summary card for the current vehicle (name, platform, how it is connected), then grouped sections. Each section is a card of rows; rows are at least 56 dp high.

| Section | Rows | Tier |
|---|---|---|
| Dashboard | Theme (System / Light / Dark); button style (icon and title, or icon only); Edit dashboard (closes settings and starts the [editor](ui.md#editing); off with the reason while the remote grid is locked); Reset dashboard layout (every grid of this vehicle back to its default, unlike the editor's Reset, which is for the grid being edited); Units ("Follow the car", read-only) | Both |
| Vehicle | Wi-Fi network (the device's network and its status; opens [Wi-Fi](#wi-fi); only on a device with Wi-Fi); Paired phones (the count and how many are validated; opens [Paired phones](#paired-phones)); Wi-Fi address (the device's address on the LAN the user entered, or Automatic; a dialog takes `ip` or `ip:port`, which is then the only address tried, or empty to find it automatically); MQTT broker (the broker's host, or Not set; opens [MQTT broker](#mqtt-broker)); Vehicles (the count; opens [Vehicles](#managing)); Unpair vehicle (danger colour; forgets the vehicle in this app, with the [unpair confirmation](#unpairing)) | Wi-Fi network and paired phones: Bluetooth only. The rest: all |
| Car access | Vehicle control: the CAN read-write approval and its state, opening the approval or the withdraw confirmation (today's `CanAccessSection`); This phone: validated or not, with **Validate this phone** when it isn't; the developer write lock switch, in development firmware only | Bluetooth only |
| CAN buses | One row per bus the device reports: its status (OK, Silent, Errors, No valid frames, Bus-off) with what it means, whether it is listen-only, its frames per second over the last few seconds, and its errors, overruns and bus-offs since the device started | Bluetooth only |
| Device | Firmware (its version, and the newer one when there is one; opens [Firmware](#firmware)); hardware; running time; mobile data (on a device with LTE: the signal while connected, else its status, such as SIM problem or No service); Restart device | Bluetooth only |
| Advanced | CAN logger switch, with what it does and, when on, the address to enter in SavvyCAN ([#40](https://github.com/OpenCarControls/mobile-app/issues/40)) | Bluetooth only |
| About | Help (pairing mode and recovery, as today's Help screen); open-source licenses; app version; Developer options (a switch, off by default: the [Firmware](#firmware) screen then offers older versions) | Both |

*   **Remote (including the LAN):** the Bluetooth-only sections become one note: "Stand near the vehicle and connect over Bluetooth to see the paired phones, car access, the device and the developer options." The system commands are Bluetooth-only (see [Architecture](architecture.md)).
*   **Car access** rows follow the device: once a phone is validated in this car, only a validated phone can change the approval, so on another phone the approval controls are disabled with that reason.
*   **Switches and segmented controls** follow the skin (radii, accent).
*   **The CAN logger** reflects the state the device reports, not the last tap, and warns that vehicle features pause while it runs.
*   **Unpair** asks for confirmation (see [Vehicles](#vehicles)).
*   **Restart device** asks for confirmation, then waits for the device's answer: "restarting" on success (the Bluetooth link drops and comes back by itself), the device's refusal otherwise. Once a phone is validated in this car, only a validated phone can restart it.
*   **Debug-only entries** (the HTTP simulation toggle, the debug drawer) are not mocked and stay behind `kDebugMode`.
*   The device rows could grow, for example CAN bus health ([#30](https://github.com/OpenCarControls/mobile-app/issues/30)).

![Settings, Bluetooth](ui/images/settings-ble-dark.png)

### MQTT broker
The broker that relays the current vehicle when the phone is away from it, for this phone and the car's device (see [MQTT relay](mqtt-relay.md)). A paragraph says what it is for, that the broker can't read the car's state or send it commands, and that the app gives the settings to the device over Bluetooth. Then a card with an MQTT / MQTTS (TLS) selector, the host (a name or IP address, with an optional `:port`; a `mqtt://` or `mqtts://` typed or pasted there sets the selector instead), and the username and password of the broker login.

With MQTTS, a **Certificate** card says how the broker's certificate is trusted: by public authorities, by your CA, or by the broker's key the user accepted (with its SHA-256 and a button to forget it), and has the optional CA certificate, picked from a file with the system file picker. **Save** checks the certificate first ("Checking…"); with an imported CA, that the certificate is from it, else it says why and offers to save anyway. When the phone doesn't trust it, shows a dialog with its name, issuer, validity dates and SHA-256 fingerprint: **Trust this broker?**, or **The broker's certificate changed** (with **Trust** in the danger colour) when the key isn't the one accepted before, or **Import the broker's CA** for a private CA's chain. When the broker doesn't answer, a confirmation offers to save anyway. Without a login, and unless the host is a private address, **Save without a login?** says that anyone who reaches the broker can see when the car is online and disrupt remote access, and offers **Save anyway**. Then **Save** and, when one is set, **Remove** (with a confirmation). A snackbar says whether the device has the settings too. The first time a broker is saved here on a vehicle with notifications off, a **Get notified?** dialog offers them (Android; not if the device refused the broker, nor if the wizard offered them or the user already chose in settings). Leaving the screen with changes that aren't saved asks whether to discard them. What is wrong with the settings shows under them in the danger colour.

A **Status** card shows the relay's status on this phone, what the device reports about its broker (connected, unreachable, certificate not trusted, login refused…, or that it needs a Bluetooth connection to show it), and whether the device still has to get the settings, refused them, or has other ones, with **Send to device** over Bluetooth (not after a refusal). When the device reports it needs TLS (LTE), MQTT is refused for the phone too.

An **Advanced** card, collapsed, has **Separate login for the device** (its own username and password). Last, the device key ID and this phone's key ID for the broker's access rules, each copied when tapped.
![Settings, remote](ui/images/settings-remote-light.png)

### Wi-Fi
The one Wi-Fi network the device joins (see contracts' `docs/device-network.md`), set over Bluetooth by a validated phone. A paragraph says that on Wi-Fi the app reaches the car directly from the same network, and the device can reach an MQTT broker. A **Status** card shows the network, its status (connecting, connected, not found, wrong password…) and the device's address, with **Forget** (danger colour, with a confirmation). A **Networks** card lists what the device sees, strongest first, scanned when the screen opens and with a refresh button: each with its signal, a lock when it needs a password, and a note when the device can't join it (enterprise security). Tapping one asks for its password when it needs one; **Other network…** takes a hidden network's name and password. The device's refusal, if any, shows in words.

### Paired phones
The phones paired with the device, in the order they were paired (BLE only). The device doesn't know phone names, so each phone shows as "This phone" or "Another phone" with the end of its id. Each has a trust chip: **Validated** or **Not validated**.

*   A phone with a client key enrolled for the [secure channel](architecture.md#secure-channel-keys) shows "Remote access set up", with the label it enrolled with (the phone's model).
*   This phone, when it isn't validated, has **Validate**.
*   Other phones have **Remove**, with a confirmation. Only a phone validated in this car can remove another one, so on a phone that isn't validated the button is disabled with that reason. The device only removes other phones in pairing mode; the app says so when it refuses for that.
*   This phone has no Remove: [unpairing](#unpairing) removes it. The app doesn't offer to clear all phones.

![Paired phones](ui/images/paired-phones.png)

### Firmware
What the device runs, and installing something else (see [Firmware updates](firmware-update.md)). Opened from the Firmware row.

*   **Installed:** the version the device reports, with a line while it is still checking a new firmware, or when it went back to the previous one.
*   **Updates:** "Up to date", or the newer version with its release notes and **Install**. With the developer options on, every other release follows, and a confirmation says when one is older.
*   **Another car:** **Move the device to another car** asks which car, then says what the device and the app keep and forget, with **Move** in the danger colour.
*   **Before installing,** a confirmation says that the car must be in park, to stay near it with the app open, and that the device restarts at the end.
*   **While installing,** a card replaces the rest: downloading and sending with their progress and **Cancel**, then installing and checking, which can't be cancelled. It ends with "Version … is installed", or "The update failed" and what to do. Leaving the screen doesn't stop it.
*   **When it isn't possible,** a note says why: not connected over Bluetooth, a device that needs a cable, or a phone that isn't validated while another one is.

## Vehicles
The app can be paired to several vehicles. One is *current*: it owns the dashboard, the live connection and the layout in use.

### Switching
*   The vehicle name in the dashboard header has a chevron. Tapping it opens a popover anchored to the name (the dashboard is dimmed behind), shown even when only one vehicle is paired, since it is the quickest way to add a second.
*   Each row: a circular avatar in that vehicle's own skin colours, so the cars are easy to tell apart, the name, and a line with the last known level, range and state ("64% · 312 km · Remote", "41% · 380 km · Seen 3 h ago"). A checkmark marks the current vehicle.
*   Below the list: **Add a vehicle** (opens the [wizard](#setup-wizard) in its "add" form) and **Manage vehicles**.
*   Tapping another vehicle switches to it: the dashboard changes to its skin and layout. Switching away from a vehicle connected over Bluetooth ends that link and starts the other vehicle's connection; the connection pill shows the change as it happens.
*   There is no swipe between vehicles; it would conflict with the scrolling grid.

![Vehicle switcher](ui/images/vehicle-switcher.png)

### Managing
A **Vehicles** screen, reached from "Manage vehicles" in the switcher and from the Vehicles row in settings: one card per vehicle with its name, platform, last known state and a **Current** badge on the current one, and **Rename** and **Unpair** under each. Tapping another vehicle's card makes it current. Rename asks for a name; leaving it empty goes back to the platform's name. A dashed **Add a vehicle** tile ends the list. A note explains that only the current vehicle connects over Bluetooth and the others show their last known state.

![Vehicles](ui/images/vehicles-list.png)

### Unpairing
Unpair asks for confirmation in a dialog: "Unpair EV6?", that the vehicle is removed from this app, and that other vehicles are not affected. While the vehicle is connected over Bluetooth, it says that this phone is removed from the device too, and that using it again means putting the device in pairing mode and pairing again; otherwise, that the device keeps this phone's pairing, what ends it, and that until then this phone can pair again without pairing mode. The device then removes the phone behind a progress dialog; if it refuses or doesn't answer, **Unpair in this app only?** offers **Unpair anyway**. Afterwards, a dialog says how to pair again when this was the device's last phone, and to forget the device in Android's Bluetooth settings when the app couldn't (see [BLE](ble.md)). The confirm button uses the danger colour. If it is the last vehicle, the app returns to the first-run wizard, as today, and the text drops the sentence about other vehicles.

![Unpair confirmation](ui/images/vehicles-unpair.png)

### What it means for the app
The app's model behind this (see [Architecture](architecture.md)):

*   Pairing state is a list of paired vehicles plus the id of the current one. `pairedVehicleProvider` and `selectedVehicleProvider` follow the current vehicle, and the router shows the wizard only when the list is empty.
*   Only the current vehicle has a live transport and live state. The others show their last snapshot, kept per vehicle (for example in the paired-vehicle store); their level, range and update time feed the lists above. An MQTT subscription per vehicle would give fresher values but costs connections, so it is not assumed.
*   The saved dashboard layouts (see [Tiles](ui.md#default-layouts-and-persistence)) are keyed by vehicle and tier.
*   Each vehicle has a user-editable name and keeps its platform id; the existing platform-mismatch check applies per vehicle.
*   The connection activity log is per vehicle.
