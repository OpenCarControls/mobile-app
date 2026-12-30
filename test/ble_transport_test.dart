import 'dart:async';

import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:open_car_app/cars/virtual_car/constants.g.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/firmware.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/transport/ble_transport.dart';
import 'package:open_car_app/transport/car_transport.dart';

/// A BLE stack whose writes finish when the test says so, in [pending].
class _FakeBle implements FlutterReactiveBle {
  final pending = <Completer<void>>[];
  int writes = 0;

  Future<void> _write() {
    writes++;
    final write = Completer<void>();
    pending.add(write);
    return write.future;
  }

  void failWrite() => pending.removeAt(0).completeError(Exception('GATT 133'));

  void finishWrite() => pending.removeAt(0).complete();

  @override
  Stream<List<int>> subscribeToCharacteristic(
    QualifiedCharacteristic characteristic,
  ) => const Stream.empty();

  @override
  Future<void> writeCharacteristicWithResponse(
    QualifiedCharacteristic characteristic, {
    required List<int> value,
  }) => _write();

  @override
  Future<void> writeCharacteristicWithoutResponse(
    QualifiedCharacteristic characteristic, {
    required List<int> value,
  }) => _write();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _pastRetryDelay = Duration(milliseconds: 600);

void main() {
  late _FakeBle ble;
  late BleCarTransport transport;

  // Called in each test, not in setUp: the transport's futures must belong to
  // the test's fake clock.
  void createTransport() {
    ble = _FakeBle();
    transport = BleCarTransport(
      ble: ble,
      deviceId: '00:11:22:33:44:55',
      serviceUuid: kBleServiceUuid,
      appToDeviceCharacteristicUuid: kBleAppToDeviceCharacteristicUuid,
      deviceToAppCharacteristicUuid: kBleDeviceToAppCharacteristicUuid,
      attMtu: kBleAttMtu,
    );
  }

  /// Sends [message] and collects its error, or null once it is sent.
  List<Object?> send(AppToDevice message) {
    final results = <Object?>[];
    transport
        .send(message)
        .then((_) => results.add(null), onError: (Object e) => results.add(e));
    return results;
  }

  AppToDevice command([int length = 4]) =>
      AppToDevice(basicCommandBytes: List.filled(length, 1));

  testWidgets('a failed write is retried once while the link is up', (
    tester,
  ) async {
    createTransport();
    final result = send(command());
    await tester.pump();
    ble.failWrite();
    await tester.pump();
    expect(ble.writes, 1);

    await tester.pump(_pastRetryDelay);
    expect(ble.writes, 2);
    ble.finishWrite();
    await tester.pump();
    expect(result, [null]);
    transport.dispose();
  });

  testWidgets('a write is not retried once the transport is disposed', (
    tester,
  ) async {
    createTransport();
    final result = send(command());
    await tester.pump();
    ble.failWrite();
    await tester.pump();
    // The link loss is reported during the pause before the retry.
    transport.dispose();
    await tester.pump(_pastRetryDelay);

    expect(ble.writes, 1);
    expect(result, [isA<CarLinkLostException>()]);
  });

  testWidgets('a write that fails after the disposal is not retried', (
    tester,
  ) async {
    createTransport();
    final result = send(command());
    await tester.pump();
    transport.dispose();
    ble.failWrite();
    await tester.pump(_pastRetryDelay);

    expect(ble.writes, 1);
    expect(result, [isA<CarLinkLostException>()]);
  });

  testWidgets('neither the rest of a message nor a queued one is written once '
      'disposed', (tester) async {
    createTransport();
    final long = send(command(kBleAttMtu * 2));
    final queued = send(command());
    await tester.pump();
    transport.dispose();
    ble.finishWrite();
    await tester.pump(_pastRetryDelay);

    expect(ble.writes, 1);
    expect(long, [isA<CarLinkLostException>()]);
    expect(queued, [isA<CarLinkLostException>()]);
  });

  testWidgets('firmware data is not written once disposed', (tester) async {
    createTransport();
    transport.dispose();
    final result = send(
      AppToDevice(
        systemCommand: SystemCommand(firmwareData: FirmwareDataCommand()),
      ),
    );
    await tester.pump(_pastRetryDelay);

    expect(ble.writes, 0);
    expect(result, [isA<CarLinkLostException>()]);
  });
}
