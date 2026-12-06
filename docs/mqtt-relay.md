# MQTT relay

Away from the car (out of Bluetooth and Wi-Fi reach), the app reaches the device through an MQTT broker the user runs: a Mosquitto container, Home Assistant's Mosquitto add-on, a hosted broker. The broker only carries frames of the [secure channel](architecture.md), end to end between this phone and the device, so it doesn't have to be trusted: it can't read the state or send a command. The protocol (topics, client IDs, timings) is the contracts' `docs/mqtt-relay.md`; the constants come from `lib/transport/mqtt_relay_constants.g.dart`.

## Setting the broker

Each vehicle has its own broker settings, set in Settings > MQTT broker (`MqttBrokerScreen`):

*   **Protocol and host:** MQTT (plain TCP, port 1883) or MQTTS (TLS, port 8883), and the host with an optional `:port`. They are stored as one URL, `mqtt://host[:port]` or `mqtts://host[:port]`.
*   **Username and password:** optional.
*   **CA certificate:** optional, with MQTTS. Without one the app trusts the phone's usual certificate authorities (a hosted broker with a public certificate); with one, only that CA (your own).
*   **Client certificate and key:** optional, with MQTTS, for a broker that asks for the phone's certificate (mTLS). Both or neither.

The certificates and key are picked from files (PEM) with the system file picker: `TextFilePicker` calls the `opencar/files` channel, which `MainActivity` answers with `ACTION_OPEN_DOCUMENT`. That grants access to the one file picked, so the app needs no storage permission, and it reads at most 64 KB.

`MqttBrokerSettings.problem` checks them before saving. They are kept in secure storage (`MqttBrokerStore` on the `SecretStore`, Android Keystore-backed), never in `SharedPreferences`, and deleted when the vehicle is unpaired.

The screen also shows the device key ID and this phone's client key ID, for the broker's access rules: everything happens under `opencar/<device key ID>/`. The device connects with its key ID as MQTT client ID, the phone with its client key ID and a random suffix, new for each connection.

**Debug builds:** a vehicle without settings uses `[broker]` from `config.toml` (`mqtt_broker_config.g.dart`, see [Code generation](code-generation.md)), unless its host is still the example's placeholder. Release builds have no compiled-in broker.

## How it works

`MqttCarTransport` (`lib/transport/mqtt_transport.dart`) is the last choice of `carTransportProvider`, after Bluetooth and the LAN. It runs when the vehicle has broker settings without a problem, a pinned device identity and an enrolled client key (both set up over Bluetooth). Only a ready Bluetooth link replaces it: a Bluetooth connect attempt that starts or fails while the car is out of reach leaves the relay connection alone.

*   **Broker connection:** an `MqttRelayClient` (`Mqtt5RelayClient` on `mqtt5_client`), new for each connection, subscribes to its client topic `opencar/{device_key_id}/c/{client_key_id}` and publishes to its device topic `opencar/{device_key_id}/d/{client_key_id}`, at QoS 1, never retained. A connection attempt gives up after 15 s. It reconnects with a growing delay (1 s, 2 s, … up to 30 s), and keeps reporting the last failure until an attempt succeeds. Settings that don't parse stop it until they change.
*   **Secure channel:** a `SecureChannel` over the topics, one frame per MQTT message. The first heartbeat handshakes. A broker reconnect starts a new channel, because the device ends the sessions of a broker connection that dropped.
*   **Heartbeat:** an `AppToDevice.heartbeat` through the session every `heartbeat_seconds` while the app is in the foreground (and for 30 s after it goes to the background). The device sends a session with a recent heartbeat each basic state update, at most one a second, and otherwise one every 30 s.
*   **Receive timeout:** the device repeats its system state every 30 s, so when nothing arrives for `receive_timeout_ms` the session is taken for lost and a new channel handshakes again.
*   **What it carries:** the remote tier, like the LAN: the basic state, and basic vehicle commands from a validated phone. The device refuses advanced commands (`REJECTED_UNAVAILABLE`), and the app refuses system commands before sending.

## Errors

`MqttCarTransport.status` (`MqttRelayStatus`, through `mqttRelayStatusProvider`) says what the relay is doing. A problem shows as the dashboard's last banner, "Can't reach the car remotely", with its message and **Broker settings**:

| Status | When |
|---|---|
| `brokerUnreachable` | The broker doesn't answer: wrong address, no internet, broker down. |
| `brokerRefused` | The broker refused the username and password, or this client. |
| `brokerCertificateRejected` | The TLS handshake failed: the broker's certificate isn't trusted or doesn't name the host, or it refused the phone's certificate. |
| `certificatesInvalid` | A PEM in the settings doesn't parse. |
| `deviceNotAnswering` | The handshake timed out, or nothing came from the device for `receive_timeout_ms`. The device may be offline or asleep. A device that no longer knows this phone's key (removed, or erased) stays silent too, so the message also says to connect over Bluetooth. |

## The device's side

The firmware's `docs/mqtt-relay.md` covers the device's broker settings, TLS and the broker's ACL.
