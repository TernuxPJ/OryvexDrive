import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../models/app_state.dart';

class _CacheEntry {
  final int size;
  int lastUsedMs;

  _CacheEntry({required this.size, required this.lastUsedMs});
}

/// Persistent disk LRU read-preview cache.
///
/// Stores the first 1 MB of files (and trailing metadata chunks for videos)
/// so Windows File Explorer generates icons, thumbnails, and media properties
/// rapidly without downloading entire files.
class PreviewCacheService {
  static const int defaultLimitBytes = 1024 * 1024 * 1024; // 1 GB

  final String dirPath;
  int limitBytes;

  int _totalBytes = 0;
  final Map<String, _CacheEntry> _items = <String, _CacheEntry>{};
  late final Future<void> _ready;

  PreviewCacheService({
    required this.dirPath,
    int? limitBytes,
  }) : limitBytes = limitBytes ?? defaultLimitBytes {
    _ready = _loadExisting();
  }

  Future<void> _loadExisting() async {
    try {
      final dir = Directory(dirPath);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (!name.endsWith('.bin')) {
          await entity.delete().catchError((_) => entity);
          continue;
        }
        try {
          final stat = await entity.stat();
          _items[name] = _CacheEntry(
            size: stat.size,
            lastUsedMs: stat.modified.millisecondsSinceEpoch,
          );
          _totalBytes += stat.size;
        } catch (_) {}
      }
    } catch (_) {}
  }

  String _fileName(String key, int offset) {
    final hash = sha1.convert(utf8.encode('$key@$offset')).toString();
    return '$hash.bin';
  }

  Future<Uint8List?> read(String key, int offset) async {
    await _ready;
    if (limitBytes <= 0) return null;
    final name = _fileName(key, offset);
    final entry = _items[name];
    if (entry == null) return null;
    try {
      final bytes = await File(p.join(dirPath, name)).readAsBytes();
      entry.lastUsedMs = DateTime.now().millisecondsSinceEpoch;
      return bytes;
    } catch (_) {
      _items.remove(name);
      _totalBytes -= entry.size;
      return null;
    }
  }

  Future<void> write(String key, int offset, Uint8List data) async {
    await _ready;
    if (limitBytes <= 0 || data.isEmpty) return;
    final name = _fileName(key, offset);
    if (_items.containsKey(name)) return;

    final targetPath = p.join(dirPath, name);
    final tmpPath = '$targetPath.tmp';
    try {
      await File(tmpPath).writeAsBytes(data, flush: true);
      await File(tmpPath).rename(targetPath);
      _items[name] = _CacheEntry(
        size: data.length,
        lastUsedMs: DateTime.now().millisecondsSinceEpoch,
      );
      _totalBytes += data.length;
      if (_totalBytes > limitBytes) {
        await evictToLimit();
      }
    } catch (_) {
      final tmp = File(tmpPath);
      if (await tmp.exists()) {
        await tmp.delete().catchError((_) => tmp);
      }
    }
  }

  Future<void> evictToLimit() async {
    await _ready;
    final target = (limitBytes * 0.85).floor();
    final ordered = _items.entries.toList()
      ..sort((a, b) => a.value.lastUsedMs.compareTo(b.value.lastUsedMs));
    for (final entry in ordered) {
      if (_totalBytes <= target) break;
      _items.remove(entry.key);
      _totalBytes -= entry.value.size;
      final file = File(p.join(dirPath, entry.key));
      if (await file.exists()) {
        await file.delete().catchError((_) => file);
      }
    }
  }

  Future<void> clear() async {
    await _ready;
    for (final name in List<String>.from(_items.keys)) {
      final file = File(p.join(dirPath, name));
      if (await file.exists()) {
        await file.delete().catchError((_) => file);
      }
    }
    _items.clear();
    _totalBytes = 0;
  }

  PreviewCacheInfo info() => PreviewCacheInfo(
        files: _items.length,
        bytes: _totalBytes,
        limitBytes: limitBytes,
      );
}
