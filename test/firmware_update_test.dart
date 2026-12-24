import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_car_app/cars/egmp/constants.g.dart' as egmp;
import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/firmware/firmware_release.dart';
import 'package:open_car_app/firmware/firmware_transfer.dart';
import 'package:open_car_app/firmware/firmware_update_constants.g.dart';
import 'package:open_car_app/firmware/firmware_version.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/firmware.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/ble_connection_provider.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/device_firmware_provider.dart';
import 'package:open_car_app/providers/firmware_update_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/screens/firmware_screen.dart';
import 'package:open_car_app/theme/app_theme.dart';
import 'package:open_car_app/theme/vehicle_skin.dart';
import 'package:open_car_app/transport/car_transport.dart';

const _profile = 'wican';

/// Four pieces: three whole ones and a short one.
final _image = Uint8List.fromList([
  for (var i = 0; i < 3 * kFirmwareMaxDataBytes + 100; i++) (i * 7) & 0xff,
]);

Future<FirmwarePackage> _package({
  String platform = virtual_car.kPlatformName,
  int platformId = virtual_car.kPlatformId,
  String version = '1.3.0',
}) async => FirmwarePackage(
  signedManifest: SignedFirmwareManifest(
    manifest: FirmwareManifest(
      platformName: platform,
      platformId: platformId,
      hardwareProfile: _profile,
      version: version,
      imageSize: _image.length,
      imageSha256: (await Sha256().hash(_image)).bytes,
    ).writeToBuffer(),
    signature: List.filled(64, 1),
  ),
  image: _image,
);

/// The device's side of an update: stores the pieces in order and refuses the
/// others, like the firmware.
class _FakeDevice {
  final stored = BytesBuilder();
  List<int>? manifest;
  var starts = 0;
  bool finished = false;
  bool cancelled = false;
  bool allowedPlatformChange = false;

  /// Refuses the finish this many times: the car isn't in park.
  var notParked = 0;

  /// Message numbers of the pieces that get lost on the way.
  final lost = <int>{};
  var _pieces = 0;

  /// The answer, or null when there is none.
  CommandResponse? answer(SystemCommand command) {
    switch (command.whichAction()) {
      case SystemCommand_Action.startFirmwareUpdate:
        starts++;
        allowedPlatformChange = command.startFirmwareUpdate.allowPlatformChange;
        final offered = command.startFirmwareUpdate.signedManifest.manifest;
        if (manifest == null || '$manifest' != '$offered') stored.clear();
        manifest = offered;
        return _progress();
      case SystemCommand_Action.firmwareData:
        if (lost.contains(_pieces++)) return null;
        final data = command.firmwareData;
        if (data.offset != stored.length) {
          return _refuse(
            FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_WRONG_OFFSET,
          );
        }
        expect(data.data.length, lessThanOrEqualTo(kFirmwareMaxDataBytes));
        stored.add(data.data);
        return _progress();
      case SystemCommand_Action.finishFirmwareUpdate:
        if (notParked > 0) {
          notParked--;
          return _refuse(
            FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_CAR_NOT_PARKED,
          );
        }
        finished = true;
        return _progress();
      case SystemCommand_Action.cancelFirmwareUpdate:
        cancelled = true;
        return CommandResponse(success: true);
      default:
        return CommandResponse(success: true);
    }
  }

  CommandResponse _progress() => CommandResponse(
    success: true,
    systemResult: SystemCommandResult(
      firmwareUpdate: FirmwareUpdateProgress(
        nextOffset: stored.length,
        imageSize: _image.length,
      ),
    ),
  );

  CommandResponse _refuse(FirmwareRefusalReason reason) => CommandResponse(
    success: false,
    systemResult: SystemCommandResult(
      firmwareRefusal: FirmwareRefusal(
        reason: reason,
        nextOffset: stored.length,
      ),
    ),
  );
}

FirmwareTransfer _transfer(
  FirmwarePackage package,
  _FakeDevice device, {
  void Function(double)? onProgress,
  Future<void> Function()? waitForDevice,
  Object? Function(SystemCommand)? linkError,
}) => FirmwareTransfer(
  package: package,
  allowPlatformChange: false,
  send: (command, timeout) async {
    await Future<void>.delayed(Duration.zero);
    if (linkError?.call(command) case final error?) throw error;
    final answer = device.answer(command);
    if (answer == null) throw TimeoutException('Command timed out');
    if (!answer.success) throw CommandRejectedException(answer);
    return answer;
  },
  waitForDevice: waitForDevice ?? () async {},
  onProgress: onProgress ?? (_) {},
);

String _releaseJson(
  List<({String platform, String version, List<String> profiles})> releases,
) => jsonEncode([
  for (final (:platform, :version, :profiles) in releases)
    {
      'tag_name': 'car-$platform-v$version',
      'draft': false,
      'prerelease': false,
      'body': "## What's New\n- feat: something in $version",
      'assets': [
        {'name': 'checksums.sha256', 'browser_download_url': 'x', 'size': 1},
        for (final profile in profiles)
          {
            'name': 'open-car-$platform-$profile-v$version.ocfw',
            'browser_download_url':
                'https://releases.test/$platform/$version.ocfw',
            'size': 1000,
          },
      ],
    },
]);

/// A Bluetooth link to a [_FakeDevice]. A new one stands for a reconnection.
class _FakeLink implements CarTransport {
  _FakeLink(this.device);

  final _FakeDevice device;
  final _controller = StreamController<DeviceToApp>.broadcast();

  void report({
    int platformId = virtual_car.kPlatformId,
    String version = '1.2.0',
    bool supported = true,
    bool onTrial = false,
    bool rolledBack = false,
    PhoneAccessState? access,
  }) => _controller.add(
    DeviceToApp(
      platformId: platformId,
      stateUpdate: StateUpdate(
        systemState: SystemState(
          firmwareVersion: version,
          phoneAccess: access,
          firmware: FirmwareState(
            hardwareProfile: _profile,
            updateSupported: supported,
            onTrial: onTrial,
            rolledBack: rolledBack,
          ),
        ),
      ),
    ),
  );

  @override
  TransportType get transportType => TransportType.ble;

  @override
  Stream<DeviceToApp> get messages => _controller.stream;

  @override
  Future<void> send(AppToDevice message) async {
    final answer = device.answer(message.systemCommand);
    if (answer == null) return;
    scheduleMicrotask(
      () => _controller.add(
        DeviceToApp(
          platformId: message.platformId,
          commandResponse: answer..messageId = message.messageId,
        ),
      ),
    );
  }

  @override
  void dispose() {}
}

class _NoBle extends BleConnectionNotifier {
  @override
  BleConnectionState build() => const BleDisconnected();
}

class _LinkNotifier extends Notifier<CarTransport> {
  _LinkNotifier(this._first);

  final CarTransport _first;

  @override
  CarTransport build() => _first;

  void use(CarTransport link) => state = link;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('versions', () {
    test('are ordered like semantic versions', () {
      FirmwareVersion v(String text) => FirmwareVersion.tryParse(text)!;
      expect(v('1.10.0').compareTo(v('1.9.9')), greaterThan(0));
      expect(v('1.0.0').compareTo(v('1.0.0-rc.1')), greaterThan(0));
      expect(v('0.0.0-dev+abc').compareTo(v('0.0.1')), lessThan(0));
      expect(v('1.0.0+a').compareTo(v('1.0.0+b')), 0);
      expect(FirmwareVersion.tryParse('v1.0'), isNull);
      expect(FirmwareVersion.tryParse(''), isNull);
    });
  });

  group('releases', () {
    test('are those for the platform and the hardware, newest first', () {
      final releases = parseFirmwareReleases(
        _releaseJson([
          (platform: 'egmp', version: '1.9.0', profiles: [_profile]),
          (platform: 'egmp', version: '1.10.0', profiles: [_profile, 'other']),
          (platform: 'egmp', version: '1.11.0', profiles: ['other']),
          (platform: 'virtual-car', version: '2.0.0', profiles: [_profile]),
        ]),
        platformName: egmp.kPlatformName,
        hardwareProfile: _profile,
      );
      expect(releases.map((r) => '${r.version}'), ['1.10.0', '1.9.0']);
      expect('${releases.first.packageUrl}', endsWith('/egmp/1.10.0.ocfw'));
    });

    test('are looked for on the next pages', () async {
      final client = MockClient((request) async {
        final second = request.url.queryParameters['page'] == '2';
        return http.Response(
          _releaseJson([
            (
              platform: second ? 'egmp' : 'virtual-car',
              version: '1.0.0',
              profiles: [_profile],
            ),
          ]),
          200,
          headers: second
              ? {}
              : {'link': '<https://releases.test/?page=2>; rel="next", <x>'},
        );
      });
      final releases = await FirmwareReleases(
        client,
      ).fetch(platformName: egmp.kPlatformName, hardwareProfile: _profile);
      expect(releases.single.platformName, egmp.kPlatformName);
    });

    test('leave out drafts and pre-releases', () {
      final json =
          (jsonDecode(
                    _releaseJson([
                      (platform: 'egmp', version: '1.0.0', profiles: ['p']),
                      (platform: 'egmp', version: '1.1.0', profiles: ['p']),
                    ]),
                  )
                  as List)
              .cast<Map<String, dynamic>>();
      json[0]['draft'] = true;
      json[1]['prerelease'] = true;
      expect(
        parseFirmwareReleases(
          jsonEncode(json),
          platformName: egmp.kPlatformName,
          hardwareProfile: 'p',
        ),
        isEmpty,
      );
    });
  });

  group('package', () {
    test('is read when whole', () async {
      final package = await _package();
      final (read, manifest) = await readFirmwarePackage(
        package.writeToBuffer(),
      );
      expect(read.image, _image);
      expect(manifest.version, '1.3.0');
    });

    test('is refused when damaged', () async {
      final package = await _package();
      package.image = Uint8List.fromList(_image)..[5] ^= 1;
      for (final bytes in [
        package.writeToBuffer(),
        utf8.encode('<html>not found</html>'),
        <int>[],
      ]) {
        await expectLater(readFirmwarePackage(bytes), throwsFormatException);
      }
    });
  });

  group('transfer', () {
    test('sends the image in order and finishes', () async {
      final device = _FakeDevice();
      final progress = <double>[];
      await _transfer(await _package(), device, onProgress: progress.add).run();
      expect(device.stored.toBytes(), _image);
      expect(device.finished, isTrue);
      expect(device.starts, 1);
      expect(progress.first, 0);
      expect(progress.last, 1);
      expect(progress, orderedEquals([...progress]..sort()));
    });

    test('goes on after lost pieces', () async {
      final device = _FakeDevice()..lost.addAll([1, 4]);
      await _transfer(await _package(), device).run();
      expect(device.stored.toBytes(), _image);
      expect(device.finished, isTrue);
      expect(device.starts, greaterThan(1));
    });

    test('goes on once the device is back after a lost connection', () async {
      final device = _FakeDevice();
      var waits = 0;
      await _transfer(
        await _package(),
        device,
        linkError: (command) =>
            waits == 0 &&
                command.hasFirmwareData() &&
                command.firmwareData.offset > 0
            ? const CarTransportException('gone')
            : null,
        waitForDevice: () async => waits++,
      ).run();
      expect(waits, 1);
      expect(device.stored.toBytes(), _image);
    });

    test('starts over on a device that restarted meanwhile', () async {
      final device = _FakeDevice();
      var restarted = false;
      await _transfer(
        await _package(),
        device,
        linkError: (command) {
          if (restarted || !command.hasFirmwareData()) return null;
          if (command.firmwareData.offset == 0) return null;
          restarted = true;
          device
            ..stored.clear()
            ..manifest = null;
          return const CarTransportException('gone');
        },
      ).run();
      expect(device.stored.toBytes(), _image);
    });

    test('gives up when it gets nowhere', () async {
      final device = _FakeDevice()
        ..lost.addAll([for (var i = 0; i < 99; i++) i]);
      await expectLater(
        _transfer(await _package(), device).run(),
        throwsA(isA<FirmwareTransferStalledException>()),
      );
      expect(device.finished, isFalse);
    });

    test('stops at a refusal that trying again cannot change', () async {
      final device = _FakeDevice()..notParked = 1;
      final package = await _package();
      await expectLater(
        _transfer(package, device).run(),
        throwsA(
          isA<CommandRejectedException>().having(
            firmwareRefusalOf,
            'reason',
            FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_CAR_NOT_PARKED,
          ),
        ),
      );
      // The image is still there: only the finish is left.
      final pieces = device._pieces;
      await _transfer(package, device).run();
      expect(device.finished, isTrue);
      expect(device._pieces, pieces);
    });

    test('stops when cancelled', () async {
      final device = _FakeDevice();
      late final FirmwareTransfer transfer;
      transfer = _transfer(
        await _package(),
        device,
        onProgress: (progress) {
          if (progress > 0.2) transfer.cancel();
        },
      );
      await expectLater(
        transfer.run(),
        throwsA(isA<FirmwareTransferCancelledException>()),
      );
      expect(device.finished, isFalse);
    });
  });

  group('screen', () {
    late _FakeDevice device;
    late _FakeLink link;
    late ProviderContainer container;
    late Map<String, List<int>> packages;
    late int downloads;

    /// Holds the downloads back until it completes.
    Completer<void>? downloadGate;

    Future<void> pump(WidgetTester tester, {bool developer = false}) async {
      tester.view.physicalSize = const Size(400, 2000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      device = _FakeDevice();
      link = _FakeLink(device);
      final first = link;
      final linkProvider = NotifierProvider<_LinkNotifier, CarTransport>(
        () => _LinkNotifier(first),
      );
      downloads = 0;
      downloadGate = null;
      packages = {
        '/virtual-car/1.3.0.ocfw': (await _package()).writeToBuffer(),
        '/egmp/1.0.0.ocfw': (await _package(
          platform: egmp.kPlatformName,
          platformId: egmp.kPlatformId,
          version: '1.0.0',
        )).writeToBuffer(),
      };
      final client = MockClient((request) async {
        if (packages[request.url.path] case final package?) {
          downloads++;
          await downloadGate?.future;
          return http.Response.bytes(package, 200);
        }
        return http.Response(
          _releaseJson([
            (platform: 'virtual-car', version: '1.3.0', profiles: [_profile]),
            (platform: 'virtual-car', version: '1.1.0', profiles: [_profile]),
            (platform: 'egmp', version: '1.0.0', profiles: [_profile]),
          ]),
          200,
        );
      });
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            bleSourceDeviceIdProvider.overrideWithValue(const [1, 2, 3]),
            initialPairedVehiclesProvider.overrideWithValue(
              const PairedVehicles(
                vehicles: [
                  PairedVehicleConfig(
                    id: 'mine',
                    name: 'My car',
                    vehicleId: virtual_car.kPlatformName,
                    bleRemoteId: '00:11:22:33:44:55',
                    transportPreference: TransportPreference.ble,
                  ),
                  PairedVehicleConfig(
                    id: 'other',
                    name: 'Other car',
                    vehicleId: virtual_car.kPlatformName,
                    bleRemoteId: '00:11:22:33:44:66',
                    transportPreference: TransportPreference.ble,
                  ),
                ],
                currentId: 'mine',
              ),
            ),
            bleConnectionProvider.overrideWith(_NoBle.new),
            initialDeveloperOptionsProvider.overrideWithValue(developer),
            carTransportProvider.overrideWith((ref) => ref.watch(linkProvider)),
            firmwareReleasesProvider.overrideWithValue(
              FirmwareReleases(client),
            ),
          ],
          child: Consumer(
            builder: (_, ref, child) {
              ref.listen(devicePlatformSyncProvider, (_, _) {});
              return child!;
            },
            child: MaterialApp(
              theme: buildAppTheme(defaultSkin, Brightness.light),
              home: const FirmwareScreen(),
            ),
          ),
        ),
      );
      container = ProviderScope.containerOf(
        tester.element(find.byType(FirmwareScreen)),
      );
      _reconnect = (tester) async {
        // The remote link in between, then Bluetooth again.
        container.read(linkProvider.notifier).use(link = _FakeLink(device));
        await tester.pump();
      };
    }

    Future<void> end(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(minutes: 5));
    }

    /// Lets a download and a transfer run.
    Future<void> run(WidgetTester tester) async {
      for (var i = 0; i < 40; i++) {
        // The hash is worked out outside the test's fake time.
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    Future<void> confirm(WidgetTester tester, String action) async {
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(FilledButton, action),
        ),
      );
      // The dialog closes, then the download and the transfer run.
      await run(tester);
    }

    testWidgets('installs an update and waits until the device confirms it', (
      tester,
    ) async {
      await pump(tester);
      link.report();
      await tester.pumpAndSettle();
      expect(find.text('1.2.0'), findsOneWidget);
      expect(find.text('Version 1.3.0 is available'), findsOneWidget);
      expect(find.text('Version 1.1.0'), findsNothing);

      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      expect(find.textContaining('must be in park'), findsOneWidget);
      await confirm(tester, 'Install');
      expect(device.stored.toBytes(), _image);
      expect(device.finished, isTrue);
      expect(find.text('Installing version 1.3.0'), findsOneWidget);
      expect(find.text('Cancel'), findsNothing);

      // What the old firmware still reports before the restart says nothing.
      link.report();
      await tester.pump();
      expect(find.text('Installing version 1.3.0'), findsOneWidget);

      await _reconnect(tester);
      link.report(version: '1.3.0', onTrial: true);
      await tester.pump();
      expect(find.text('Checking version 1.3.0'), findsOneWidget);
      link.report(version: '1.3.0');
      await tester.pump();
      expect(find.text('Version 1.3.0 is installed'), findsOneWidget);

      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.text('Up to date'), findsOneWidget);
      await end(tester);
    });

    testWidgets('says that the device went back to the old firmware', (
      tester,
    ) async {
      await pump(tester);
      link.report();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      await _reconnect(tester);
      link.report(version: '1.3.0', onTrial: true);
      await tester.pump();
      await _reconnect(tester);
      link.report(rolledBack: true);
      await tester.pumpAndSettle();
      expect(find.text('The update failed'), findsOneWidget);
      expect(find.textContaining('went back'), findsOneWidget);
      await end(tester);
    });

    testWidgets('goes on after the connection was lost', (tester) async {
      await pump(tester);
      device.lost.add(2);
      link.report();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      expect(find.textContaining('Sending version 1.3.0'), findsOneWidget);
      expect(device.finished, isFalse);

      // While a piece still waits for its answer.
      await _reconnect(tester);
      link.report();
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(device.stored.toBytes(), _image);
      expect(device.finished, isTrue);
      await _reconnect(tester);
      link.report(version: '1.3.0');
      await tester.pumpAndSettle();
      expect(find.text('Version 1.3.0 is installed'), findsOneWidget);
      await end(tester);
    });

    /// Switches to the other paired vehicle, whose device then connects.
    Future<_FakeDevice> switchVehicle(WidgetTester tester) async {
      final other = device = _FakeDevice();
      await container.read(pairedVehiclesProvider.notifier).switchTo('other');
      await _reconnect(tester);
      link.report();
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      return other;
    }

    testWidgets('leaves the device of a vehicle switched to alone', (
      tester,
    ) async {
      await pump(tester);
      device.lost.add(2);
      link.report();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      expect(find.textContaining('Sending version 1.3.0'), findsOneWidget);

      final other = await switchVehicle(tester);
      expect(find.text('The update failed'), findsOneWidget);
      expect(
        find.textContaining('switched to another vehicle'),
        findsOneWidget,
      );
      expect(other.starts, 0);
      expect(other.stored.length, 0);
      expect(other.cancelled, isFalse);
      await end(tester);
    });

    testWidgets('does not take a vehicle switched to for the updated one', (
      tester,
    ) async {
      await pump(tester);
      link.report();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      expect(find.text('Installing version 1.3.0'), findsOneWidget);

      await switchVehicle(tester);
      expect(
        find.textContaining('switched to another vehicle'),
        findsOneWidget,
      );
      await end(tester);
    });

    testWidgets('cancels on the device only what it sent there', (
      tester,
    ) async {
      await pump(tester);
      final gate = downloadGate = Completer<void>();
      link.report();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      await tester.tap(find.text('Cancel'));
      gate.complete();
      await run(tester);
      expect(find.text('Install'), findsOneWidget);
      expect(device.starts, 0);
      expect(device.cancelled, isFalse);

      device.lost.add(2);
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      await tester.tap(find.text('Cancel'));
      await tester.pump(const Duration(minutes: 1));
      await tester.pumpAndSettle();
      expect(device.starts, 1);
      expect(device.cancelled, isTrue);
      await end(tester);
    });

    testWidgets('downloads a damaged package again', (tester) async {
      await pump(tester);
      const path = '/virtual-car/1.3.0.ocfw';
      final whole = packages[path]!;
      packages[path] = [...whole]..[whole.length - 1] ^= 1;
      link.report();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      expect(find.text('The firmware package is damaged.'), findsOneWidget);

      packages[path] = whole;
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      expect(downloads, 2);
      expect(device.finished, isTrue);
      await _reconnect(tester);
      link.report(version: '1.3.0');
      await tester.pumpAndSettle();
      expect(find.text('Version 1.3.0 is installed'), findsOneWidget);
      await end(tester);
    });

    testWidgets('asks to park, then only finishes', (tester) async {
      await pump(tester);
      device.notParked = 1;
      link.report();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      expect(find.textContaining('Put the car in park'), findsOneWidget);
      final pieces = device._pieces;
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      await confirm(tester, 'Install');
      expect(device.finished, isTrue);
      expect(device._pieces, pieces);
      await _reconnect(tester);
      link.report(version: '1.3.0');
      await tester.pumpAndSettle();
      expect(find.text('Version 1.3.0 is installed'), findsOneWidget);
      await end(tester);
    });

    testWidgets('moves the device to another car', (tester) async {
      await pump(tester);
      link.report();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Move the device to another car'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Hyundai Motor Group E-GMP'));
      await tester.pumpAndSettle();
      expect(find.textContaining('forgets'), findsOneWidget);
      await confirm(tester, 'Move');
      expect(device.finished, isTrue);
      expect(device.allowedPlatformChange, isTrue);

      await _reconnect(tester);
      link.report(
        platformId: egmp.kPlatformId,
        version: '1.0.0',
        onTrial: true,
      );
      await tester.pump();
      // Not before it is confirmed: the device may still go back.
      expect(
        container.read(selectedVehicleProvider)?.platformId,
        virtual_car.kPlatformId,
      );
      link.report(platformId: egmp.kPlatformId, version: '1.0.0');
      await tester.pumpAndSettle();
      expect(find.text('Version 1.0.0 is installed'), findsOneWidget);
      expect(
        container.read(selectedVehicleProvider)?.platformId,
        egmp.kPlatformId,
      );
      final vehicle = container.read(pairedVehicleProvider)!;
      expect(vehicle.name, isNull);
      expect(vehicle.bleRemoteId, '00:11:22:33:44:55');
      await end(tester);
    });

    testWidgets('offers older versions with the developer options only', (
      tester,
    ) async {
      await pump(tester, developer: true);
      link.report();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Version 1.1.0'));
      await tester.pumpAndSettle();
      expect(find.textContaining('older than what'), findsOneWidget);
      await end(tester);
    });

    testWidgets('offers nothing when the device or the phone may not', (
      tester,
    ) async {
      await pump(tester);
      link.report(supported: false);
      await tester.pumpAndSettle();
      expect(find.textContaining('Connect it to a computer'), findsOneWidget);
      expect(find.text('Install'), findsNothing);

      link.report(
        access: PhoneAccessState(
          trust: PhoneTrustLevel.PHONE_TRUST_LEVEL_BONDED,
          carHasValidatedPhone: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('Only a phone validated'), findsOneWidget);
      expect(find.text('Install'), findsNothing);
      await end(tester);
    });
  });
}

/// Replaces the link, as when the device restarts. Set by the screen tests.
late Future<void> Function(WidgetTester) _reconnect;
