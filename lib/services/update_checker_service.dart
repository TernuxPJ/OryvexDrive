import 'dart:convert';
import 'dart:io';

import '../core/app_info.dart';

/// Parsed GitHub release metadata.
class ReleaseInfo {
  final String tag;
  final String url;

  const ReleaseInfo({required this.tag, required this.url});
}

/// Actionable update recommendation when a newer release exists.
class AvailableUpdate {
  final String version;
  final String url;

  const AvailableUpdate({required this.version, required this.url});
}

typedef JsonFetcher = Future<Map<String, dynamic>> Function(Uri uri);

/// Checks GitHub Releases for newer SemVer versions of OryvexDrive (1-hour throttle).
class UpdateCheckerService {
  static const Duration checkInterval = Duration(hours: 1);
  static const Duration requestTimeout = Duration(seconds: 8);

  final String repo;
  final JsonFetcher _fetchJson;

  UpdateCheckerService({
    this.repo = AppInfo.githubRepo,
    JsonFetcher? fetchJson,
  }) : _fetchJson = fetchJson ?? defaultHttpJson;

  Uri get apiUri =>
      Uri.parse('https://api.github.com/repos/$repo/releases/latest');

  String get releaseTagPrefix => 'https://github.com/$repo/releases/tag/';

  /// Parses `"v1.2.3"` or `"1.2.3+4"` into `[1, 2, 3]`, or `null` if invalid.
  static List<int>? parseVersion(String? raw) {
    if (raw == null) return null;
    final cleaned = raw.trim().replaceFirst(RegExp(r'^v', caseSensitive: false), '');
    final match = RegExp(r'^(\d+)\.(\d+)\.(\d+)').firstMatch(cleaned);
    if (match == null) return null;
    return <int>[
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
    ];
  }

  /// Compares two SemVer strings: `-1` if `a < b`, `0` if equal/invalid, `1` if `a > b`.
  static int compareVersions(String? a, String? b) {
    final pa = parseVersion(a);
    final pb = parseVersion(b);
    if (pa == null || pb == null) return 0;
    for (var i = 0; i < 3; i++) {
      if (pa[i] != pb[i]) return pa[i] < pb[i] ? -1 : 1;
    }
    return 0;
  }

  /// Returns `true` when the cached check timestamp is missing or older than [interval].
  static bool needsCheck(
    Map<String, dynamic>? cache, {
    int? nowMs,
    Duration interval = checkInterval,
  }) {
    final checkedAt = (cache?['checkedAt'] as num?)?.toInt() ?? 0;
    if (checkedAt <= 0) return true;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return (now - checkedAt) >= interval.inMilliseconds;
  }

  /// Evaluates whether to show an update banner for [currentVersion].
  AvailableUpdate? evaluate({
    required String currentVersion,
    required Map<String, dynamic>? cache,
    String? skippedVersion,
  }) {
    final tag = cache?['tag'] as String?;
    if (tag == null || tag.isEmpty) return null;
    if (compareVersions(tag, currentVersion) <= 0) return null;
    if (skippedVersion != null &&
        skippedVersion.isNotEmpty &&
        compareVersions(skippedVersion, tag) >= 0) {
      return null;
    }
    final cleanVersion = tag.replaceFirst(RegExp(r'^v', caseSensitive: false), '');
    final url = (cache?['url'] as String?)?.isNotEmpty == true
        ? cache!['url'] as String
        : '$releaseTagPrefix$tag';
    return AvailableUpdate(version: cleanVersion, url: url);
  }

  /// Fetches the latest published, non-prerelease GitHub release.
  Future<ReleaseInfo> fetchLatestRelease() async {
    final json = await _fetchJson(apiUri);
    if (json['draft'] == true || json['prerelease'] == true) {
      throw const FormatException('Latest release is a draft or prerelease.');
    }
    final tag = json['tag_name']?.toString() ?? '';
    if (parseVersion(tag) == null) {
      throw FormatException('Unexpected release tag: $tag');
    }
    final htmlUrl = json['html_url']?.toString();
    return ReleaseInfo(
      tag: tag,
      url: (htmlUrl != null && htmlUrl.isNotEmpty)
          ? htmlUrl
          : '$releaseTagPrefix$tag',
    );
  }

  /// Default HTTPS JSON fetcher with timeout and size guard.
  static Future<Map<String, dynamic>> defaultHttpJson(Uri uri) async {
    final client = HttpClient()..connectionTimeout = requestTimeout;
    try {
      final request = await client.getUrl(uri).timeout(requestTimeout);
      request.headers.set('User-Agent', 'OryvexDrive-Update-Checker');
      request.headers.set('Accept', 'application/vnd.github+json');
      final response = await request.close().timeout(requestTimeout);
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw HttpException('HTTP ${response.statusCode}', uri: uri);
      }
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(requestTimeout);
      if (body.length > 512 * 1024) {
        throw const FormatException('GitHub API response too large.');
      }
      final decoded = jsonDecode(body);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid JSON payload.');
      }
      return decoded;
    } finally {
      client.close(force: true);
    }
  }
}
