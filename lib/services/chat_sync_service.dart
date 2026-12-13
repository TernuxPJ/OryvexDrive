import 'package:path/path.dart' as p;

import '../models/drive_node.dart';
import '../models/sync_config.dart';
import 'index_store_service.dart';

/// Media attachment discovered while scanning a Telegram chat or channel.
class ScannedMediaItem {
  final int messageId;
  final int dateSeconds;
  final String fileName;
  final String mimeType;
  final int size;
  final String caption;
  final Map<String, dynamic>? thumb;

  const ScannedMediaItem({
    required this.messageId,
    required this.dateSeconds,
    required this.fileName,
    required this.mimeType,
    required this.size,
    this.caption = '',
    this.thumb,
  });
}

/// Abstract Telegram scanning contract used by [ChatSyncService].
abstract class TelegramMediaScanner {
  Stream<ScannedMediaItem> scanChatMedia(ChatRef chat, int minMessageId);
  Future<List<bool>> messagesExist(ChatRef? chat, List<int> messageIds);
}

/// Imports files from Telegram chats into `\Telegram\<Chat>\<Category>` without duplicating storage.
class ChatSyncService {
  static const String syncRootFolder = '/Telegram';

  static final List<(String, RegExp)> _categoryRules = <(String, RegExp)>[
    (
      'Photos',
      RegExp(
        r'^(jpe?g|png|gif|webp|bmp|heic|heif|tiff?|svg|ico|raw|cr2|nef|dng|psd)$',
      ),
    ),
    (
      'Videos',
      RegExp(r'^(mp4|mkv|avi|mov|wmv|flv|webm|m4v|3gp|ts|mts|m2ts|mpe?g|vob)$'),
    ),
    (
      'Music',
      RegExp(r'^(mp3|wav|flac|aac|ogg|oga|opus|m4a|wma|aiff?|mid|midi)$'),
    ),
    (
      'Documents',
      RegExp(
        r'^(pdf|docx?|xlsx?|xlsm|pptx?|txt|rtf|odt|ods|odp|csv|epub|mobi|azw3?|md|json|xml|html?|srt|ass)$',
      ),
    ),
    (
      'Programs',
      RegExp(
        r'^(exe|msi|msix|appx|apk|apks|xapk|apkm|aab|dmg|pkg|deb|rpm|appimage|bat|cmd|ps1|jar|sh|reg)$',
      ),
    ),
    (
      'Archives',
      RegExp(r'^(zip|rar|7z|tar|gz|tgz|bz2|xz|zst|iso|img|cab)$'),
    ),
  ];

  static final RegExp _windowsReservedNames =
      RegExp(r'^(con|prn|aux|nul|com\d|lpt\d)(\..*)?$', caseSensitive: false);

  /// Categorizes a file into `Photos`, `Videos`, `Music`, `Documents`, `Programs`, `Archives`, or `Other`.
  static String categorizeFile(String fileName, [String? mimeType]) {
    final ext = p.extension(fileName).replaceFirst('.', '').toLowerCase();
    for (final (category, pattern) in _categoryRules) {
      if (pattern.hasMatch(ext)) return category;
    }

    final mime = (mimeType ?? '').toLowerCase();
    if (mime.startsWith('image/')) return 'Photos';
    if (mime.startsWith('video/')) return 'Videos';
    if (mime.startsWith('audio/')) return 'Music';
    if (RegExp(r'pdf|msword|officedocument|text/').hasMatch(mime)) {
      return 'Documents';
    }
    if (RegExp(r'android\.package|msdownload|x-msi').hasMatch(mime)) {
      return 'Programs';
    }
    if (RegExp(r'zip|rar|7z|compressed|tar').hasMatch(mime)) {
      return 'Archives';
    }
    return 'Other';
  }

  /// Sanitizes a filename or chat title so it is always valid on Windows NTFS/WinFsp.
  static String safeWindowsName(String raw, {String fallback = 'unnamed'}) {
    var name = raw
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceAll(RegExp(r'[. ]+$'), '');

    if (_windowsReservedNames.hasMatch(name)) {
      name = '_$name';
    }
    if (name.isEmpty) {
      name = fallback;
    }
    if (name.length > 150) {
      var ext = p.extension(name);
      if (ext.length > 12) ext = ext.substring(0, 12);
      name = name.substring(0, 150 - ext.length) + ext;
    }
    return name;
  }

  /// Finds a non-colliding virtual path: `photo.jpg`, `photo (2).jpg`, `photo (3).jpg`, ...
  static String uniquePath(IndexStoreService index, String desiredPath) {
    if (index.get(desiredPath) == null) return desiredPath;
    final ext = p.posix.extension(desiredPath);
    final base = desiredPath.substring(0, desiredPath.length - ext.length);
    for (var i = 2;; i++) {
      final candidate = '$base ($i)$ext';
      if (index.get(candidate) == null) return candidate;
    }
  }

  /// Imports new files from all selected [chats] into [index].
  static Future<int> importChats({
    required TelegramMediaScanner scanner,
    required IndexStoreService index,
    required List<SyncChatItem> chats,
    void Function(String msg)? log,
    void Function(SyncProgress progress)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final knownTags = <String>{};
    for (final node in index.allNodes) {
      if (node.isFile) {
        for (final part in node.parts) {
          if (part.chat != null) knownTags.add(part.tag);
        }
      }
    }

    var totalImported = 0;

    for (final chat in chats) {
      if (isCancelled?.call() == true) break;
      final chatFolder =
          '$syncRootFolder/${safeWindowsName(chat.title, fallback: 'Chat')}';
      final chatKey = chat.ref.key;
      var maxMsgId = chat.lastId;
      var importedCount = 0;
      var scannedCount = 0;

      onProgress?.call(
        SyncProgress(chatTitle: chat.title, scanned: 0, imported: 0),
      );

      await for (final item in scanner.scanChatMedia(chat.ref, chat.lastId)) {
        if (isCancelled?.call() == true) break;
        scannedCount++;
        if (item.messageId > maxMsgId) maxMsgId = item.messageId;

        final tag = '$chatKey:${item.messageId}';
        if (knownTags.contains(tag)) continue;

        final category = categorizeFile(item.fileName, item.mimeType);
        final targetDir = '$chatFolder/$category';
        index.mkdirp(targetDir, silent: true);

        final fileName = safeWindowsName(
          item.fileName,
          fallback: 'file_${item.messageId}',
        );
        final targetPath = uniquePath(index, '$targetDir/$fileName');
        final mtime = item.dateSeconds > 0
            ? item.dateSeconds * 1000
            : DateTime.now().millisecondsSinceEpoch;

        if (index.tombstoneAt(targetPath) >= mtime) {
          knownTags.add(tag);
          continue;
        }

        final part = FilePart(
          msgId: item.messageId,
          size: item.size,
          chat: chat.ref,
          owned: false,
          thumb: item.thumb,
        );
        index.putFile(targetPath, size: item.size, parts: <FilePart>[part], mtime: mtime);
        knownTags.add(tag);
        importedCount++;
        totalImported++;

        if (importedCount % 10 == 0) {
          onProgress?.call(
            SyncProgress(
              chatTitle: chat.title,
              scanned: scannedCount,
              imported: importedCount,
            ),
          );
        }
      }

      chat.lastId = maxMsgId;
      chat.updatedAtMs = DateTime.now().millisecondsSinceEpoch;
      index.changed();
      log?.call('Sync: ${chat.title} -> $importedCount new file(s).');
    }

    return totalImported;
  }

  /// Removes files from the index whose backing messages were deleted in the main channel.
  static Future<int> reconcileMainChannel({
    required TelegramMediaScanner scanner,
    required IndexStoreService index,
    void Function(String msg)? log,
    Future<void> Function(List<FilePart> parts)? deleteOrphans,
  }) async {
    final checks = <(String, int)>[];
    for (final node in index.allNodes) {
      if (!node.isFile) continue;
      for (final part in node.parts) {
        if (part.chat == null) {
          checks.add((node.path, part.msgId));
        }
      }
    }
    if (checks.isEmpty) return 0;

    final missingPaths = <String>{};
    for (var i = 0; i < checks.length; i += 100) {
      final batch = checks.sublist(
        i,
        (i + 100) > checks.length ? checks.length : i + 100,
      );
      final existsFlags = await scanner.messagesExist(
        null,
        batch.map((e) => e.$2).toList(),
      );
      for (var j = 0; j < batch.length && j < existsFlags.length; j++) {
        if (!existsFlags[j]) {
          missingPaths.add(batch[j].$1);
        }
      }
    }

    var removedCount = 0;
    for (final filePath in missingPaths) {
      if (index.get(filePath) == null) continue;
      final remainingParts = index.remove(filePath);
      removedCount++;
      if (deleteOrphans != null && remainingParts.length > 1) {
        await deleteOrphans(remainingParts).catchError((_) {});
      }
    }

    if (removedCount > 0) {
      log?.call(
        'Main channel: $removedCount file(s) deleted on Telegram removed from the drive.',
      );
    }
    return removedCount;
  }
}
