import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:open_car_app/cars/egmp/command_ids.dart';
import 'package:open_car_app/cars/egmp/egmp_definition.dart';
import 'package:open_car_app/generated/opencar/cars/egmp/v1/egmp.pb.dart';
import 'package:open_car_app/models/tile_catalog.dart';
import 'package:open_car_app/providers/command_availability_provider.dart';
import 'package:open_car_app/providers/expanded_tiles_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/theme/app_theme.dart';
import 'package:open_car_app/theme/vehicle_skin.dart';
import 'package:open_car_app/widgets/tiles/catalog_tile.dart';
import 'package:open_car_app/widgets/tiles/state_tile.dart';
import 'package:open_car_app/widgets/tiles/tile_context.dart';
import 'package:open_car_app/widgets/tiles/tile_grid.dart';

// The E-GMP Battery tile, opened to set its charge limits.

final _basic = BasicState(
  batterySoc: 64,
  batteryRangeKm: 312,
  acChargeLimitPercent: 80,
  dcChargeLimitPercent: 90,
);

void main() {
  late List<ChargeLimitCommand> sent;
  late Completer<Object?> answer;
  late bool heldTile;

  setUp(() {
    sent = [];
    heldTile = false;
  });

  /// At 324 dp wide, the bar is 300 dp: 30 dp a step.
  Future<void> pump(
    WidgetTester tester, {
    BasicState? basic,
    CommandUiState availability = CommandUiState.enabled,
    double textScale = 1,
    bool open = true,
  }) async {
    // Here rather than in setUp, which is outside the test's fake clock.
    answer = Completer();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          commandUiStateProvider.overrideWith((ref, key) => availability),
          tileCommandSenderProvider.overrideWithValue((key, message) {
            expect(key, kChargeLimitCommand);
            sent.add((message as BasicCommand).chargeLimitCommand);
            return answer.future;
          }),
        ],
        child: MaterialApp(
          theme: buildAppTheme(defaultSkin, Brightness.light),
          home: MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 324,
                  child: Consumer(
                    builder: (context, ref, _) => TileGrid(
                      items: [
                        for (final item in catalogGridItems(
                          const [(tileId: 'battery', span: TileSpan(4, 1))],
                          TileContext(
                            vehicle: const EgmpDefinition(),
                            snapshot: VehicleSnapshot(
                              basicState: basic ?? _basic,
                              advancedState: AdvancedState(),
                            ),
                            expanded: ref.watch(expandedTilesProvider),
                          ),
                        ))
                          TileGridItem(
                            id: item.id,
                            span: item.span,
                            drag: TileDragHandlers(
                              onStart: () => heldTile = true,
                              onMoveTo: (_) {},
                            ),
                            child: item.child,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (!open) return;
    await tester.tap(find.byType(CatalogTile));
    await tester.pumpAndSettle();
  }

  double height(WidgetTester tester) =>
      tester.getSize(find.byType(CatalogTile)).height;

  testWidgets('a tap opens it, and a tap on the top row closes it', (
    tester,
  ) async {
    await pump(tester, open: false);
    expect(height(tester), 64);
    expect(find.text('AC 80%'), findsNothing);

    await tester.tap(find.byType(CatalogTile));
    await tester.pumpAndSettle();
    expect(height(tester), 136);
    expect(find.text('AC 80%'), findsOneWidget);
    expect(find.text('DC 90%'), findsOneWidget);
    expect(
      tester.getCenter(find.text('AC 80%')).dy,
      lessThan(tester.getCenter(find.text('DC 90%')).dy),
    );

    await tester.tap(find.textContaining('64%'));
    await tester.pumpAndSettle();
    expect(height(tester), 64);
  });

  testWidgets('dragging snaps to the steps and sends once, on release', (
    tester,
  ) async {
    await pump(tester);
    final drag = await tester.startGesture(
      tester.getCenter(find.text('AC 80%')),
    );
    await drag.moveBy(const Offset(-20, 0));
    await drag.moveBy(const Offset(-40, 0));
    await tester.pump();
    expect(find.text('AC 60%'), findsOneWidget);
    expect(sent, isEmpty);
    await drag.up();
    await tester.pump();

    expect(sent, [
      ChargeLimitCommand(
        chargerType: ChargeLimitCommand_ChargerType.CHARGER_TYPE_AC,
        limitPercent: 60,
      ),
    ]);
    // It stays there until the car answers.
    expect(find.text('AC 60%'), findsOneWidget);
    expect(find.bySemanticsLabel('AC charge limit, sending'), findsOneWidget);
    await tester.drag(find.text('AC 60%'), const Offset(90, 0));
    expect(sent, hasLength(1), reason: 'one at a time');
    answer.complete(null);
    await tester.pumpAndSettle();
    expect(find.text('AC 80%'), findsOneWidget, reason: "the car's value");
  });

  testWidgets('it stops at 50 and 100%', (tester) async {
    await pump(tester);
    await tester.drag(find.text('DC 90%'), const Offset(-280, 0));
    await tester.pump();
    expect(sent.single.limitPercent, 50);
    expect(
      sent.single.chargerType,
      ChargeLimitCommand_ChargerType.CHARGER_TYPE_DC,
    );
    await tester.drag(find.text('AC 80%'), const Offset(280, 0));
    await tester.pump();
    expect(sent.last.limitPercent, 100);
    answer.complete(null);
    await tester.pumpAndSettle();
  });

  testWidgets('a tap, or a drag back to the same limit, sends nothing', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(find.text('AC 80%'));
    final drag = await tester.startGesture(
      tester.getCenter(find.text('AC 80%')),
    );
    await drag.moveBy(const Offset(60, 0));
    await drag.moveBy(const Offset(-60, 0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(sent, isEmpty);
    expect(find.text('AC 80%'), findsOneWidget);
  });

  testWidgets('holding the handle first drags it, not the tile', (
    tester,
  ) async {
    await pump(tester);
    final drag = await tester.startGesture(
      tester.getCenter(find.text('AC 80%')),
    );
    await tester.pump(const Duration(seconds: 1));
    await drag.moveBy(const Offset(15, 0));
    await drag.moveBy(const Offset(15, 0));
    await drag.up();
    await tester.pump();
    expect(heldTile, isFalse);
    expect(sent.single.limitPercent, 90);
    answer.complete(null);
    await tester.pumpAndSettle();
  });

  testWidgets('a refused limit goes back', (tester) async {
    await pump(tester);
    await tester.drag(find.text('AC 80%'), const Offset(30, 0));
    await tester.pump();
    expect(find.text('AC 90%'), findsOneWidget);
    answer.completeError(Exception('refused'));
    await tester.pumpAndSettle();
    expect(find.text('AC 80%'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('greyed out, a tap or a drag says why and sends nothing', (
    tester,
  ) async {
    await pump(tester, availability: CommandUiState.disabled);
    await tester.drag(find.text('AC 80%'), const Offset(60, 0));
    await tester.pump();
    expect(find.text('Not available right now.'), findsOneWidget);
    expect(find.text('AC 80%'), findsOneWidget);
    expect(sent, isEmpty);
  });

  testWidgets("doesn't open when the car can't set limits", (tester) async {
    await pump(tester, availability: CommandUiState.hidden);
    expect(height(tester), 64);
    expect(find.textContaining('64%'), findsOneWidget);
  });

  testWidgets('screen readers step through the limits', (tester) async {
    final handle = tester.ensureSemantics();
    await pump(tester);
    final ac = find.bySemanticsLabel('AC charge limit');
    expect(
      tester.getSemantics(ac),
      isSemantics(
        isSlider: true,
        value: '80%',
        increasedValue: '90%',
        decreasedValue: '70%',
        hasIncreaseAction: true,
        hasDecreaseAction: true,
      ),
    );
    tester.semantics.increase(find.semantics.byLabel('AC charge limit'));
    await tester.pump();
    expect(sent.single.limitPercent, 90);
    answer.complete(null);
    await tester.pumpAndSettle();
    handle.dispose();
  });

  testWidgets('an unknown limit shows a dash, also at a large text size', (
    tester,
  ) async {
    await pump(
      tester,
      basic: BasicState(batterySoc: 64, dcChargeLimitPercent: 100),
      textScale: 1.5,
    );
    expect(find.text('AC $kNoValue'), findsOneWidget);
    expect(find.text('DC 100%'), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(
      tester.getRect(find.text('DC 100%')).bottom,
      lessThan(tester.getRect(find.byType(CatalogTile)).bottom),
    );
  });
}
