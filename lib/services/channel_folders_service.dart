import 'dart:async';
import 'dart:convert';

import 'package:path/path.dart' as p;

import '../models/drive_node.dart';
import '../models/sync_config.dart';
import 'chat_sync_service.dart';
import 'index_store_service.dart';
import 'telegram_service.dart';

/// Manages two-way synchronization between root folders (outside `\Telegram`)
/// and private Telegram channels.
class ChannelFoldersService {
  static const int _captionDelayMs = 10 * 60 * 1000;

  final IndexStoreService index;
  final TelegramService? Function() getTelegram;
  final Future<void> Function(List<FilePart> parts) deleteOrphans;
  final void Function(String msg) log;

  final Set<String> pendingRoots = <String>{};
  final Map<String, Future<Map<String, dynamic>>> _creating =
      <String, Future<Map<String, dynamic>>>{};
  Timer? _debounceTimer;

  ChannelFoldersService({
    required this.index,
    required this.getTelegram,
    required this.deleteOrphans,
    required this.log,
  });

  Map<String, dynamic> _folderMap() {
    final existing = index.meta['folders'];
    if (existing is Map<String, dynamic>) return existing;
    final legacy = index.meta['pastas'];
    if (legacy is Map<String, dynamic>) {
      index.meta['folders'] = legacy;
      index.meta.remove('pastas');
      return legacy;
    }
    final fresh = <String, dynamic>{};
    index.meta['folders'] = fresh;
    return fresh;
  }

  /// Returns the root folder segment for [path] (e.g. `"/Photos/2026/a.jpg"` -> `"/Photos"`),
  /// or `null` for `/` and `/Telegram`.
  String? rootFolderOf(String path) {
    final normalized = normalizeDrivePath(path);
    final parts = normalized.split('/');
    if (parts.length < 2 || parts[1].isEmpty) return null;
    final top = '/${parts[1]}';
    if (pathKey(top) == pathKey(ChatSyncService.syncRootFolder)) return null;
    return top;
  }

  Map<String, dynamic>? entryForRoot(String? rootPath) {
    if (rootPath == null) return null;
    final raw = _folderMap()[pathKey(rootPath)];
    return raw is Map<String, dynamic> ? raw : null;
  }

  Map<String, dynamic>? entryByChannelId(String channelId) {
    for (final val in _folderMap().values) {
      if (val is Map<String, dynamic> &&
          val['ref'] is Map &&
          val['ref']['id']?.toString() == channelId) {
        return val;
      }
    }
    return null;
  }

  /// Resolves the private channel for storing a new file at [path].
  Future<ChatRef?> resolveChannelForPath(String path) async {
    final top = rootFolderOf(path);
    if (top == null || normalizeDrivePath(path) == top) return null;
    final node = index.get(top);
    if (node == null || !node.isDir) return null;

    final existing = entryForRoot(top);
    if (existing != null && existing['off'] != true) {
      return ChatRef.fromJson(
        Map<String, dynamic>.from(existing['ref'] as Map),
      );
    }

    final created = await _createOrReactivate(top);
    return ChatRef.fromJson(Map<String, dynamic>.from(created['ref'] as Map));
  }

  Future<Map<String, dynamic>> _createOrReactivate(String top) {
    final k = pathKey(top);
    if (_creating.containsKey(k)) return _creating[k]!;

    final future = () async {
      final map = _folderMap();
      final existing = map[k] as Map<String, dynamic>?;
      if (existing != null && existing['off'] == true) {
        existing['off'] = false;
        existing['at'] = DateTime.now().millisecondsSinceEpoch;
        existing['lastId'] = 0;
        index.changed();
        log(
          'Folder "${baseName(top)}" re-linked to channel "${existing['title']}".',
        );
        return existing;
      }

      final tg = getTelegram();
      if (tg == null) {
        throw StateError('Telegram client is not connected.');
      }
      final title = baseName(top);
      final ref = await tg.createPrivateChannel(title);
      final entry = <String, dynamic>{
        'path': top,
        'title': title,
        'ref': ref.toJson(),
        'lastId': 0,
        'at': DateTime.now().millisecondsSinceEpoch,
      };
      map[k] = entry;
      index.changed();
      log('Private channel "$title" created for folder $top.');
      return entry;
    }();

    _creating[k] = future;
    future.whenComplete(() => _creating.remove(k));
    return future;
  }

  // -------------------- WebDAV Hooks --------------------

  void onFolderCreated(String path) {
    final top = rootFolderOf(path);
    if (top != null) {
      pendingRoots.add(top);
      _schedulePending();
    }
  }

  void onMovedOrCopied(String from, String to, bool isCopy) {
    final fromTop = rootFolderOf(from);
    final toTop = rootFolderOf(to);
    final entry = entryForRoot(fromTop);

    if (!isCopy && entry != null && normalizeDrivePath(from) == fromTop) {
      if (toTop != null && normalizeDrivePath(to) == toTop) {
        final map = _folderMap();
        map.remove(pathKey(fromTop!));
        entry['path'] = toTop;
        entry['title'] = baseName(toTop);
        entry['at'] = DateTime.now().millisecondsSinceEpoch;
        map[pathKey(toTop)] = entry;
        index.changed();
        if (entry['off'] != true) {
          final tg = getTelegram();
          final ref =
              ChatRef.fromJson(Map<String, dynamic>.from(entry['ref'] as Map));
          tg
              ?.renameChannel(ref, entry['title'] as String)
              .then((_) => log('Channel renamed to "${entry['title']}".'))
              .catchError((Object e) => log('Could not rename channel: $e'));
        }
        return;
      }
      entry['off'] = true;
      entry['at'] = DateTime.now().millisecondsSinceEpoch;
      index.changed();
    }

    if (toTop != null) {
      pendingRoots.add(toTop);
      _schedulePending();
    }
  }

  /// Called before deleting [path]. Returns `true` if Telegram messages should be kept intact.
  bool beforeDelete(String path) {
    final top = rootFolderOf(path);
    final entry = entryForRoot(top);
    if (entry == null || normalizeDrivePath(path) != top || entry['off'] == true) {
      return false;
    }
    entry['off'] = true;
    entry['at'] = DateTime.now().millisecondsSinceEpoch;
    index.changed();
    log(
      'Folder "${baseName(top!)}" removed from the drive. Channel "${entry['title']}" and its files stay safely on Telegram.',
    );
    return true;
  }

  void _schedulePending() {
    _debounceTimer?.cancel();
    _debounceTimer = Timer(const Duration(seconds: 8), () {
      unawaited(processPending().catchError((Object e) => log('Folders: $e')));
    });
  }

  Future<void> processPending() async {
    final batch = List<String>.from(pendingRoots);
    pendingRoots.clear();
    for (final top in batch) {
      final node = index.get(top);
      if (node == null || !node.isDir) continue;
      final existing = entryForRoot(top);
      final ref = (existing != null && existing['off'] != true)
          ? ChatRef.fromJson(Map<String, dynamic>.from(existing['ref'] as Map))
          : ChatRef.fromJson(
              Map<String, dynamic>.from(
                (await _createOrReactivate(top))['ref'] as Map,
              ),
            );
      await reallocateFilesToChannel(top, ref);
    }
  }

  /// Forwards files located inside [rootPath] from another channel into [targetRef] without re-uploading.
  Future<void> reallocateFilesToChannel(String rootPath, ChatRef targetRef) async {
    final tg = getTelegram();
    if (tg == null) return;

    final groups = <String, List<({DriveNode node, int partIndex})>>{};

    void walk(String dirPath) {
      for (final child in index.list(dirPath)) {
        if (child.isDir) {
          walk(child.path);
          continue;
        }
        for (var i = 0; i < child.parts.length; i++) {
          final pt = child.parts[i];
          if (pt.chat != null &&
              pt.chat!.type == 'channel' &&
              pt.chat!.id == targetRef.id) {
            continue;
          }
          final originKey = pt.chat != null ? jsonEncode(pt.chat!.toJson()) : 'main';
          groups.putIfAbsent(originKey, () => <({DriveNode node, int partIndex})>[]).add(
                (node: child, partIndex: i),
              );
        }
      }
    }

    walk(rootPath);
    var movedCount = 0;

    for (final entry in groups.entries) {
      final sourceChat = entry.key == 'main'
          ? null
          : ChatRef.fromJson(
              Map<String, dynamic>.from(jsonDecode(entry.key) as Map),
            );
      final items = entry.value;
      for (var i = 0; i < items.length; i += 100) {
        final batch = items.sublist(
          i,
          (i + 100) > items.length ? items.length : i + 100,
        );
        List<int> newIds;
        try {
          newIds = await tg.forwardMessages(
            sourceChat,
            batch.map((x) => x.node.parts[x.partIndex].msgId).toList(),
            targetRef,
          );
        } catch (e) {
          log('Could not move files into folder channel: $e');
          continue;
        }

        final oldParts = <FilePart>[];
        for (var j = 0; j < batch.length && j < newIds.length; j++) {
          final newMsgId = newIds[j];
          if (newMsgId == 0) continue;
          final target = batch[j];
          final currentNode = index.get(target.node.path);
          if (currentNode == null || target.partIndex >= currentNode.parts.length) {
            continue;
          }
          final updatedParts = List<FilePart>.from(currentNode.parts);
          final oldPart = updatedParts[target.partIndex];
          oldParts.add(oldPart);
          updatedParts[target.partIndex] = oldPart.copyWith(
            msgId: newMsgId,
            chat: targetRef,
            owned: true,
          );
          index.putFile(
            currentNode.path,
            size: currentNode.size,
            parts: updatedParts,
            mtime: currentNode.mtime,
          );
          movedCount++;
        }
        await deleteOrphans(oldParts);
      }
    }

    if (movedCount > 0) {
      log('$movedCount file(s) moved into private channel for $rootPath.');
    }
  }

  /// Detects newly created, renamed, or deleted private Telegram channels.
  Future<void> detectChannels() async {
    final tg = getTelegram();
    if (tg == null) return;

    final ownedChannels = await tg.listOwnedPrivateChannels();
    final syncChats =
        ((index.meta['sync'] as Map?)?['chats'] as Map?) ?? const {};
    final seenIds = <String>{};

    for (final ch in ownedChannels) {
      seenIds.add(ch.ref.id);
      final existing = entryByChannelId(ch.ref.id);
      if (existing != null) {
        if (existing['off'] == true || existing['title'] == ch.title) continue;
        final newPath = '/${ChatSyncService.safeWindowsName(ch.title, fallback: 'Channel')}';
        final oldPath = existing['path'] as String;
        if (pathKey(newPath) != pathKey(oldPath) &&
            index.get(newPath) == null &&
            index.get(oldPath) != null) {
          index.move(oldPath, newPath);
          final map = _folderMap();
          map.remove(pathKey(oldPath));
          existing['path'] = newPath;
          map[pathKey(newPath)] = existing;
          log('Channel renamed on Telegram: folder $oldPath is now $newPath.');
        }
        existing['title'] = ch.title;
        existing['at'] = DateTime.now().millisecondsSinceEpoch;
        index.changed();
        continue;
      }

      final syncEntry = syncChats['c${ch.ref.id}'] as Map?;
      if (syncEntry != null && syncEntry['on'] == true) continue;

      var folderPath =
          '/${ChatSyncService.safeWindowsName(ch.title, fallback: 'Channel')}';
      final existingNode = index.get(folderPath);
      if (existingNode != null && !existingNode.isDir) continue;

      final occupied = entryForRoot(folderPath);
      if (occupied != null && occupied['off'] != true) {
        folderPath = '$folderPath (channel)';
        if (index.get(folderPath) != null || entryForRoot(folderPath) != null) {
          continue;
        }
      }

      index.mkdirp(folderPath, silent: true);
      final actualPath = index.get(folderPath)!.path;
      _folderMap()[pathKey(actualPath)] = <String, dynamic>{
        'path': actualPath,
        'title': ch.title,
        'ref': ch.ref.toJson(),
        'lastId': 0,
        'at': DateTime.now().millisecondsSinceEpoch,
      };
      index.changed();
      log('Private channel "${ch.title}" detected -> mounted as folder $actualPath.');
    }

    // Remove folders whose backing Telegram channel was permanently deleted.
    final entries = List<MapEntry<String, dynamic>>.from(_folderMap().entries);
    for (final kv in entries) {
      final entry = kv.value as Map<String, dynamic>;
      final ref = ChatRef.fromJson(Map<String, dynamic>.from(entry['ref'] as Map));
      if (seenIds.contains(ref.id)) continue;
      if (await tg.channelExists(ref)) continue;

      final folderPath = entry['path'] as String;
      if (index.get(folderPath) != null) {
        index.remove(folderPath);
      }
      _folderMap().remove(kv.key);
      index.changed();
      log('Channel "${entry['title']}" was deleted on Telegram -> removed from folders.');
    }
  }

  /// Imports new files sent directly into linked private channels (e.g., from mobile).
  Future<int> importChannelFiles() async {
    final tg = getTelegram();
    if (tg == null) return 0;

    final knownTags = index.usedPartTags();
    var totalImported = 0;

    for (final raw in _folderMap().values) {
      if (raw is! Map<String, dynamic> || raw['off'] == true) continue;
      final folderPath = raw['path'] as String;
      final ref = ChatRef.fromJson(Map<String, dynamic>.from(raw['ref'] as Map));
      if (index.get(folderPath) == null) {
        index.mkdirp(folderPath, silent: true);
      }

      var maxId = (raw['lastId'] as num?)?.toInt() ?? 0;
      int? lowestDeferredId;
      var newlyImported = 0;

      await for (final item in tg.scanChatMedia(ref, maxId)) {
        if (item.messageId > maxId) maxId = item.messageId;
        final tag = '${ref.key}:${item.messageId}';
        if (knownTags.contains(tag)) continue;

        final caption = item.caption;
        if (caption.startsWith('OryvexDrive (encrypted')) continue;

        var destPath =
            '$folderPath/${ChatSyncService.safeWindowsName(item.fileName, fallback: 'file_${item.messageId}')}';
        if (caption.startsWith('/')) {
          if (RegExp(r'\(part \d+(/\d+)?\)$').hasMatch(caption)) continue;
          final ageMs =
              DateTime.now().millisecondsSinceEpoch - (item.dateSeconds * 1000);
          if (ageMs < _captionDelayMs) {
            if (lowestDeferredId == null || item.messageId < lowestDeferredId) {
              lowestDeferredId = item.messageId;
            }
            continue;
          }
          final orig = normalizeDrivePath(caption.trim());
          final relParts = orig.split('/').skip(2).toList();
          if (relParts.isNotEmpty) {
            final safeRel = relParts
                .map((s) => ChatSyncService.safeWindowsName(s))
                .join('/');
            destPath = '$folderPath/$safeRel';
          }
        }

        final dir = parentPath(destPath);
        final dirNode = index.get(dir);
        if (dirNode != null && !dirNode.isDir) continue;
        index.mkdirp(dir, silent: true);

        final finalPath = ChatSyncService.uniquePath(index, destPath);
        final mtime = item.dateSeconds > 0
            ? item.dateSeconds * 1000
            : DateTime.now().millisecondsSinceEpoch;
        if (index.tombstoneAt(finalPath) >= mtime) {
          knownTags.add(tag);
          continue;
        }

        final part = FilePart(
          msgId: item.messageId,
          size: item.size,
          chat: ref,
          owned: true,
          thumb: item.thumb,
        );
        index.putFile(finalPath, size: item.size, parts: <FilePart>[part], mtime: mtime);
        knownTags.add(tag);
        newlyImported++;
        totalImported++;
      }

      if (lowestDeferredId != null) {
        final prevLast = (raw['lastId'] as num?)?.toInt() ?? 0;
        final capped = lowestDeferredId - 1;
        maxId = capped > prevLast ? capped : prevLast;
      }
      if (maxId != (raw['lastId'] as num?)?.toInt()) {
        raw['lastId'] = maxId;
        index.changed();
      }
      if (newlyImported > 0) {
        log('Channel "${raw['title']}": $newlyImported new file(s) added to $folderPath.');
      }
    }

    return totalImported;
  }

  /// Removes files from linked folders when their backing messages were deleted on Telegram.
  Future<void> verifyDeletedMessages() async {
    final tg = getTelegram();
    if (tg == null) return;

    for (final raw in _folderMap().values) {
      if (raw is! Map<String, dynamic> || raw['off'] == true) continue;
      final folderPath = raw['path'] as String;
      final ref = ChatRef.fromJson(Map<String, dynamic>.from(raw['ref'] as Map));
      final checks = <(String, int)>[];

      void walk(String dirPath) {
        for (final child in index.list(dirPath)) {
          if (child.isDir) {
            walk(child.path);
          } else {
            for (final pt in child.parts) {
              if (pt.chat?.id == ref.id) {
                checks.add((child.path, pt.msgId));
              }
            }
          }
        }
      }

      walk(folderPath);
      final missing = <String>{};
      for (var i = 0; i < checks.length; i += 100) {
        final batch = checks.sublist(
          i,
          (i + 100) > checks.length ? checks.length : i + 100,
        );
        final existsFlags = await tg.messagesExist(
          ref,
          batch.map((e) => e.$2).toList(),
        );
        for (var j = 0; j < batch.length && j < existsFlags.length; j++) {
          if (!existsFlags[j]) missing.add(batch[j].$1);
        }
      }

      for (final filePath in missing) {
        if (index.get(filePath) == null) continue;
        final leftover = index.remove(filePath);
        await deleteOrphans(
          leftover.where((pt) => pt.chat?.id != ref.id).toList(),
        );
      }

      if (missing.isNotEmpty) {
        log(
          'Channel "${raw['title']}": ${missing.length} file(s) deleted on Telegram removed from drive.',
        );
      }
    }
  }

  /// Restores a previously removed channel folder back into the drive.
  void reactivateFolder(String key) {
    final entry = _folderMap()[key] as Map<String, dynamic>?;
    if (entry == null) throw StateError('Folder not found.');
    if (entry['deleted'] == true) {
      throw StateError('That channel was deleted on Telegram.');
    }
    final folderPath = entry['path'] as String;
    if (index.get(folderPath) != null && entryForRoot(folderPath) != entry) {
      throw StateError(
        'Another folder named $folderPath already exists. Rename it first.',
      );
    }
    entry['off'] = false;
    entry['lastId'] = 0;
    entry['at'] = DateTime.now().millisecondsSinceEpoch;
    index.clearTombstonesPrefix(folderPath);
    index.mkdirp(folderPath, silent: true);
    index.changed();
  }

  /// Forgets a folder entry from the list without touching Telegram.
  void forgetFolder(String key) {
    final map = _folderMap();
    final entry = map[key] as Map<String, dynamic>?;
    if (entry == null) throw StateError('Folder not found.');
    final folderPath = entry['path'] as String;
    if (index.get(folderPath) != null) {
      index.remove(folderPath);
    }
    map.remove(key);
    index.changed();
    log('Folder "${entry['title']}" removed from the folder list.');
  }

  List<ChannelFolderInfo> listFolders() {
    final result = <ChannelFolderInfo>[];
    for (final kv in _folderMap().entries) {
      if (kv.value is! Map<String, dynamic>) continue;
      final e = kv.value as Map<String, dynamic>;
      final off = e['off'] == true;
      var files = 0;
      if (!off) {
        final prefix = '${kv.key}/';
        for (final node in index.allNodes) {
          if (node.isFile && pathKey(node.path).startsWith(prefix)) files++;
        }
      }
      result.add(
        ChannelFolderInfo(
          key: kv.key,
          path: (e['path'] as String?) ?? '/',
          title: (e['title'] as String?) ?? p.posix.basename((e['path'] as String?) ?? ''),
          removedFromDrive: off,
          deletedOnTelegram: e['deleted'] == true || e['apagado'] == true,
          fileCount: files,
        ),
      );
    }
    result.sort((a, b) => a.path.toLowerCase().compareTo(b.path.toLowerCase()));
    return result;
  }

  void dispose() {
    _debounceTimer?.cancel();
  }
}
