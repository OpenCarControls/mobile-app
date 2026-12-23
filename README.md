# Open Car App

> [!WARNING]
> **This project is under active construction. Do not use it on a real vehicle.**
> It is experimental, largely untested on real cars, and may behave unpredictably.
> The app talks to a controller that can interfere with a vehicle's CAN bus, which
> can cause malfunctions, disable safety systems, void warranties, or put people
> at risk. There is no warranty (see
> [LICENSE](LICENSE)); you use this entirely at your own risk.
>
> This is an independent project. It is not affiliated with, endorsed by, or
> sponsored by any vehicle manufacturer. Brand and model names are used only to
> describe compatibility.

Flutter mobile app for interacting with an ESP32-based car controller over BLE (local), the LAN, and any MQTT broker as an end-to-end encrypted relay (remote). Supports the Kia/Hyundai E-GMP platform and a virtual car for UI testing without hardware.

## Getting started

1.  Open the repo in the provided dev container (Flutter, Android SDK, `protoc` and `protoc-gen-dart` are pre-installed). For a native Windows setup, see [Development setup](docs/development-setup.md).
2.  Fetch the shared contracts submodule: `git submodule update --init`.
3.  Create your local config: `cp config.toml.example config.toml` (gitignored). It only holds the debug HTTP server: the MQTT broker is set per vehicle in Settings (see [MQTT relay](docs/mqtt-relay.md)).
4.  Connect a phone over wireless debugging (steps in [Development setup](docs/development-setup.md#running-on-android-wireless-debugging)) and run:

    ```sh
    flutter pub get
    flutter run
    ```

## Code generation

Dart code is generated from the `contracts/` submodule and `config.toml`. Generated files are gitignored, so run it after cloning and again when the contracts or config change:

```sh
dart run build_runner build
```

See [Code generation](docs/code-generation.md) for what gets generated.

## Checks

```sh
flutter analyze --fatal-infos
flutter test
```

## Architecture

The app and the controller share a protobuf envelope (`AppToDevice` / `DeviceToApp`) carrying vehicle-specific bytes, decoded by `platform_id`; the same wire format runs over BLE and MQTT. Each supported vehicle is a `VehicleDefinition` under `lib/cars/<vehicle>/`.

*   [Architecture](docs/architecture.md) — vehicles, transports, providers, UI
*   [UI design](docs/ui.md) — the shared dashboard and tile system; [other screens](docs/ui-screens.md), [theming and skins](docs/ui-theming.md), [3D hero](docs/ui-hero.md), mockups
*   [BLE & pairing](docs/ble.md)
*   [MQTT relay](docs/mqtt-relay.md) — reaching the car through any MQTT broker, end-to-end encrypted
*   [Firmware updates](docs/firmware-update.md) — installing the device's firmware over Bluetooth
*   [Code generation](docs/code-generation.md)
*   [Development setup](docs/development-setup.md)
*   [CI & releases](docs/releases.md)

## Project structure

```
.
├── contracts/        # git submodule: protobuf + TOML metadata shared with the firmware
├── lib/
│   ├── cars/         # one folder per supported vehicle
│   ├── config/       # app + generated MQTT config, device identity
│   ├── generated/    # generated protobuf classes (gitignored)
│   ├── models/       # VehicleDefinition
│   ├── providers/    # Riverpod providers
│   ├── screens/      # pairing wizard
│   └── transport/    # BLE, MQTT, HTTP (debug) transports
├── tool/builders/    # build_runner codegen package
├── assets_src/       # source 3D models (compressed into assets/ by tool/compress_model.sh)
├── docs/             # project documentation
└── AGENTS.md         # rules for AI agents (CLAUDE.md imports it)
```

## Contributing

Contributions are welcome; please read [CONTRIBUTING.md](CONTRIBUTING.md) first and open an issue before starting anything large. Report security problems privately as described in [SECURITY.md](SECURITY.md).

## License

This project is licensed under the terms of the [LICENSE](LICENSE) file.
