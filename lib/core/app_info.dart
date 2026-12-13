/// Application metadata synchronized with pubspec.yaml, Runner.rc, and Inno Setup.
class AppInfo {
  static const String appName = 'OryvexDrive';
  static const String brandName = 'Oryvex';
  static const String appId = 'com.oryvex.oryvexdrive';
  static const String defaultChannelTitle = 'OryvexDrive';
  static const String githubRepo = 'oryvexofficial/OryvexDrive';
  static const String copyright = 'Copyright (c) 2026 Oryvex';

  /// Version injected via `--dart-define=APP_VERSION=X.Y.Z` during release builds.
  static const String version = String.fromEnvironment(
    'APP_VERSION',
    defaultValue: '1.0.0',
  );
}
