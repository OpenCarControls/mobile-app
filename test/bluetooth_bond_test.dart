import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_car_app/platform/bluetooth_bond.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('opencar/bluetooth');

  void answer(Future<Object?>? Function(MethodCall call)? handler) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, handler);

  tearDown(() => answer(null));

  test('reads the bonded devices, with or without a name', () async {
    answer((call) async {
      expect(call.method, 'bondedDevices');
      return [
        {
          'address': 'AA:BB',
          'name': 'OpenCar-AABB',
          'uuids': ['0000180A-0000-1000-8000-00805F9B34FB'],
        },
        {'address': 'CC:DD', 'name': null, 'uuids': <String>[]},
      ];
    });

    final devices = await const BluetoothBond().bondedDevices();

    expect(devices.map((d) => (d.address, d.name)), [
      ('AA:BB', 'OpenCar-AABB'),
      ('CC:DD', ''),
    ]);
    expect(devices.first.serviceUuids, [
      '0000180a-0000-1000-8000-00805f9b34fb',
    ]);
  });

  test('has none where the platform has no answer', () async {
    expect(await const BluetoothBond().bondedDevices(), isEmpty);
  });
}
