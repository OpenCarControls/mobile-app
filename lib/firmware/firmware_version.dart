/// A firmware version (`1.4.2`, `0.0.0-dev+3f2a91bc`), ordered like semantic
/// versions: a pre-release comes before its release, and what follows `+`
/// doesn't count.
class FirmwareVersion implements Comparable<FirmwareVersion> {
  const FirmwareVersion._(this.text, this._numbers, this._preRelease);

  /// Null when [text] isn't a version.
  static FirmwareVersion? tryParse(String text) {
    final match = RegExp(
      r'^(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$',
    ).firstMatch(text);
    if (match == null) return null;
    return FirmwareVersion._(text, [
      for (var i = 1; i <= 3; i++) int.parse(match[i]!),
    ], match[4]);
  }

  final String text;
  final List<int> _numbers;
  final String? _preRelease;

  @override
  int compareTo(FirmwareVersion other) {
    for (var i = 0; i < 3; i++) {
      final order = _numbers[i].compareTo(other._numbers[i]);
      if (order != 0) return order;
    }
    return switch ((_preRelease, other._preRelease)) {
      (null, null) => 0,
      (null, _) => 1,
      (_, null) => -1,
      (final a?, final b?) => a.compareTo(b),
    };
  }

  @override
  String toString() => text;
}
