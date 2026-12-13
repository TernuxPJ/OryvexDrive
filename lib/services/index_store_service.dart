import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/drive_node.dart';

/// Standard POSIX-like error codes used by the virtual filesystem and WebDAV server.
class DriveFsException implements Exception {
  final String code;
  final String message;

  const DriveFsException(this.code, this.message);

  @override
  String toString() => 'DriveFsException($code): $message';
}

/// Normalizes a virtual drive path to forward slashes starting with `/`.
String normalizeDrivePath(String raw) {
  final cleaned = raw.replaceAll('\\', '/');
  final segments = <String>[];
  for (final seg in cleaned.split('/')) {
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      if (segments.isNotEmpty) segments.removeLast();
    } else {
      segments.add(seg);
    }
  }
  return '/${segments.join('/')}';
}

/// Case-insensitive lookup key (matching Windows filesystem semantics).
String pathKey(String raw) => normalizeDrivePath(raw).toLowerCase();

/// Parent directory path of [raw].
String parentPath(String raw) {
  final n = normalizeDrivePath(raw);
  final idx = n.lastIndexOf('/');
  return idx <= 0 ? '/' : n.substring(0, idx);
}

/// Base filename or folder name of [raw].
String baseName(String raw) {
  final n = normalizeDrivePath(raw);
  return n.substring(n.lastIndexOf('/') + 1);
}

/// Result of a 3-way merge between base, local, and remote index snapshots.
class IndexMergeResult {
  final Map<String, dynamic> mergedJson;
  final bool identicalToRemote;

  const IndexMergeResult({
    required this.mergedJson,
    required this.identicalToRemote,
  });
}

/// Virtual filesystem index backed by local `index.json` and pinned Telegram backups.
///
/// Supports case-insensitive Windows paths, 30-day deletion tombstones,
/// zero-reupload move/copy operations, and multi-PC 3-way index merging.
class IndexStoreService {
  static const int tombstoneTtlMs = 30 * 24 * 3600 * 1000;
  static const String appSignature = 'oryvex-drive';

  final String filePath;
  final Map<String, DriveNode> _nodes = <String, DriveNode>{};
  final Map<String, Set<String>> _children = <String, Set<String>>{};

  Map<String, dynamic> meta = <String, dynamic>{};
  int rev = 0;
  void Function()? onChange;

  Timer? _saveTimer;

  IndexStoreService(this.filePath) {
    reset();
  }

  Iterable<DriveNode> get allNodes => _nodes.values;

  void reset() {
    _nodes.clear();
    _children.clear();
    meta = <String, dynamic>{};
    rev = 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    _nodes['/'] = DriveNode(path: '/', type: 'dir', mtime: now, ctime: now);
    _children['/'] = <String>{};
  }

  bool load() {
    final file = File(filePath);
    if (!file.existsSync()) return false;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map<String, dynamic>) {
        fromJson(decoded);
        return true;
      }
    } catch (_) {}
    return false;
  }

  void fromJson(Map<String, dynamic> data) {
    reset();
    rev = (data['rev'] as num?)?.toInt() ?? 0;
    final rawMeta = data['meta'];
    meta = rawMeta is Map<String, dynamic>
        ? Map<String, dynamic>.from(jsonDecode(jsonEncode(rawMeta)) as Map)
        : <String, dynamic>{};

    final rawNodes = (data['nodes'] as List?) ?? const <dynamic>[];
    final parsed = rawNodes
        .whereType<Map<String, dynamic>>()
        .map(DriveNode.fromJson)
        .toList()
      ..sort((a, b) => a.path.length.compareTo(b.path.length));

    for (final node in parsed) {
      if (node.path == '/') continue;
      _insert(node);
    }
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'app': appSignature,
        'version': 1,
        'rev': rev,
        'savedAt': DateTime.now().millisecondsSinceEpoch,
        'nodes': _nodes.values.map((n) => n.toJson()).toList(),
        'meta': jsonDecode(jsonEncode(meta)),
      };

  Map<String, int> _tombstones() {
    final raw = meta['tombstones'];
    if (raw is Map<String, dynamic>) {
      return raw.map((k, v) => MapEntry(k, (v as num?)?.toInt() ?? 0));
    }
    return <String, int>{};
  }

  void _setTombstone(String key, int timestampMs) {
    final map = (meta['tombstones'] as Map<String, dynamic>?) ??
        <String, dynamic>{};
    map[key] = timestampMs;
    meta['tombstones'] = map;
  }

  void _clearTombstone(String key) {
    final map = meta['tombstones'];
    if (map is Map<String, dynamic>) {
      map.remove(key);
      if (map.isEmpty) meta.remove('tombstones');
    }
  }

  void clearTombstonesPrefix(String dirPath) {
    final map = meta['tombstones'];
    if (map is! Map<String, dynamic>) return;
    final k = pathKey(dirPath);
    final prefix = k == '/' ? '/' : '$k/';
    map.removeWhere((tk, _) => tk == k || tk.startsWith(prefix));
    if (map.isEmpty) meta.remove('tombstones');
  }

  int tombstoneAt(String path) => _tombstones()[pathKey(path)] ?? 0;

  void _insert(DriveNode node) {
    final k = pathKey(node.path);
    final pk = pathKey(parentPath(node.path));
    if (!_nodes.containsKey(pk)) {
      mkdirp(parentPath(node.path), silent: true);
    }
    _nodes[k] = node;
    _children.putIfAbsent(pk, () => <String>{}).add(k);
    if (node.isDir) {
      _children.putIfAbsent(k, () => <String>{});
    }
  }

  void changed() {
    rev++;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 500), saveNow);
    onChange?.call();
  }

  void saveNow() {
    _saveTimer?.cancel();
    _saveTimer = null;
    final dir = Directory(p.dirname(filePath));
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }
    final tmp = File('$filePath.tmp');
    tmp.writeAsStringSync(jsonEncode(toJson()), flush: true);
    tmp.renameSync(filePath);
  }

  DriveNode? get(String path) => _nodes[pathKey(path)];

  List<DriveNode> list(String path) {
    final childKeys = _children[pathKey(path)];
    if (childKeys == null) return const <DriveNode>[];
    return childKeys
        .map((k) => _nodes[k])
        .whereType<DriveNode>()
        .toList();
  }

  DriveNode mkdirp(String path, {bool silent = false}) {
    final n = normalizeDrivePath(path);
    if (n == '/') return _nodes['/']!;
    final existing = get(n);
    if (existing != null) {
      if (!existing.isDir) {
        throw const DriveFsException(
          'ENOTDIR',
          'A file with that name already exists.',
        );
      }
      return existing;
    }
    mkdirp(parentPath(n), silent: true);
    final now = DateTime.now().millisecondsSinceEpoch;
    final node = DriveNode(path: n, type: 'dir', mtime: now, ctime: now);
    _insert(node);
    _clearTombstone(pathKey(n));
    if (!silent) {
      changed();
    } else {
      rev++;
    }
    return node;
  }

  DriveNode mkdir(String path) {
    final n = normalizeDrivePath(path);
    if (get(n) != null) {
      throw const DriveFsException('EEXIST', 'Already exists.');
    }
    final parent = get(parentPath(n));
    if (parent == null || !parent.isDir) {
      throw const DriveFsException('ENOENT', 'Parent folder does not exist.');
    }
    final node = mkdirp(n, silent: true);
    changed();
    return node;
  }

  /// Inserts or updates a file node and returns any replaced [FilePart]s.
  List<FilePart> putFile(
    String path, {
    required int size,
    required List<FilePart> parts,
    int? mtime,
  }) {
    final n = normalizeDrivePath(path);
    final parent = get(parentPath(n));
    if (parent == null || !parent.isDir) {
      throw const DriveFsException('ENOENT', 'Parent folder does not exist.');
    }
    final old = get(n);
    if (old != null && old.isDir) {
      throw const DriveFsException('EISDIR', 'Target path is a folder.');
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final node = DriveNode(
      path: old != null ? old.path : n,
      type: 'file',
      size: size,
      parts: parts,
      mtime: mtime ?? now,
      ctime: old?.ctime ?? now,
    );
    if (old != null) {
      _nodes[pathKey(n)] = node;
    } else {
      _insert(node);
    }
    _clearTombstone(pathKey(n));
    changed();
    return old?.parts ?? const <FilePart>[];
  }

  /// Recursively removes a file or folder, recording deletion tombstones.
  List<FilePart> remove(String path) {
    final k = pathKey(path);
    if (k == '/') {
      throw const DriveFsException('EPERM', 'Cannot delete the root folder.');
    }
    final node = _nodes[k];
    if (node == null) {
      throw const DriveFsException('ENOENT', 'Path not found.');
    }
    final removedParts = <FilePart>[];
    final now = DateTime.now().millisecondsSinceEpoch;

    void walk(String key) {
      final current = _nodes[key];
      if (current == null) return;
      if (current.isDir) {
        final kids = List<String>.from(_children[key] ?? const <String>{});
        for (final c in kids) {
          walk(c);
        }
      } else {
        removedParts.addAll(current.parts);
      }
      _nodes.remove(key);
      _children.remove(key);
      _setTombstone(key, now);
    }

    walk(k);
    _children[pathKey(parentPath(node.path))]?.remove(k);
    changed();
    return removedParts;
  }

  /// Moves or renames a file/folder inside the index without re-uploading to Telegram.
  List<FilePart> move(String from, String to, {bool overwrite = true}) {
    final src = get(from);
    if (src == null) {
      throw const DriveFsException('ENOENT', 'Source does not exist.');
    }
    final dst = normalizeDrivePath(to);
    final srcKey = pathKey(from);
    final dstKey = pathKey(dst);

    if (dstKey == srcKey && src.path == dst) return const <FilePart>[];
    if ('$dstKey/'.startsWith('$srcKey/') && dstKey != srcKey) {
      throw const DriveFsException(
        'EINVAL',
        'Cannot move a folder into itself.',
      );
    }
    final parent = get(parentPath(dst));
    if (parent == null || !parent.isDir) {
      throw const DriveFsException(
        'ENOENT',
        'Destination folder does not exist.',
      );
    }

    var removedParts = <FilePart>[];
    final existing = get(dst);
    if (existing != null && dstKey != srcKey) {
      if (!overwrite) {
        throw const DriveFsException('EEXIST', 'Destination already exists.');
      }
      removedParts = remove(dst);
    }

    final subtree = <DriveNode>[];
    void collect(String key) {
      final nd = _nodes[key];
      if (nd == null) return;
      subtree.add(nd);
      if (nd.isDir) {
        for (final c in _children[key] ?? const <String>{}) {
          collect(c);
        }
      }
    }

    collect(srcKey);
    final srcPath = src.path;
    final now = DateTime.now().millisecondsSinceEpoch;

    for (final nd in subtree) {
      final k = pathKey(nd.path);
      _nodes.remove(k);
      _children.remove(k);
      _setTombstone(k, now);
    }
    _children[pathKey(parentPath(srcPath))]?.remove(srcKey);

    for (final nd in subtree) {
      final updatedPath = dst + nd.path.substring(srcPath.length);
      final moved = nd.copyWith(path: updatedPath);
      _insert(moved);
      _clearTombstone(pathKey(moved.path));
    }

    changed();
    return removedParts;
  }

  /// Copies a file or folder by sharing underlying Telegram message references.
  List<FilePart> copy(String from, String to, {bool overwrite = true}) {
    final src = get(from);
    if (src == null) {
      throw const DriveFsException('ENOENT', 'Source does not exist.');
    }
    final dst = normalizeDrivePath(to);
    var removedParts = <FilePart>[];
    if (get(dst) != null) {
      if (!overwrite) {
        throw const DriveFsException('EEXIST', 'Destination already exists.');
      }
      removedParts = remove(dst);
    }

    final srcPath = src.path;
    final subtree = <DriveNode>[];
    void collect(String key) {
      final nd = _nodes[key];
      if (nd == null) return;
      subtree.add(nd);
      if (nd.isDir) {
        for (final c in _children[key] ?? const <String>{}) {
          collect(c);
        }
      }
    }

    collect(pathKey(from));
    for (final nd in subtree) {
      final cloned = DriveNode.fromJson(
        Map<String, dynamic>.from(jsonDecode(jsonEncode(nd.toJson())) as Map),
      );
      final copied = cloned.copyWith(
        path: dst + nd.path.substring(srcPath.length),
      );
      _insert(copied);
      _clearTombstone(pathKey(copied.path));
    }

    changed();
    return removedParts;
  }

  /// Returns the set of all Telegram part tags currently referenced by any file.
  Set<String> usedPartTags() {
    final tags = <String>{};
    for (final node in _nodes.values) {
      if (node.isFile) {
        for (final part in node.parts) {
          tags.add(part.tag);
        }
      }
    }
    return tags;
  }

  DriveStats stats() {
    var files = 0;
    var dirs = 0;
    var bytes = 0;
    for (final node in _nodes.values) {
      if (node.isFile) {
        files++;
        bytes += node.size;
      } else {
        dirs++;
      }
    }
    return DriveStats(
      files: files,
      dirs: dirs > 0 ? dirs - 1 : 0,
      bytes: bytes,
    );
  }

  void dispose() {
    _saveTimer?.cancel();
  }

  // -------------------- 3-Way Multi-PC Index Merge --------------------

  static String? _nodeSignature(Map<String, dynamic>? node) {
    if (node == null) return null;
    if (node['type'] == 'dir') return 'd';
    return jsonEncode(<dynamic>[node['size'], node['parts'], node['mtime']]);
  }

  static Map<String, dynamic> _mergeMeta(
    Map<String, dynamic>? base,
    Map<String, dynamic>? local,
    Map<String, dynamic>? remote,
  ) {
    final out = <String, dynamic>{
      ...?remote,
      ...?local,
    };

    // Merge synced chats map
    final baseChats = (base?['sync'] as Map?)?['chats'] as Map? ?? const {};
    final localChats = (local?['sync'] as Map?)?['chats'] as Map? ?? const {};
    final remoteChats = (remote?['sync'] as Map?)?['chats'] as Map? ?? const {};
    final mergedChats = <String, dynamic>{};

    for (final k in <String>{
      ...localChats.keys.map((e) => e.toString()),
      ...remoteChats.keys.map((e) => e.toString()),
    }) {
      final l = localChats[k] as Map?;
      final r = remoteChats[k] as Map?;
      final b = baseChats[k] as Map?;
      final chosen = l == null
          ? Map<String, dynamic>.from(r!)
          : r == null
              ? Map<String, dynamic>.from(l)
              : ((l['at'] as num?) ?? 0) >= ((r['at'] as num?) ?? 0)
                  ? Map<String, dynamic>.from(l)
                  : Map<String, dynamic>.from(r);
      final maxLastId = <int>[
        (l?['lastId'] as num?)?.toInt() ?? 0,
        (r?['lastId'] as num?)?.toInt() ?? 0,
        (b?['lastId'] as num?)?.toInt() ?? 0,
      ].reduce((a, c) => a > c ? a : c);
      chosen['lastId'] = maxLastId;
      mergedChats[k] = chosen;
    }

    out['sync'] = <String, dynamic>{
      ...?((remote?['sync'] as Map?)?.cast<String, dynamic>()),
      ...?((local?['sync'] as Map?)?.cast<String, dynamic>()),
      'chats': mergedChats,
    };

    // Merge encryption vault (most recent password change wins)
    final localVault =
        (local?['vault'] ?? local?['cifra']) as Map<String, dynamic>?;
    final remoteVault =
        (remote?['vault'] ?? remote?['cifra']) as Map<String, dynamic>?;
    if (localVault != null || remoteVault != null) {
      final lAt = (localVault?['at'] as num?)?.toInt() ?? 0;
      final rAt = (remoteVault?['at'] as num?)?.toInt() ?? 0;
      out['vault'] = lAt >= rAt ? (localVault ?? remoteVault) : remoteVault;
      out.remove('cifra');
    }

    // Merge Folders = Private Channels by channel ID
    final byChannelId = <String, Map<String, dynamic>>{};
    for (final side in <Map<String, dynamic>?>[base, remote, local]) {
      final folders =
          (side?['folders'] ?? side?['pastas']) as Map<String, dynamic>?;
      if (folders == null) continue;
      for (final entry in folders.values) {
        if (entry is! Map) continue;
        final map = Map<String, dynamic>.from(entry);
        final ref = map['ref'];
        if (ref is! Map || ref['id'] == null) continue;
        final id = ref['id'].toString();
        final current = byChannelId[id];
        final curLast = (current?['lastId'] as num?)?.toInt() ?? 0;
        final newLast = (map['lastId'] as num?)?.toInt() ?? 0;
        final maxLast = curLast > newLast ? curLast : newLast;
        final curAt = (current?['at'] as num?)?.toInt() ?? 0;
        final newAt = (map['at'] as num?)?.toInt() ?? 0;
        final chosen = (current == null || newAt >= curAt)
            ? Map<String, dynamic>.from(map)
            : Map<String, dynamic>.from(current);
        chosen['lastId'] = maxLast;
        byChannelId[id] = chosen;
      }
    }

    final activeIds = <String>{};
    for (final side in <Map<String, dynamic>?>[local, remote]) {
      final folders =
          (side?['folders'] ?? side?['pastas']) as Map<String, dynamic>?;
      if (folders == null) continue;
      for (final entry in folders.values) {
        if (entry is Map && entry['ref'] is Map && entry['ref']['id'] != null) {
          activeIds.add(entry['ref']['id'].toString());
        }
      }
    }

    final mergedFolders = <String, dynamic>{};
    for (final id in activeIds) {
      final entry = byChannelId[id];
      if (entry != null && entry['path'] is String) {
        mergedFolders[pathKey(entry['path'] as String)] = entry;
      }
    }
    out['folders'] = mergedFolders;
    out.remove('pastas');

    return out;
  }

  /// Performs a 3-way merge of [base], [local], and [remote] index JSON payloads
  /// with 30-day deletion tombstones.
  static IndexMergeResult mergeIndices(
    Map<String, dynamic>? base,
    Map<String, dynamic>? local,
    Map<String, dynamic>? remote, {
    int? nowMs,
  }) {
    Map<String, Map<String, dynamic>> toMap(Map<String, dynamic>? j) {
      final res = <String, Map<String, dynamic>>{};
      final nodes = (j?['nodes'] as List?) ?? const <dynamic>[];
      for (final raw in nodes) {
        if (raw is! Map) continue;
        final map = Map<String, dynamic>.from(raw);
        final path = map['path'] as String?;
        if (path == null || path == '/') continue;
        res[pathKey(path)] = map;
      }
      return res;
    }

    final bMap = toMap(base);
    final lMap = toMap(local);
    final rMap = toMap(remote);
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;

    final tl = (local?['meta'] as Map?)?['tombstones'] as Map? ?? const {};
    final tr = (remote?['meta'] as Map?)?['tombstones'] as Map? ?? const {};
    final tombstones = <String, int>{};

    for (final k in <String>{
      ...tl.keys.map((e) => e.toString()),
      ...tr.keys.map((e) => e.toString()),
    }) {
      final lVal = (tl[k] as num?)?.toInt() ?? 0;
      final rVal = (tr[k] as num?)?.toInt() ?? 0;
      final at = lVal > rVal ? lVal : rVal;
      final expired = at > 1000000000000 && (now - at) > tombstoneTtlMs;
      if (at > 0 && !expired) {
        tombstones[k] = at;
      }
    }

    final mergedNodes = <String, Map<String, dynamic>>{};
    for (final k in <String>{...lMap.keys, ...rMap.keys}) {
      final b = bMap[k];
      final l = lMap[k];
      final r = rMap[k];
      final sb = _nodeSignature(b);
      final sl = _nodeSignature(l);
      final sr = _nodeSignature(r);

      Map<String, dynamic>? picked;
      if (l != null && r != null) {
        if (sl == sr) {
          picked = l;
        } else if (sl == sb) {
          picked = r;
        } else if (sr == sb) {
          picked = l;
        } else {
          final rMtime = (r['mtime'] as num?)?.toInt() ?? 0;
          final lMtime = (l['mtime'] as num?)?.toInt() ?? 0;
          picked = rMtime > lMtime ? r : l;
        }
      } else if (l != null) {
        picked = (b != null && sl == sb) ? null : l;
      } else if (r != null) {
        picked = (b != null && sr == sb) ? null : r;
      }

      final tombAt = tombstones[k] ?? 0;
      if (picked != null && tombAt > 0) {
        final mtime = (picked['mtime'] as num?)?.toInt() ?? 0;
        final ctime = (picked['ctime'] as num?)?.toInt() ?? 0;
        final nodeTime = mtime > ctime ? mtime : ctime;
        if (tombAt >= nodeTime) {
          picked = null;
        } else {
          tombstones.remove(k);
        }
      }

      if (picked != null) {
        mergedNodes[k] = picked;
      }
    }

    final meta = _mergeMeta(
      (base?['meta'] as Map?)?.cast<String, dynamic>(),
      (local?['meta'] as Map?)?.cast<String, dynamic>(),
      (remote?['meta'] as Map?)?.cast<String, dynamic>(),
    );
    if (tombstones.isNotEmpty) {
      meta['tombstones'] = tombstones;
    } else {
      meta.remove('tombstones');
    }

    final nodesList = mergedNodes.values.toList();
    var identical = nodesList.length == rMap.length &&
        nodesList.every(
          (n) =>
              _nodeSignature(rMap[pathKey(n['path'] as String)]) ==
              _nodeSignature(n),
        );

    if (identical) {
      final remoteMeta = (remote?['meta'] as Map?) ?? const {};
      identical = jsonEncode((meta['sync'] as Map?)?['chats'] ?? const {}) ==
              jsonEncode((remoteMeta['sync'] as Map?)?['chats'] ?? const {}) &&
          jsonEncode(meta['folders'] ?? const {}) ==
              jsonEncode(
                remoteMeta['folders'] ?? remoteMeta['pastas'] ?? const {},
              ) &&
          jsonEncode(meta['vault']) ==
              jsonEncode(remoteMeta['vault'] ?? remoteMeta['cifra']) &&
          jsonEncode(meta['tombstones'] ?? const {}) ==
              jsonEncode(remoteMeta['tombstones'] ?? const {});
    }

    final localRev = (local?['rev'] as num?)?.toInt() ?? 0;
    final remoteRev = (remote?['rev'] as num?)?.toInt() ?? 0;
    final nextRev = (localRev > remoteRev ? localRev : remoteRev) +
        (identical ? 0 : 1);

    return IndexMergeResult(
      mergedJson: <String, dynamic>{
        'app': appSignature,
        'version': 1,
        'rev': nextRev,
        'nodes': nodesList,
        'meta': meta,
      },
      identicalToRemote: identical,
    );
  }
}
