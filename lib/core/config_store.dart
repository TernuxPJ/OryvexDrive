import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/proxy_config.dart';
import 'dpapi_service.dart';

/// Persistent JSON configuration store with Windows DPAPI protection for secrets.
class ConfigStore {
  static const List<String> _secretKeys = <String>[
    'apiHash',
    'botToken',
    'session',
    'encryptionKey',
    'proxySettingsJson',
  ];

  final String filePath;
  final DpapiService dpapi;

  Map<String, dynamic> _data = <String, dynamic>{};

  ConfigStore({
    required this.filePath,
    DpapiService? dpapi,
  }) : dpapi = dpapi ?? DpapiService();

  Map<String, dynamic> get data => _data;

  /// Loads `config.json` from disk and decrypts DPAPI-protected secret fields.
  Map<String, dynamic> load() {
    final file = File(filePath);
    if (!file.existsSync()) {
      _data = <String, dynamic>{};
      return _data;
    }
    try {
      final raw = jsonDecode(file.readAsStringSync());
      if (raw is Map<String, dynamic>) {
        _data = Map<String, dynamic>.from(raw);
      } else {
        _data = <String, dynamic>{};
      }
      for (final key in _secretKeys) {
        final val = _data[key];
        if (val is String && val.isNotEmpty) {
          try {
            _data[key] = dpapi.unprotectString(val);
          } catch (_) {
            _data[key] = '';
          }
        }
      }
    } catch (_) {
      _data = <String, dynamic>{};
    }
    return _data;
  }

  /// Encrypts secret fields with DPAPI and atomically persists `config.json`.
  void save([Map<String, dynamic>? updated]) {
    if (updated != null) {
      _data = Map<String, dynamic>.from(updated);
    }
    final toWrite = Map<String, dynamic>.from(_data);
    for (final key in _secretKeys) {
      final val = toWrite[key];
      if (val is String && val.isNotEmpty) {
        toWrite[key] = dpapi.protectString(val);
      }
    }

    final dir = Directory(p.dirname(filePath));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final tmpFile = File('$filePath.tmp');
    tmpFile.writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(toWrite),
      flush: true,
    );
    tmpFile.renameSync(filePath);
  }

  // Typed convenience accessors
  String get authMode =>
      (_data['authMode'] as String?) == 'bot' ? 'bot' : 'tdlib';
  String get apiId => (_data['apiId'] as String?) ?? '';
  String get apiHash => (_data['apiHash'] as String?) ?? '';
  String get botToken => (_data['botToken'] as String?) ?? '';
  String get botChannelId => (_data['botChannelId'] as String?) ?? '';
  String get botApiBaseUrl => (_data['botApiBaseUrl'] as String?) ?? '';
  String get session => (_data['session'] as String?) ?? '';
  String get driveLetter => (_data['driveLetter'] as String?) ?? 'T';
  int get cacheSizeGb => (_data['cacheSizeGb'] as num?)?.toInt() ?? 10;
  String get uploadMode =>
      (_data['uploadMode'] as String?) == 'direct' ? 'direct' : 'cache';
  String get cacheDir => (_data['cacheDir'] as String?) ?? '';
  int get previewCacheMb => (_data['previewCacheMb'] as num?)?.toInt() ?? 1024;
  bool get autoMount => (_data['autoMount'] as bool?) ?? true;
  bool get autoStart => (_data['autoStart'] as bool?) ?? false;
  bool get preloadThumbnails => (_data['preloadThumbnails'] as bool?) ?? true;
  bool get encryptUploads => (_data['encryptUploads'] as bool?) ?? false;
  String get encryptionKey => (_data['encryptionKey'] as String?) ?? '';
  bool get syncAuto => (_data['syncAuto'] as bool?) ?? true;
  String get syncMode =>
      (_data['syncMode'] as String?) == 'daily' ? 'daily' : 'interval';
  int get syncIntervalMinutes =>
      ((_data['syncIntervalMinutes'] as num?)?.toInt() ?? 15).clamp(5, 1440);
  String get syncDailyTime => (_data['syncDailyTime'] as String?) ?? '03:00';
  int? get lastBackupMsgId => (_data['lastBackupMsgId'] as num?)?.toInt();
  String? get lastBackupFileId => _data['lastBackupFileId'] as String?;
  String? get skippedUpdateVersion => _data['skippedUpdateVersion'] as String?;


  ProxySettings get proxySettings {
    final raw = _data['proxySettingsJson'];
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          return ProxySettings.fromJson(Map<String, dynamic>.from(decoded));
        }
      } catch (_) {}
    }
    return const ProxySettings();
  }

  void setProxySettings(ProxySettings settings) {
    _data['proxySettingsJson'] = jsonEncode(settings.toJson());
    save();
  }

  Map<String, dynamic>? get channel {
    final c = _data['channel'];
    return c is Map<String, dynamic> ? c : null;
  }

  Map<String, dynamic>? get updateCache {
    final c = _data['updateCache'];
    return c is Map<String, dynamic> ? c : null;
  }
}
