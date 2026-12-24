import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/models/tile_catalog.dart';
import 'package:open_car_app/theme/app_text_styles.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/widgets/tiles/command_control.dart';
import 'package:open_car_app/widgets/tiles/tile_context.dart';
import 'package:open_car_app/widgets/tiles/tile_surface.dart';

/// A [ChoiceTileDefinition]: the title over one row per setting, with a button
/// for each value and the current one filled.
class ChoiceTile extends StatelessWidget {
  const ChoiceTile({super.key, required this.tile, required this.data});

  final ChoiceTileDefinition tile;
  final TileContext data;

  @override
  Widget build(BuildContext context) {
    return TileSurface(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          Text(
            tile.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTextStyles.buttonTitle,
          ),
          for (final choice in tile.choices)
            Expanded(
              child: _ChoiceRow(tile: tile, choice: choice, data: data),
            ),
        ],
      ),
    );
  }
}

class _ChoiceRow extends ConsumerWidget {
  const _ChoiceRow({
    required this.tile,
    required this.choice,
    required this.data,
  });

  final ChoiceTileDefinition tile;
  final TileChoice choice;
  final TileContext data;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = context.tokens;
    final shape = tokens.radiusSmall.shape();
    final selected = choice.selected(data.snapshot);

    Widget option(int value) {
      final on = value == selected;
      final text = choice.format(value);
      return CommandControl(
        id: '${tile.id}.${choice.id}.$value',
        command: tile.choiceCommand,
        send: () => ref.read(tileCommandSenderProvider)(
          tile.choiceCommand,
          choice.build(value),
        ),
        activityName: 'Set ${choice.accessibleLabel} to $text',
        semanticLabel:
            '${choice.accessibleLabel} $text${on ? ', selected' : ''}',
        shape: shape,
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: on ? tokens.accentContainer : tokens.surface,
            shape: shape.copyWith(
              side: BorderSide(color: on ? tokens.accent : tokens.outline),
            ),
          ),
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                text,
                style: TextStyle(
                  color: on ? tokens.onAccentContainer : tokens.text,
                  fontWeight: on ? FontWeight.w700 : null,
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 2,
      children: [
        ExcludeSemantics(
          child: SizedBox(
            width: 24,
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  choice.label,
                  style: TextStyle(color: tokens.textSecondary),
                ),
              ),
            ),
          ),
        ),
        for (final value in choice.options) Expanded(child: option(value)),
      ],
    );
  }
}
