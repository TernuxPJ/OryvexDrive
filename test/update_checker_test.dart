import 'package:flutter_test/flutter_test.dart';
import 'package:oryvex_drive/services/update_checker_service.dart';

void main() {
  group('UpdateCheckerService', () {
    test('parses and compares SemVer strings accurately', () {
      expect(UpdateCheckerService.parseVersion('v1.2.3'), <int>[1, 2, 3]);
      expect(UpdateCheckerService.parseVersion('2.10.0+42'), <int>[2, 10, 0]);
      expect(UpdateCheckerService.parseVersion('invalid'), isNull);

      expect(UpdateCheckerService.compareVersions('1.0.0', '1.0.1'), -1);
      expect(UpdateCheckerService.compareVersions('v1.2.0', '1.2.0'), 0);
      expect(UpdateCheckerService.compareVersions('2.0.0', '1.9.9'), 1);
    });

    test('enforces 1-hour polling throttle and skipped version suppression', () {
      final checker = UpdateCheckerService(repo: 'oryvexofficial/OryvexDrive');
      final now = DateTime.now().millisecondsSinceEpoch;

      expect(UpdateCheckerService.needsCheck(null, nowMs: now), isTrue);
      expect(
        UpdateCheckerService.needsCheck(
          <String, dynamic>{'checkedAt': now - 30 * 60 * 1000},
          nowMs: now,
        ),
        isFalse,
      );
      expect(
        UpdateCheckerService.needsCheck(
          <String, dynamic>{'checkedAt': now - 61 * 60 * 1000},
          nowMs: now,
        ),
        isTrue,
      );

      final cache = <String, dynamic>{
        'tag': 'v1.2.0',
        'url': 'https://github.com/oryvexofficial/OryvexDrive/releases/tag/v1.2.0',
      };
      final update = checker.evaluate(currentVersion: '1.1.0', cache: cache);
      expect(update?.version, '1.2.0');

      final skipped = checker.evaluate(
        currentVersion: '1.1.0',
        cache: cache,
        skippedVersion: '1.2.0',
      );
      expect(skipped, isNull);
    });

    test('fetches latest release using injectable JSON fetcher', () async {
      final checker = UpdateCheckerService(
        repo: 'oryvexofficial/OryvexDrive',
        fetchJson: (_) async => <String, dynamic>{
          'tag_name': 'v1.5.0',
          'html_url': 'https://github.com/oryvexofficial/OryvexDrive/releases/tag/v1.5.0',
          'draft': false,
          'prerelease': false,
        },
      );

      final release = await checker.fetchLatestRelease();
      expect(release.tag, 'v1.5.0');
      expect(release.url, contains('/releases/tag/v1.5.0'));
    });
  });
}
