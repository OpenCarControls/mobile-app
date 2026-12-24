# MQTT relay

Away from the car (out of Bluetooth and Wi-Fi reach), the app reaches the device through an MQTT broker the user runs: a Mosquitto container, Home Assistant's Mosquitto add-on, a hosted broker. The broker only carries frames of the [secure channel](architecture.md), end to end between this phone and the device, so it doesn't have to be trusted: it can't read the state or send a command. The protocol (topics, client IDs, timings) is the contracts' `docs/mqtt-relay.md`; the constants come from `lib/transport/mqtt_relay_constants.g.dart`.

## Setting the broker

Each vehicle has its own broker settings, set in Settings > MQTT broker (`MqttBrokerScreen`), for this phone and the car's device at once:

*   **Protocol and host:** MQTT (plain TCP, port 1883) or MQTTS (TLS, port 8883), and the host with an optional `:port`. They are stored as one URL, `mqtt://host[:port]` or `mqtts://host[:port]`.
*   **Username and password:** the broker login. The device uses the same one unless **Separate login for the device** (under Advanced) gives it its own, for a broker whose access rules tell the phone and the device apart.
*   **Certificate:** with MQTTS, how the broker's certificate is trusted (see [Trusting the broker](#trusting-the-broker)): the phone's certificate authorities, the broker's key accepted on this screen, or a CA certificate picked from a file (your own CA, so a renewed broker certificate with a new key keeps working).

Client certificates (mTLS) aren't supported: neither the phone nor the device presents one, so a broker that requires them refuses both. With TLS 1.3 the broker only refuses after the handshake, so the device reports it as unreachable: for an `mqtts://` broker, the Status card's text then also names a required client certificate as a possible cause. A login keeps strangers off the broker, and the secure channel authenticates the phone and the device to each other.

### Login and access rules

The normal setup is a login on the broker plus an access rule per device: a vehicle's login may only publish and subscribe under `opencar/<device key ID>/#` (the screen shows the key ID). With Mosquitto, for example, `user <login>` followed by `topic readwrite opencar/<device key ID>/#` in the ACL file. The secure channel keeps the car's state and commands safe either way, but without a login anyone who reaches the broker can see when the car is online (its retained and periodic messages) and disrupt remote access (by publishing on its topics or taking its client ID).

A broker without a login still works, and the device accepts one. **Save** then asks **Save without a login?** first (`MqttBrokerSettings.withoutLogin`: no username, or no device username with a separate device login), unless the host is a private address (`MqttBrokerAddress.privateHost`: `localhost`, `.local`, `.lan`, `.home.arpa`, `.ts.net`, and the private, loopback and CGNAT IPv4 ranges), where only the local network reaches it.

The CA certificate is picked from a file (PEM) with the system file picker: `TextFilePicker` calls the `opencar/files` channel, which `MainActivity` answers with `ACTION_OPEN_DOCUMENT`. That grants access to the one file picked, so the app needs no storage permission, and it reads at most 64 KB.

`MqttBrokerSettings.problem` checks them before saving. They are kept in secure storage (`MqttBrokerStore` on the `SecretStore`, Android Keystore-backed), never in `SharedPreferences`, and deleted when the vehicle is unpaired.

The screen also shows the device key ID and this phone's client key ID, for the broker's access rules: everything happens under `opencar/<device key ID>/`. The device connects with its key ID as MQTT client ID, the phone with its client key ID and a random suffix, new for each connection.

No broker is compiled in, in debug builds either: like the device, which only takes its broker over Bluetooth, a vehicle has no relay until one is set on this screen.

## Trusting the broker

With MQTTS, **Save** first checks the broker's certificate like a browser (`probeBrokerCertificate` in `lib/transport/mqtt_certificate_probe.dart`): a TLS handshake, then the socket is closed. Nothing else is sent, so the username and password never reach a broker that isn't trusted yet.

*   **Trusted by the phone's authorities** (Let's Encrypt, a hosted broker): saved without a question. The device trusts it through the public roots its firmware ships with (`kMqttBrokerPublicRoots`).
*   **Not trusted** (self-signed): the app shows its name, issuer, dates and SHA-256 fingerprint, and asks **Trust this broker?** Trusting it pins the SHA-256 of its public key (`pinnedKeySha256`) for the vehicle; the phone and the device then accept that key only, whatever the certificate's issuer and name. A renewed certificate with the same key still works.
*   **The key accepted before:** saved without a question.
*   **Another key than the one accepted:** the app says **The broker's certificate changed** and warns that someone may be intercepting the connection. Until the user trusts the new key, the relay refuses the broker: `pinnedKeyCheck` fails the TLS handshake before the login is sent, and the dashboard shows `brokerCertificateRejected`.
*   **A private CA's chain:** the platform only shows the app the CA's certificate, not the broker's, so the key can't be pinned. The app asks to import that CA instead.
*   **An imported CA:** the certificate must be from that CA and name the host, as the device checks it. Otherwise, or when the broker doesn't answer, the app says why and can save anyway.
*   **No answer:** the app says why, and can save anyway; the phone then trusts its authorities (or keeps the key accepted before), and the certificate is checked again on the next save.

The app never connects without verifying the certificate.

## The device's settings

Saving sends the settings to the device over Bluetooth (`mqttBrokerDeviceSyncProvider` in `lib/providers/mqtt_broker_device_provider.dart`): `SetMqttBrokerCommand` with the URL, the device's login and its trust (`public_roots`, the pinned key, or the CA as DER). **Remove** sends `ClearMqttBrokerCommand`. `mqttBrokerDeviceCommand` in `lib/config/mqtt_broker_device.dart` builds it, and refuses what the device would refuse (the limits are `[mqtt.broker_settings]` in the contracts' `transport.toml`).

The device only takes them over Bluetooth from a phone validated in the car. When that isn't the case, they wait: the vehicle is marked in the `MqttBrokerStore` (`isDevicePending`), the screen says the device still has its old settings, and they are sent on the next connection where this phone is validated (the provider is listened to from `AppEntryRouter`). A refusal (for example `mqtt://` on a device with LTE) is shown with its reason and isn't sent again until the settings change; **Send to device** isn't offered after one either. When the device reports that it needs TLS (`tls_required`, a device with LTE), the screen refuses MQTT for the phone too, since the phone would use the same plain connection over mobile data.

The screen's **Status** card shows, next to the phone's own relay status, what the device reports in `SystemState.mqtt_broker` (`deviceMqttBrokerStateProvider`, Bluetooth only): whether it reaches the broker and why not. When the device reports other settings than the phone's (another URL, username, trust or fingerprint), it offers **Send to device**.

## How it works

`MqttCarTransport` (`lib/transport/mqtt_transport.dart`) is the last choice of `carTransportProvider`, after Bluetooth and the LAN. It runs when the vehicle has broker settings without a problem, a pinned device identity and an enrolled client key (both set up over Bluetooth). Only a ready Bluetooth link replaces it: a Bluetooth connect attempt that starts or fails while the car is out of reach leaves the relay connection alone.

*   **Broker connection:** an `MqttRelayClient` (`Mqtt5RelayClient` on `mqtt5_client`), new for each connection, subscribes to its client topic `opencar/{device_key_id}/c/{client_key_id}` and publishes to its device topic `opencar/{device_key_id}/d/{client_key_id}`, at QoS 1, never retained. A connection attempt gives up after 15 s. It reconnects with a growing delay (1 s, 2 s, … up to 30 s), and keeps reporting the last failure until an attempt succeeds. Settings that don't parse stop it until they change.
*   **Secure channel:** a `SecureChannel` over the topics, one frame per MQTT message. The first heartbeat handshakes. A broker reconnect starts a new channel, because the device ends the sessions of a broker connection that dropped.
*   **Heartbeat:** an `AppToDevice.heartbeat` through the session every `heartbeat_seconds` while the app is in the foreground (and for 30 s after it goes to the background). The device sends a session with a recent heartbeat each basic state update, at most one a second, and otherwise one every 30 s.
*   **Receive timeout:** the device repeats its system state every 30 s, so when nothing arrives for `receive_timeout_ms` the session is taken for lost and a new channel handshakes again.
*   **What it carries:** the remote tier, like the LAN: the basic state, and basic vehicle commands from a validated phone. The device refuses advanced commands (`REJECTED_UNAVAILABLE`), and the app refuses system commands before sending, except `GetStateKeyCommand` (see below).
*   **Retained state:** the client also subscribes to the device's state topic `opencar/{device_key_id}/state` and passes its messages on as `sealedStates` (see [Last-known state](#last-known-state)).

## Last-known state

The device keeps its last basic state on the broker as a retained message, sealed with a state key every enrolled phone can fetch (contracts `docs/sealed-state.md`). The broker only sees ciphertext. The app uses it to show where the car was when it can't reach it live, and for notifications.

*   **State key:** `sealedStateProvider` (`lib/providers/sealed_state_provider.dart`, listened to from `AppEntryRouter`) keeps each vehicle's key (`SealedStateKey`: 32 bytes and an epoch) in secure storage (`StateKeyStore`). When the device reports a `SystemState.state_key_epoch` other than the stored key's on any live link, it sends `GetStateKeyCommand`, the one system command the LAN and the relay carry. That happens after the phone's key is enrolled, and after the device made a new key because a phone was removed. Over Bluetooth it waits until `clientKeyEnrollmentProvider` reports this phone enrolled, since the device refuses other phones, and asks then: a phone that pairs again after a rotation sees the new epoch before it is enrolled, and the epoch doesn't change when it is. Unpairing forgets the key.
*   **Opening:** `readSealedState` (`lib/secure/sealed_state.dart`) checks the frame type and epoch, opens it with XChaCha20-Poly1305 (associated data: the frame header and the device key ID), and rejects one without a state or a wall clock, or more than `max_clock_skew_seconds` ahead of the phone. A frame sealed with an unknown key is kept and opened once the key is fetched. `test/sealed_state_test.dart` checks the contract's test vectors.
*   **Showing it:** while the state isn't live, `VehicleStateNotifier.applyLastKnownState` merges the opened basic state into the cache when it is newer than the cached one, and dates the snapshot by the device's wall clock (`DeviceToApp.wall_clock_ms`), so the connection pill says "Offline · Seen 20 min ago". It also takes the state's ages (`basic_state_unchanged_ms`, `car_data_age_ms`) counted back from that time, for "unchanged since" and "car asleep since". A live state always wins.

## Notifications

Android only. The wizard offers them once the vehicle has a broker. When a broker is saved later, the broker screen offers them if they are off, once per vehicle: not if the wizard did, or the user already turned them on or off. With **Notifications** on for a vehicle (Settings, vehicle card; needs a broker, and asks for the notification permission), a periodic WorkManager job runs with the app closed, every 15 minutes at best and only with a network. `StateCheckWorker.kt` runs the Dart entry point `stateCheckMain` (`lib/background/state_check.dart`) in a Flutter engine of its own with only the preferences, secure storage and notifications plugins. It isn't the `workmanager` plugin: that one attaches every plugin to its engine, and destroying it makes `flutter_reactive_ble` drop every BLE connection of the process, the app's included. The app schedules or cancels the job over the `opencar/state_check` channel. Android decides when it runs: Doze and Battery Saver (adaptive too) hold it until the phone wakes or charges, so a notification can come later than 15 minutes.

1.  For each paired vehicle with notifications on, a broker, a pinned device and a state key, it connects once (`readRetainedState`, a new client ID each time), takes the retained state, and disconnects. No connection is kept between checks.
2.  It opens the state like the app does and compares it with the one it read before (`NotifiedState`, in `SharedPreferences`). The first state only sets the baseline; an older or equal one is skipped.
3.  It evaluates the vehicle definition's `notificationRules` (`lib/models/vehicle_notifications.dart`) on the two basic states and posts what they raise on the "Vehicle alerts" channel (`flutter_local_notifications`), one notification per vehicle and rule, replaced by the next.

The energy stores give every platform two rules (`energyNotificationRules`): charging finished (or stopped before the limit), and the level falling below 20%. A state sealed with a key the app doesn't have yet is skipped until the app next reaches the car and fetches the key. The job is scheduled at startup and whenever the setting changes, and cancelled when no vehicle notifies.

## Errors

`MqttCarTransport.status` (`MqttRelayStatus`, through `mqttRelayStatusProvider`) says what the relay is doing. A problem shows as the dashboard's last banner, "Can't reach the car remotely", with its message and **Broker settings**:

| Status | When |
|---|---|
| `brokerUnreachable` | The broker doesn't answer: wrong address, no internet, broker down. |
| `brokerRefused` | The broker refused the username and password, or this client. |
| `brokerCertificateRejected` | The TLS handshake failed: the broker's certificate isn't trusted, doesn't name the host or doesn't have the key the user accepted, or the broker wants a client certificate. Nothing was sent to the broker. |
| `certificatesInvalid` | The CA certificate in the settings doesn't parse. |
| `deviceNotAnswering` | The handshake timed out, or nothing came from the device for `receive_timeout_ms`. The device may be offline or asleep. A device that no longer knows this phone's key (removed, or erased) stays silent too, so the message also says to connect over Bluetooth. |

## The device's side

The firmware's `docs/mqtt-relay.md` covers how the device stores and uses the broker settings, its TLS and the broker's ACL; the contracts' `docs/mqtt-relay.md` the commands and the public roots.
