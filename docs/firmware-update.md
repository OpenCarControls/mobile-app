# Firmware updates

The app installs firmware releases on the car's device over Bluetooth. The protocol is the contract's (`contracts/docs/firmware-update.md`), and the device's side is in the firmware's [`docs/ota.md`](https://github.com/OpenCarControls/firmware/blob/main/docs/ota.md). The screens are in [Firmware](ui-screens.md#firmware).

The app only carries the package: the device checks its signature, its platform and hardware, and the image. So the app doesn't check the signature itself, and a wrong package at worst wastes a transfer.

## Where the releases come from
`FirmwareReleases` (`lib/firmware/firmware_release.dart`) reads the firmware repo's releases on GitHub, without a login. A release is for one platform (its tag, `car-<slug>-v<version>`) and has a package per hardware profile (`open-car-<slug>-<profile>-v<version>.ocfw`). The slug comes from the platform's name (`firmwareReleaseSlug`), the profile from the device. Drafts, pre-releases and releases without a package for the device's hardware are left out.

The list is read when settings or the Firmware screen opens with the device connected over Bluetooth, and nothing about the user is sent. Nothing is downloaded before the user taps **Install**.

## Installing
`FirmwareUpdateNotifier` (`lib/providers/firmware_update_provider.dart`) runs the whole update, and outlives the screen:

1.  **Download** the package, and check that it is whole. A whole one is kept in memory, so trying again doesn't download it again.
2.  **Send** it (`FirmwareTransfer`), with a fast connection asked from Android (`ConnectionPriority.highPerformance`). Pieces are written without an acknowledgement per write; the device answers each one. A lost piece, a late answer or a lost connection makes the app start again, and the device says where to go on from. It gives up after several starts in a row that got nowhere.
3.  **Install:** the device checks the image and restarts. Only what it reports after the connection ended counts.
4.  **Confirm:** the update is done once the device runs the new version and is no longer on trial. A device that went back to its previous firmware (`rolled_back`) is a failed update.

The user can cancel until step 3. Switching to another paired vehicle ends the update with an error: the commands go to the current vehicle's device, which must not get it. Android may stop the app in the background, so the user is asked to keep it open; an interrupted transfer goes on where it was when it is started again soon enough.

`deviceFirmwareProvider` holds what the device reports about its firmware, from the current connection only. Unlike the other device providers it also listens to a device of another platform.

## Moving to another car
Installing another platform's firmware moves the device. `devicePlatformSyncProvider`, watched from the start of the app, changes the paired vehicle's platform once the device reports a confirmed firmware of another supported one, also when the app missed the update or another phone did it. The vehicle keeps its pairing, keys and broker settings; its name, layouts, last known state, activity log and notifications are deleted.

## Testing with your own firmware
A debug build can read another release list. In the firmware repo, make packages your development device accepts:

```
cargo xtask package --platform egmp --version 9.0.1
```

Then serve them to the phone and run the app against them:

```
python3 tool/firmware_test_server.py ../firmware/dist
adb reverse tcp:8099 tcp:8099
flutter run --dart-define=FIRMWARE_RELEASES_URL=http://localhost:8099/releases
```

Release builds ignore `FIRMWARE_RELEASES_URL`.
