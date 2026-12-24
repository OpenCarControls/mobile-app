import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:open_car_app/firmware/firmware_update_constants.g.dart';
import 'package:open_car_app/firmware/firmware_version.dart';

/// Where the firmware's releases are. A debug build can be pointed at a test
/// server (`docs/firmware-update.md`).
const _releasesUrl =
    'https://api.github.com/repos/OpenCarControls/firmware/releases'
    '?per_page=100';
const _debugReleasesUrl = String.fromEnvironment('FIRMWARE_RELEASES_URL');

/// How many pages of the list are read to find a platform's newest release.
const _maxPages = 5;

/// What the firmware's tags and files call a platform: `virtual-car` for
/// `opencar.cars.virtual_car.v1`.
String firmwareReleaseSlug(String platformName) {
  final parts = platformName.split('.');
  final slug = parts.length > 2 ? parts[parts.length - 2] : platformName;
  return slug.replaceAll('_', '-');
}

/// A firmware release for one vehicle platform and one hardware profile.
class FirmwareRelease {
  const FirmwareRelease({
    required this.platformName,
    required this.version,
    required this.notes,
    required this.packageUrl,
    required this.packageBytes,
  });

  /// The platform it is for ([VehicleDefinition.platformName]).
  final String platformName;
  final FirmwareVersion version;

  /// The release notes, in Markdown.
  final String notes;
  final Uri packageUrl;
  final int packageBytes;
}

/// The releases for [platformName] and [hardwareProfile] in GitHub's [json]
/// list, newest version first. Drafts, pre-releases and releases without a
/// package for that hardware are left out.
List<FirmwareRelease> parseFirmwareReleases(
  String json, {
  required String platformName,
  required String hardwareProfile,
}) {
  final slug = firmwareReleaseSlug(platformName);
  final tagPrefix = 'car-$slug-v';
  final releases = <FirmwareRelease>[];
  for (final release
      in (jsonDecode(json) as List).cast<Map<String, dynamic>>()) {
    final tag = release['tag_name'] as String? ?? '';
    if (release['draft'] == true ||
        release['prerelease'] == true ||
        !tag.startsWith(tagPrefix)) {
      continue;
    }
    final version = FirmwareVersion.tryParse(tag.substring(tagPrefix.length));
    if (version == null) continue;
    final packageName =
        'open-car-$slug-$hardwareProfile-v$version'
        '.$kFirmwarePackageExtension';
    for (final asset
        in (release['assets'] as List? ?? const [])
            .cast<Map<String, dynamic>>()) {
      if (asset['name'] != packageName) continue;
      releases.add(
        FirmwareRelease(
          platformName: platformName,
          version: version,
          notes: (release['body'] as String? ?? '').trim(),
          packageUrl: Uri.parse(asset['browser_download_url'] as String),
          packageBytes: asset['size'] as int? ?? 0,
        ),
      );
    }
  }
  return releases..sort((a, b) => b.version.compareTo(a.version));
}

/// The releases couldn't be read or downloaded.
class FirmwareDownloadException implements Exception {
  const FirmwareDownloadException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Reads the firmware's releases and downloads their packages.
class FirmwareReleases {
  FirmwareReleases(this._client);

  final http.Client _client;

  /// The releases for [platformName] and [hardwareProfile], newest first. The
  /// list holds every platform's, so a platform without a recent release may
  /// only be on a later page.
  Future<List<FirmwareRelease>> fetch({
    required String platformName,
    required String hardwareProfile,
  }) async {
    Uri? url = Uri.parse(
      kDebugMode && _debugReleasesUrl.isNotEmpty
          ? _debugReleasesUrl
          : _releasesUrl,
    );
    var releases = const <FirmwareRelease>[];
    for (var page = 0; page < _maxPages && url != null; page++) {
      final response = await _client
          .get(url, headers: {'Accept': 'application/vnd.github+json'})
          .timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        throw FirmwareDownloadException(
          'The release list is unavailable (${response.statusCode}).',
        );
      }
      releases = parseFirmwareReleases(
        response.body,
        platformName: platformName,
        hardwareProfile: hardwareProfile,
      );
      if (releases.isNotEmpty) break;
      url = _nextPage(response.headers['link']);
    }
    return releases;
  }

  /// The address of the next page in a `Link` header.
  static Uri? _nextPage(String? link) {
    final next = RegExp(r'<([^>]+)>;\s*rel="next"').firstMatch(link ?? '');
    return next == null ? null : Uri.parse(next.group(1)!);
  }

  /// Downloads the package of [release]. [onProgress] gets the part done, from
  /// 0 to 1.
  Future<Uint8List> download(
    FirmwareRelease release, {
    required void Function(double) onProgress,
  }) async {
    final response = await _client
        .send(http.Request('GET', release.packageUrl))
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw FirmwareDownloadException(
        'The download failed (${response.statusCode}).',
      );
    }
    final bytes = BytesBuilder(copy: false);
    final total = response.contentLength ?? release.packageBytes;
    await for (final part in response.stream.timeout(
      const Duration(seconds: 20),
    )) {
      bytes.add(part);
      if (total > 0) onProgress((bytes.length / total).clamp(0, 1));
    }
    return bytes.takeBytes();
  }
}
