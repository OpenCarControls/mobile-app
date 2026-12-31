import 'dart:async';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:protobuf/protobuf.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_car_app/cars/egmp/constants.g.dart' as egmp;
import 'package:open_car_app/cars/egmp/egmp_definition.dart';
import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/generated/opencar/cars/egmp/v1/egmp.pb.dart'
    as egmp_pb;
import 'package:open_car_app/generated/opencar/cars/virtual_car/v1/virtual_car.pb.dart'
    as virtual_pb;
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/models/command_delivery.dart';
import 'package:open_car_app/models/connection_activity.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/command_availability_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/pending_commands_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/widgets/vehicle_command_feedback.dart';

class _Link implements CarTransport {
  _Link(this.transportType);

  final _messages = StreamController<DeviceToApp>.broadcast();
  final sent = <AppToDevice>[];

  /// Fails the writes when set.
  Object? sendError;

  /// Holds the writes back when set.
  Completer<void>? gate;

  @override
  final TransportType transportType;
  @override
  Stream<DeviceToApp> get messages => _messages.stream;
  @override
  Future<void> send(AppToDevice message) async {
    final error = sendError;
    if (error != null) throw error;
    // As serialised: the app may change the envelope later.
    sent.add(message.deepCopy());
    await gate?.future;
  }

  /// The device's first message on a link.
  void hear() => _messages.add(
    DeviceToApp(
      platformId: egmp.kPlatformId,
      stateUpdate: StateUpdate(systemState: SystemState()),
    ),
  );

  void answer(AppToDevice command) => _messages.add(
    DeviceToApp(
      commandResponse: CommandResponse(
        messageId: command.messageId,
        success: true,
      ),
    ),
  );

  @override
  void dispose() => unawaited(_messages.close());
}

class _CurrentLink extends Notifier<_Link> {
  @override
  _Link build() => _Link(TransportType.ble);
  void set(_Link link) => state = link;
}

final _currentLink = NotifierProvider<_CurrentLink, _Link>(_CurrentLink.new);

PairedVehicleConfig _vehicle(String id) => PairedVehicleConfig(
  id: id,
  vehicleId: egmp.kPlatformName,
  bleRemoteId: id,
  transportPreference: TransportPreference.ble,
);

List<int> _basic(egmp_pb.BasicCommand command) => command.writeToBuffer();
final _lock = _basic(
  egmp_pb.BasicCommand(doorLockCommand: egmp_pb.DoorLockCommand(lock: true)),
);
final _lights = _basic(
  egmp_pb.BasicCommand(flashLightsCommand: egmp_pb.FlashLightsCommand()),
);
final _precondition = egmp_pb.AdvancedCommand(
  batteryPreconditioningCommand: egmp_pb.BatteryPreconditioningCommand(
    enable: true,
  ),
).writeToBuffer();

void main() {
  late ProviderContainer container;

  VehicleStateNotifier vehicle() =>
      container.read(vehicleStateProvider.notifier);
  _Link link() => container.read(_currentLink);

  /// Replaces the link, as when Bluetooth drops.
  Future<_Link> switchTo(WidgetTester tester, TransportType type) async {
    final next = _Link(type);
    container.read(_currentLink.notifier).set(next);
    // The providers rebuild in a timer without a widget tree.
    await tester.pump(const Duration(milliseconds: 1));
    return next;
  }

  /// What came of [command]: its response, its error, or null so far.
  List<Object> resultOf(Future<CommandResponse> command) {
    final result = <Object>[];
    unawaited(command.then(result.add, onError: (Object e) => result.add(e)));
    return result;
  }

  Future<void> start(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    container = ProviderContainer(
      overrides: [
        bleSourceDeviceIdProvider.overrideWithValue(const [1, 2, 3]),
        initialPairedVehiclesProvider.overrideWithValue(
          PairedVehicles(
            vehicles: [_vehicle('a'), _vehicle('b')],
            currentId: 'a',
          ),
        ),
        carTransportProvider.overrideWith((ref) => ref.watch(_currentLink)),
      ],
    );
    container.listen(vehicleStateProvider, (_, _) {});
    await tester.pump();
  }

  /// Ends the test: no timer of a command may outlive it.
  Future<void> finish(WidgetTester tester) async {
    // The state's own liveness timer.
    await tester.pump(const Duration(seconds: 91));
    container.dispose();
  }

  testWidgets('a target value is sent again on the new link', (tester) async {
    await start(tester);
    final ble = link();
    final result = resultOf(vehicle().sendBasicCommand(_lock));
    await tester.pump();

    final relay = await switchTo(tester, TransportType.mqtt);
    expect(relay.sent, isEmpty, reason: 'the device was not heard from yet');
    relay.hear();
    await tester.pump();

    expect(relay.sent, hasLength(1));
    expect(relay.sent.single.messageId, ble.sent.single.messageId);
    expect(relay.sent.single.basicCommandBytes, _lock);
    expect(ble.sent.single.sourceDeviceId, isNotEmpty);
    expect(relay.sent.single.sourceDeviceId, isEmpty);

    relay.hear();
    await tester.pump();
    expect(relay.sent, hasLength(1), reason: 'once per link');
    expect(result, isEmpty);

    relay.answer(relay.sent.single);
    await tester.pump();
    expect(result.single, isA<CommandResponse>());
    await finish(tester);
  });

  testWidgets('it waits through a gap without a link', (tester) async {
    await start(tester);
    final result = resultOf(vehicle().sendBasicCommand(_lock));
    await tester.pump();
    await switchTo(tester, TransportType.none);
    await tester.pump(const Duration(seconds: 3));
    expect(result, isEmpty);

    final lan = await switchTo(tester, TransportType.lan);
    lan.hear();
    await tester.pump();
    expect(lan.sent, hasLength(1));
    lan.answer(lan.sent.single);
    await tester.pump();
    expect(result.single, isA<CommandResponse>());
    await finish(tester);
  });

  testWidgets('it is unknown, and never sent, after the first timeout', (
    tester,
  ) async {
    await start(tester);
    final result = resultOf(vehicle().sendBasicCommand(_lock));
    await tester.pump(const Duration(seconds: 10));
    final relay = await switchTo(tester, TransportType.mqtt);
    await tester.pump(const Duration(seconds: 4));
    expect(result, isEmpty);
    await tester.pump(const Duration(seconds: 2));
    expect(result.single, isA<CarLinkLostException>());

    relay.hear();
    await tester.pump();
    expect(relay.sent, isEmpty);
    await finish(tester);
  });

  testWidgets('a resend the device ignores ends as unknown', (tester) async {
    await start(tester);
    final result = resultOf(vehicle().sendBasicCommand(_lock));
    await tester.pump();
    final relay = await switchTo(tester, TransportType.mqtt);
    relay.hear();
    await tester.pump();
    expect(relay.sent, hasLength(1));
    await tester.pump(const Duration(seconds: 16));
    expect(result.single, isA<CarLinkLostException>());
    await finish(tester);
  });

  testWidgets('a failed resend is tried again', (tester) async {
    await start(tester);
    final result = resultOf(vehicle().sendBasicCommand(_lock));
    await tester.pump();
    final relay = await switchTo(tester, TransportType.mqtt);
    relay.sendError = const CarTransportException('offline');
    relay.hear();
    await tester.pump();
    expect(result, isEmpty);
    relay.sendError = null;
    relay.hear();
    await tester.pump();
    expect(relay.sent, hasLength(1));
    relay.answer(relay.sent.single);
    await tester.pump();
    expect(result.single, isA<CommandResponse>());
    await finish(tester);
  });

  testWidgets('a write cut off by the link is sent again', (tester) async {
    await start(tester);
    final ble = link()..gate = Completer<void>();
    final result = resultOf(vehicle().sendBasicCommand(_lock));
    await tester.pump();
    ble.gate!.completeError(const CarLinkLostException());
    await tester.pump();
    expect(result, isEmpty);

    final relay = await switchTo(tester, TransportType.mqtt);
    relay.hear();
    await tester.pump();
    expect(relay.sent, hasLength(1));
    relay.answer(relay.sent.single);
    await tester.pump();
    expect(result.single, isA<CommandResponse>());
    await finish(tester);
  });

  testWidgets('any other command is unknown at once and not sent again', (
    tester,
  ) async {
    await start(tester);
    final lights = resultOf(vehicle().sendBasicCommand(_lights));
    final system = resultOf(
      vehicle().sendSystemCommand(
        SystemCommand(listPairedPhones: ListPairedPhonesCommand()),
      ),
    );
    await tester.pump();
    final ble = await switchTo(tester, TransportType.ble);
    expect(lights.single, isA<CarLinkLostException>());
    expect(system.single, isA<CarLinkLostException>());
    ble.hear();
    await tester.pump();
    expect(ble.sent, isEmpty);
    await finish(tester);
  });

  testWidgets('an advanced command is only sent again over Bluetooth', (
    tester,
  ) async {
    await start(tester);
    final remote = resultOf(vehicle().sendAdvancedCommand(_precondition));
    await tester.pump();
    final relay = await switchTo(tester, TransportType.mqtt);
    expect(remote.single, isA<CarLinkLostException>());
    relay.hear();
    await tester.pump();
    expect(relay.sent, isEmpty);

    await switchTo(tester, TransportType.ble);
    final again = resultOf(vehicle().sendAdvancedCommand(_precondition));
    await tester.pump();
    final ble = await switchTo(tester, TransportType.ble);
    ble.hear();
    await tester.pump();
    expect(ble.sent, hasLength(1));
    ble.answer(ble.sent.single);
    await tester.pump();
    expect(again.single, isA<CommandResponse>());
    await finish(tester);
  });

  testWidgets('a command is never sent to another vehicle', (tester) async {
    await start(tester);
    final result = resultOf(vehicle().sendBasicCommand(_lock));
    await tester.pump();
    await container.read(pairedVehiclesProvider.notifier).switchTo('b');
    final other = await switchTo(tester, TransportType.ble);
    expect(result.single, isA<CarLinkLostException>());
    other.hear();
    await tester.pump();
    expect(other.sent, isEmpty);
    await finish(tester);
  });

  test('a command sent since the link was lost is left alone', () async {
    final pending = PendingCommands();
    addTearDown(pending.dispose);
    pending.linkLost();
    final command = pending.add(
      AppToDevice(messageId: Int64(1), basicCommandBytes: _lights),
      vehicleKey: 'a',
      delivery: CommandDelivery.sendAndForget,
      timeout: const Duration(seconds: 15),
    );
    pending.linkChanged(TransportType.mqtt, vehicleKey: 'a');
    expect(pending.takeResendable(), isEmpty);
    pending.complete(
      CommandResponse(messageId: Int64(1), success: true),
      CommandRejectedException.new,
    );
    expect((await command.answer).success, isTrue);
  });

  testWidgets('no answer on the same link is a timeout', (tester) async {
    await start(tester);
    final result = resultOf(vehicle().sendBasicCommand(_lock));
    await tester.pump(const Duration(seconds: 16));
    expect(result.single, isA<TimeoutException>());
    await finish(tester);
  });

  test('a lost command is logged as unknown', () {
    expect(
      commandOutcomeOf(const CarLinkLostException(), needsApproval: false),
      CommandOutcome.unknown,
    );
  });

  test('every command has a delivery kind', () {
    void check(GeneratedMessage message, Map<String, CommandDelivery> kinds) =>
        expect(kinds.keys.toSet(), {
          for (final field in message.info_.fieldInfo.values) field.protoName,
        });
    check(egmp_pb.BasicCommand(), egmp.kBasicCommandDelivery);
    check(egmp_pb.AdvancedCommand(), egmp.kAdvancedCommandDelivery);
    check(virtual_pb.BasicCommand(), virtual_car.kBasicCommandDelivery);
    check(virtual_pb.AdvancedCommand(), virtual_car.kAdvancedCommandDelivery);
  });

  test('a command that is not known is never sent again', () {
    const definition = EgmpDefinition();
    for (final bytes in [
      const <int>[],
      const [1],
      const [0xFA, 0x01, 0x00],
    ]) {
      expect(
        definition.commandDelivery(CommandSet.basic, bytes),
        CommandDelivery.waitForAck,
      );
    }
    expect(
      definition.commandDelivery(CommandSet.basic, _lock),
      CommandDelivery.setTarget,
    );
  });
}
