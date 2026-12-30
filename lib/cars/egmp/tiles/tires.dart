import 'package:flutter/foundation.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:material_ui/material_ui.dart';

import 'package:open_car_app/cars/egmp/state_access.dart';
import 'package:open_car_app/cars/egmp/units.dart';
import 'package:open_car_app/formatting/units.dart';
import 'package:open_car_app/generated/opencar/cars/egmp/v1/egmp.pb.dart';
import 'package:open_car_app/models/tile_catalog.dart';
import 'package:open_car_app/theme/app_text_styles.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/widgets/tiles/state_tile.dart';
import 'package:open_car_app/widgets/tiles/tile_grid.dart';

/// At this or below, a tire is marked low: about 20% under the 250 kPa (36 psi)
/// on most E-GMP door labels. It is 29 psi, 200 kPa and 2.0 bar on the cluster.
/// The car's own warning isn't decoded.
const kLowTirePressureKpa = 200.0;

typedef _Tire = ({String name, double? kpa});

bool _isLow(_Tire tire) => tire.kpa != null && tire.kpa! <= kLowTirePressureKpa;

/// The four tires in reading order: front left, front right, rear left, rear
/// right.
List<_Tire> _tires(BasicState b) => [
  (
    name: 'front left',
    kpa: b.hasFrontLeftTirePressureKpa() ? b.frontLeftTirePressureKpa : null,
  ),
  (
    name: 'front right',
    kpa: b.hasFrontRightTirePressureKpa() ? b.frontRightTirePressureKpa : null,
  ),
  (
    name: 'rear left',
    kpa: b.hasRearLeftTirePressureKpa() ? b.rearLeftTirePressureKpa : null,
  ),
  (
    name: 'rear right',
    kpa: b.hasRearRightTirePressureKpa() ? b.rearRightTirePressureKpa : null,
  ),
];

/// The four tire pressures, placed as on the car seen from above, in the unit
/// the car shows them in, at 2×2 around a drawing of it. Low ones are marked.
final egmpTiresTile = CustomTileDefinition(
  id: 'tires',
  label: 'Tires',
  accessibleLabel: 'Tire pressures',
  tier: TileTier.basic,
  sizes: const [TileSpan(2, 1), TileSpan(2, 2)],
  describe: (data) {
    final b = egmpBasic(data.snapshot);
    final unit = b.displayPressureUnit;
    return [
      for (final tire in _tires(b))
        [
          tire.name,
          switch (tire.kpa) {
            final kpa? => '${formatPressure(kpa, unit)} ${unit.symbol}',
            null => 'unknown',
          },
          if (_isLow(tire)) 'low',
        ].join(' '),
    ].join(', ');
  },
  builder: (context, data) {
    final b = egmpBasic(data.snapshot);
    final tires = _tires(b);
    final unit = b.displayPressureUnit;
    final anyLow = tires.any(_isLow);
    final tokens = context.tokens;
    final label = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          'Tires',
          maxLines: 1,
          style: TextStyle(color: tokens.textSecondary),
        ),
        if (anyLow) ...[
          const SizedBox(width: 4),
          Icon(Symbols.warning, size: 16, color: tokens.danger),
        ],
      ],
    );
    final unitText = Text(unit.symbol, style: const TextStyle(fontSize: 13));
    Widget pressure(_Tire tire) => Expanded(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(
          switch (tire.kpa) {
            final kpa? => formatPressure(kpa, unit),
            null => kNoValue,
          },
          style: AppTextStyles.statValue.copyWith(
            height: 1.1,
            color: _isLow(tire) ? tokens.danger : null,
          ),
        ),
      ),
    );
    final pressures = Column(
      children: [
        for (final row in [tires.sublist(0, 2), tires.sublist(2)])
          Expanded(child: Row(children: [for (final t in row) pressure(t)])),
      ],
    );
    if (data.span.rows >= 2) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: FittedBox(fit: BoxFit.scaleDown, child: label),
              ),
              const SizedBox(width: 8),
              unitText,
            ],
          ),
          const SizedBox(height: 4),
          Expanded(
            child: Row(
              children: [
                Expanded(child: _side(tires[0], tires[2], pressure)),
                AspectRatio(
                  aspectRatio: _CarFromAbovePainter.aspectRatio,
                  child: CustomPaint(
                    painter: _CarFromAbovePainter(
                      body: tokens.textSecondary,
                      wheels: [
                        for (final tire in tires)
                          _isLow(tire) ? tokens.danger : tokens.text,
                      ],
                    ),
                  ),
                ),
                Expanded(child: _side(tires[1], tires[3], pressure)),
              ],
            ),
          ),
        ],
      );
    }
    return Row(
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [label, unitText],
          ),
        ),
        const SizedBox(width: 8),
        Expanded(child: pressures),
      ],
    );
  },
);

/// The pressures on one side of the car, each level with its wheel.
Widget _side(_Tire front, _Tire rear, Widget Function(_Tire) pressure) =>
    Column(
      children: [
        for (final tire in [front, rear])
          Expanded(child: Row(children: [pressure(tire)])),
      ],
    );

/// A car seen from above, its front up. The wheels sit a quarter of the height
/// from each end, level with the pressures next to them.
class _CarFromAbovePainter extends CustomPainter {
  _CarFromAbovePainter({required this.body, required this.wheels});

  /// Width over height.
  static const aspectRatio = 0.6;

  final Color body;

  /// Front left, front right, rear left, rear right.
  final List<Color> wheels;

  @override
  void paint(Canvas canvas, Size size) {
    // Drawn on a 60 × 100 grid.
    canvas.save();
    canvas.scale(size.width / 60, size.height / 100);
    for (final (i, color) in wheels.indexed) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(i.isEven ? 7 : 53, i < 2 ? 25 : 75),
            width: 6,
            height: 18,
          ),
          const Radius.circular(2.5),
        ),
        Paint()..color = color,
      );
    }
    final line = Paint()
      ..color = body
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    canvas.drawRRect(
      RRect.fromRectAndCorners(
        const Rect.fromLTRB(12, 2, 48, 98),
        topLeft: const Radius.elliptical(14, 14),
        topRight: const Radius.elliptical(14, 14),
        bottomLeft: const Radius.circular(7),
        bottomRight: const Radius.circular(7),
      ),
      line,
    );
    // The windshield and the rear window.
    canvas.drawPath(
      Path()
        ..moveTo(16, 34)
        ..quadraticBezierTo(30, 26, 44, 34)
        ..lineTo(40, 45)
        ..quadraticBezierTo(30, 41, 20, 45)
        ..close()
        ..moveTo(20, 78)
        ..quadraticBezierTo(30, 80, 40, 78)
        ..lineTo(43, 87)
        ..quadraticBezierTo(30, 91, 17, 87)
        ..close(),
      line,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_CarFromAbovePainter old) =>
      old.body != body || !listEquals(old.wheels, wheels);
}
