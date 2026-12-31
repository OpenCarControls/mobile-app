# Code generation

The app generates Dart code from the `contracts/` git submodule (protobuf schemas and TOML metadata) and from `config.toml`. Generated files are **gitignored**, so run codegen after cloning and before building; CI runs it before every build.

```sh
dart run build_runner build
```

Run it after cloning, and re-run it when:
*   the `contracts` submodule is updated (`git submodule update`),
*   you add a new vehicle platform under `contracts/opencar/cars/`,
*   `config.toml` (or `config.toml.example`) changes.

It does not need to run on every build, only when its inputs change. Unlike Rust's `build.rs`, Dart has no compiler-integrated codegen hook, so this step is manual. The builders live in `tool/builders/` (a `build_runner` package wired up by `build.yaml`).

| Source | Output | Builder |
|---|---|---|
| `contracts/**/*.proto` | `lib/generated/**/*.pb.dart` | `ProtoBuilder` |
| `contracts/opencar/cars/*/v1/meta.toml` + `transport.toml` | `lib/cars/<vehicle>/constants.g.dart` | `ConstantsBuilder` |
| `contracts/opencar/core/v1/transport.toml` (`[commands]`) | `lib/transport/command_constants.g.dart` | `CommandConstantsBuilder` |
| `contracts/opencar/core/v1/transport.toml` (`[secure_channel]`) | `lib/secure/secure_channel_constants.g.dart` | `SecureChannelConstantsBuilder` |
| `contracts/opencar/core/v1/transport.toml` (`[firmware_update]`) | `lib/firmware/firmware_update_constants.g.dart` | `FirmwareUpdateConstantsBuilder` |
| `contracts/opencar/core/v1/transport.toml` (`[lan]`) | `lib/transport/lan_constants.g.dart` | `LanConstantsBuilder` |
| `contracts/opencar/core/v1/transport.toml` (`[mqtt]`, `[mqtt.broker_settings]`, `[sealed_state]`) | `lib/transport/mqtt_relay_constants.g.dart` | `MqttRelayConstantsBuilder` |
| `config.toml.example` (+ optional `config.toml`) | `lib/config/debug_server_config.g.dart` | `DebugServerConfigBuilder` |

**`constants.g.dart`** exposes: `kPlatformId` (CRC32), `kPlatformName`, `kCanBusCount`, BLE UUIDs, `kBlePairingWindowSeconds`, `kBleScanTimeoutSeconds`, and the BLE size and chunking constants (`kBleAttMtu`, `kBleMaxChunkBytes`, `kBleMaxMessageBytes`, `kBleChunk*`, `kBleCrcBytes`, `kBleMaxChunks`, `kBleMinAttMtu`, `kBleReassemblyTimeoutMs`), and how each command is delivered (`kBasicCommandDelivery`, `kAdvancedCommandDelivery`). Never copy-paste TOML values — always import from the generated file.

**`command_constants.g.dart`** exposes how long a command waits for its answer on each transport (`kCommandResponseTimeout*Ms`).

**`secure_channel_constants.g.dart`** exposes the [secure channel](architecture.md#secure-channel-keys) constants, which don't depend on the vehicle: `kSecureChannelProtocol`, `kSecureChannelPrologueLabel`, the frame types (`kSecureFrameType*`) and the sizes, limits and timeouts (`kSecureChannel*`).

**`lan_constants.g.dart`** exposes [LAN direct](architecture.md#lan-direct)'s constants: `kLanTcpPort`, `kLanConnectTimeoutMs`, `kLanKeepaliveSeconds`, the mDNS service and TXT keys (`kLanMdns*`), the UDP probe's port, magics, sizes and timing (`kLanUdpDiscoveryPort`, `kLanProbe*`, `kLanReply*`), and `kLanDiscoveryOrder`.

**`firmware_update_constants.g.dart`** exposes the [firmware update](firmware-update.md)'s limits, timeouts and package extension (`kFirmware*`).

**`mqtt_relay_constants.g.dart`** exposes the [MQTT relay](mqtt-relay.md)'s constants: the topic and client ID templates (`kMqttRelayDeviceTopicTemplate`, `kMqttRelayClientTopicTemplate`, `kMqttRelayAppClientIdTemplate`, `kMqttRelayAppClientIdRandomBytes`), `kMqttRelayQos`, `kMqttRelayRetain`, `kMqttRelayHeartbeatSeconds` and `kMqttRelayReceiveTimeoutMs`; and the limits of the broker settings sent to the device (`kMqttBrokerMax*Bytes`, `kMqttBrokerPinnedPublicKeyBytes`) with the names of the public roots the firmware ships with (`kMqttBrokerPublicRoots`); the state topic (`kMqttStateTopicTemplate`, `kMqttStateQos`) and the sealed retained state's sizes and timing (`kSealedState*`).

**`debug_server_config.g.dart`** exposes the debug HTTP server's `kDebugServerHost/Port` and `kDebugServerPollingIntervalMs`, from `[debug_server]`. No MQTT broker is compiled in: the user sets one per vehicle (see [MQTT relay](mqtt-relay.md)).

## Local config
For local development: `cp config.toml.example config.toml`, then fill in credentials. `config.toml` is gitignored and must never be committed; `config.toml.example` holds the committed CI defaults.
