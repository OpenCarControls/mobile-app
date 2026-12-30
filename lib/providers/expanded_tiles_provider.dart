import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The ids of the dashboard tiles the user has opened, like the Battery tile
/// for its charge limits. Tiles start closed; this isn't saved.
class ExpandedTilesNotifier extends Notifier<Set<String>> {
  @override
  Set<String> build() => const {};

  void toggle(String id) =>
      state = state.contains(id) ? ({...state}..remove(id)) : {...state, id};
}

final expandedTilesProvider =
    NotifierProvider<ExpandedTilesNotifier, Set<String>>(
      ExpandedTilesNotifier.new,
    );
