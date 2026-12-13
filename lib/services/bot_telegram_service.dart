import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../models/app_state.dart';
import '../models/drive_node.dart';
import '../models/proxy_config.dart';
import 'encryption_service.dart';
import 'preview_cache_service.dart';
import 'proxy_service.dart';
import 'telegram_service.dart';

class _CachedFilePath {
  final String filePath;
  final int expiresAtMs;

  const _CachedFilePath({required this.filePath, required this.expiresAtMs});
}

/// Pure HTTPS Telegram Bot API storage backend (Way 2).
///
/// Requires only a `@BotFather` token and a private channel where the bot is an
/// administrator — zero `api_id`, zero `api_hash`, zero `my.telegram.org`, and
/// zero `tdjson.dll` dependency.
///
/// Files larger than 19 MB are automatically split by [WebDavServer] into 19 MB
/// parts (safely under the Bot API 20 MB `getFile` download limit) and streamed
/// transparently as a single file to Windows File Explorer.
class TelegramBotService implements DriveStorageBackend {
  /// 19 MiB per part to stay safely below Telegram Bot API's 20 MB `getFile` cap.
  static const int maxPartSizeBytes = 19 * 1024 * 1024;
  static const int readChunkSize = 1024 * 1024;
  static const String defaultApiBaseUrl = 'https://api.telegram.org';
  static const String indexFileName = 'oryvexdrive-index.json';

  static final RegExp _tokenPattern = RegExp(r'^\d{5,}:[A-Za-z0-9_-]{20,}$');
  static final RegExp _numericChatPattern = RegExp(r'^-?\d{5,}$');
  static final RegExp _usernameChatPattern =
      RegExp(r'^@[A-Za-z][A-Za-z0-9_]{3,}$');

  final String botToken;
  final String channelId;
  final String apiBaseUrl;
  final String tempDir;
  final void Function(String msg) log;

  PreviewCacheService? previewCache;
  Uint8List? masterEncryptionKey;

  int? resolvedChatId;
  String? channelTitle;
  TelegramUser? botUser;

  final ProxyService? proxyService;
  HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 30);
  final Random _random = Random.secure();
  final Map<String, _CachedFilePath> _filePathCache =
      <String, _CachedFilePath>{};

  TelegramBotService({
    required String botToken,
    required String channelId,
    String apiBaseUrl = defaultApiBaseUrl,
    required this.tempDir,
    this.previewCache,
    this.proxyService,
    required this.log,
  })  : botToken = normalizeToken(botToken),
        channelId = normalizeChannelId(channelId),
        apiBaseUrl = normalizeApiBaseUrl(apiBaseUrl);

  /// Validates and trims a `@BotFather` token.
  static String normalizeToken(String raw) {
    final clean = raw.trim();
    if (!_tokenPattern.hasMatch(clean)) {
      throw ArgumentError(
        'Invalid Bot Token format. Paste the full token from @BotFather (e.g. 123456789:AAH...).',
      );
    }
    return clean;
  }

  /// Validates and normalizes a Telegram channel ID (`-100...`) or `@username`.
  static String normalizeChannelId(String raw) {
    final clean = raw.trim();
    if (clean.isEmpty) {
      throw ArgumentError(
        'Enter your private channel ID (e.g. -1001234567890) or @channel_username.',
      );
    }
    if (_usernameChatPattern.hasMatch(clean) ||
        _numericChatPattern.hasMatch(clean)) {
      return clean;
    }
    if (clean.startsWith('https://t.me/') || clean.startsWith('t.me/')) {
      final seg = clean.split('/').where((s) => s.isNotEmpty).last;
      if (seg.isNotEmpty && !seg.startsWith('+')) {
        return '@$seg';
      }
    }
    throw ArgumentError(
      'Invalid channel identifier. Use a numeric channel ID like -1001234567890 or a public @username.',
    );
  }

  /// Validates and trims an optional custom Bot API Base URL (e.g. Cloudflare Worker proxy).
  static String normalizeApiBaseUrl(String raw) {
    final clean = raw.trim().replaceAll(RegExp(r'/+$'), '');
    if (clean.isEmpty) return defaultApiBaseUrl;
    final uri = Uri.tryParse(clean);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.host.isEmpty) {
      throw ArgumentError(
        'Invalid API Base URL. Use https://api.telegram.org or your HTTPS proxy URL.',
      );
    }
    return clean;
  }

  String get _effectiveChatId =>
      resolvedChatId != null ? resolvedChatId!.toString() : channelId;

  Uri _apiUri(String method) => Uri.parse('$apiBaseUrl/bot$botToken/$method');

  Uri _fileUri(String filePath) =>
      Uri.parse('$apiBaseUrl/file/bot$botToken/$filePath');


  /// Applies (or clears) the active SOCKS5, SOCKS4, or HTTP proxy on this Bot HTTP client.
  Future<void> applyProxy(ProxyEntry? proxy) async {
    final next = HttpClient()..connectionTimeout = const Duration(seconds: 30);
    if (proxyService != null) {
      await proxyService!.configureHttpClient(next, proxy);
    } else if (proxy == null) {
      next.findProxy = (_) => 'DIRECT';
    }
    final old = _http;
    _http = next;
    old.close(force: true);
  }

  /// Verifies the bot token, channel accessibility, and administrator permissions.
  Future<({TelegramUser user, int chatId, String title})>
      validateAndConnect() async {
    final me = await _callJson('getMe', const <String, dynamic>{});
    final botId = (me['id'] as num).toInt();
    final firstName = (me['first_name'] as String?) ?? 'Telegram Bot';
    final username = (me['username'] as String?) ?? '';
    botUser = TelegramUser(
      id: botId,
      name: '$firstName (Bot)',
      username: username,
    );

    final chat = await _callJson('getChat', <String, dynamic>{
      'chat_id': channelId,
    });
    final chatId = (chat['id'] as num).toInt();
    final title = (chat['title'] as String?) ??
        (chat['username'] != null ? '@${chat['username']}' : 'OryvexDrive Bot');
    resolvedChatId = chatId;
    channelTitle = title;

    try {
      final member = await _callJson('getChatMember', <String, dynamic>{
        'chat_id': chatId,
        'user_id': botId,
      });
      final status = (member['status'] as String?) ?? '';
      if (status != 'administrator' && status != 'creator') {
        throw StateError(
          'Bot @$username is not an administrator of "$title". Add the bot as an Admin with Post & Delete Messages permissions.',
        );
      }
    } catch (e) {
      if (e is StateError) rethrow;
      log('Could not verify bot admin status directly ($e); continuing.');
    }

    return (user: botUser!, chatId: chatId, title: title);
  }

  @override
  StreamingUploadHandle startUpload({
    required String fileName,
    int? expectedSize,
    ChatRef? targetChat,
    Uint8List? encryptionKey,
    void Function(int bytesSent)? onProgress,
  }) {
    final cipher = encryptionKey != null
        ? EncryptionService.createStreamCipher(encryptionKey)
        : null;
    final tmpPath = p.join(
      tempDir,
      'bot_up_${DateTime.now().millisecondsSinceEpoch}_${_random.nextInt(1 << 30)}.part',
    );
    return StreamingUploadHandle(
      tempFilePath: tmpPath,
      displayName: fileName,
      targetChat: targetChat,
      cipher: cipher,
      onProgress: onProgress,
      uploader: _uploadFile,
    );
  }

  Future<UploadPartResult> _uploadFile(
    String filePath,
    String displayName,
    String caption,
    ChatRef? targetChat,
    String? encryptionIv,
    int totalBytes,
    void Function(int bytesSent)? onProgress,
  ) async {
    final chatId = targetChat != null ? targetChat.id : _effectiveChatId;
    final result = await _uploadDocumentMultipart(
      chatId: chatId,
      filePath: filePath,
      fileName: displayName,
      caption: caption,
      onProgress: onProgress,
    );
    final msgId = (result['message_id'] as num).toInt();
    final fileId = _extractFileId(result);
    if (fileId == null || fileId.isEmpty) {
      throw StateError(
        'Telegram Bot API uploaded message $msgId but did not return a file_id.',
      );
    }
    return UploadPartResult(
      msgId: msgId,
      size: totalBytes,
      encryptionIv: encryptionIv,
      fileId: fileId,
    );
  }

  static String? _extractFileId(Map<String, dynamic> message) {
    final doc = message['document'];
    if (doc is Map && doc['file_id'] is String) {
      return doc['file_id'] as String;
    }
    final video = message['video'];
    if (video is Map && video['file_id'] is String) {
      return video['file_id'] as String;
    }
    final audio = message['audio'];
    if (audio is Map && audio['file_id'] is String) {
      return audio['file_id'] as String;
    }
    final anim = message['animation'];
    if (anim is Map && anim['file_id'] is String) {
      return anim['file_id'] as String;
    }
    final photo = message['photo'];
    if (photo is List && photo.isNotEmpty && photo.last is Map) {
      final fid = (photo.last as Map)['file_id'];
      if (fid is String) return fid;
    }
    return null;
  }

  @override
  Stream<Uint8List> readRange(FilePart part, int start, int end) async* {
    if (end < start) return;
    final fileId = part.fileId;
    if (fileId == null || fileId.isEmpty) {
      throw StateError(
        'File part (msg ${part.msgId}) was uploaded in TDLib mode and has no Bot file_id. Sign in with Way 1 (TDLib) to read it.',
      );
    }

    if (part.isEncrypted && masterEncryptionKey == null) {
      throw StateError(
        'This file is encrypted. Unlock your encryption vault in Options > Encryption.',
      );
    }

    final cache = previewCache;
    if (cache != null && start < readChunkSize && end < readChunkSize) {
      final cached = await cache.read(part.tag, 0);
      if (cached != null && cached.length > end) {
        final slice = cached.sublist(start, end + 1);
        yield part.isEncrypted
            ? EncryptionService.applyCtr(
                masterEncryptionKey!,
                part.encryptionIv!,
                start,
                slice,
              )
            : slice;
        return;
      }
    }

    final remotePath = await _resolveFilePath(fileId);
    final req = await _http.getUrl(_fileUri(remotePath));
    req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
    final resp = await req.close();

    if (resp.statusCode != HttpStatus.partialContent &&
        resp.statusCode != HttpStatus.ok) {
      final body = await utf8.decodeStream(resp);
      throw HttpException(
        'Bot file download failed (HTTP ${resp.statusCode}): $body',
      );
    }

    final isPartial = resp.statusCode == HttpStatus.partialContent;
    final shouldCacheHead = cache != null && start == 0 && end < readChunkSize;
    final headBuffer = shouldCacheHead ? BytesBuilder(copy: false) : null;

    var streamOffset = isPartial ? start : 0;
    var emittedOffset = start;

    await for (final rawChunk in resp) {
      final chunk = rawChunk is Uint8List ? rawChunk : Uint8List.fromList(rawChunk);
      if (chunk.isEmpty) continue;

      final chunkStart = streamOffset;
      final chunkEnd = streamOffset + chunk.length - 1;
      streamOffset += chunk.length;

      if (chunkEnd < start) continue;
      if (chunkStart > end) break;

      final sliceFrom = start > chunkStart ? start - chunkStart : 0;
      final sliceTo =
          end < chunkEnd ? (end - chunkStart + 1) : chunk.length;
      final slice = (sliceFrom == 0 && sliceTo == chunk.length)
          ? chunk
          : chunk.sublist(sliceFrom, sliceTo);

      if (slice.isEmpty) continue;
      if (headBuffer != null && headBuffer.length < readChunkSize) {
        headBuffer.add(slice);
      }

      if (part.isEncrypted) {
        yield EncryptionService.applyCtr(
          masterEncryptionKey!,
          part.encryptionIv!,
          emittedOffset,
          slice,
        );
      } else {
        yield slice;
      }
      emittedOffset += slice.length;
      if (emittedOffset > end) break;
    }

    if (cache != null && headBuffer != null && headBuffer.isNotEmpty) {
      final bytes = headBuffer.takeBytes();
      if (bytes.length <= readChunkSize) {
        unawaited(cache.write(part.tag, 0, bytes));
      }
    }
  }

  Future<String> _resolveFilePath(String fileId) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cached = _filePathCache[fileId];
    if (cached != null && cached.expiresAtMs > now) {
      return cached.filePath;
    }

    final res = await _callJson('getFile', <String, dynamic>{
      'file_id': fileId,
    });
    final filePath = res['file_path'] as String?;
    if (filePath == null || filePath.isEmpty) {
      throw StateError('Telegram Bot API did not return a downloadable file_path.');
    }
    _filePathCache[fileId] = _CachedFilePath(
      filePath: filePath,
      expiresAtMs: now + 30 * 60 * 1000, // Telegram file_path is valid ~1 hour
    );
    return filePath;
  }

  @override
  Future<void> deleteMessages(List<int> messageIds, [ChatRef? chat]) async {
    final chatId = chat != null ? chat.id : _effectiveChatId;
    for (final msgId in messageIds) {
      try {
        await _callJson('deleteMessage', <String, dynamic>{
          'chat_id': chatId,
          'message_id': msgId,
        });
      } catch (_) {
        // Ignore already-deleted or >48h messages cleanly.
      }
    }
  }

  /// Uploads `oryvexdrive-index.json` to the channel and pins it for multi-PC restore.
  Future<({int msgId, String fileId})> backupIndex(
    Map<String, dynamic> indexJson,
  ) async {
    final tmpPath = p.join(
      tempDir,
      'bot_index_${DateTime.now().millisecondsSinceEpoch}.json',
    );
    final file = File(tmpPath);
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(indexJson), flush: true);

    try {
      final msg = await _uploadDocumentMultipart(
        chatId: _effectiveChatId,
        filePath: tmpPath,
        fileName: indexFileName,
        caption: 'OryvexDrive Index Backup (Bot Mode)',
      );
      final msgId = (msg['message_id'] as num).toInt();
      final fileId = _extractFileId(msg) ?? '';
      try {
        await _callJson('pinChatMessage', <String, dynamic>{
          'chat_id': _effectiveChatId,
          'message_id': msgId,
          'disable_notification': true,
        });
      } catch (e) {
        log('Could not pin Bot Mode index message ($e).');
      }
      return (msgId: msgId, fileId: fileId);
    } finally {
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
  }

  /// Locates and downloads the latest pinned `oryvexdrive-index.json` in the channel.
  Future<({int msgId, String fileId, bool unchanged, Map<String, dynamic> data})?>
      findLatestIndex({
    int? lastKnownMsgId,
    String? lastKnownFileId,
  }) async {
    int? msgId;
    String? fileId;

    try {
      final chat = await _callJson('getChat', <String, dynamic>{
        'chat_id': _effectiveChatId,
      });
      final pinned = chat['pinned_message'];
      if (pinned is Map<String, dynamic>) {
        final doc = pinned['document'];
        final caption = (pinned['caption'] as String?) ?? '';
        final docName = doc is Map ? (doc['file_name'] as String?) ?? '' : '';
        if (doc is Map &&
            (docName == indexFileName || caption.contains('OryvexDrive Index'))) {
          msgId = (pinned['message_id'] as num?)?.toInt();
          fileId = doc['file_id'] as String?;
        }
      }
    } catch (_) {}

    if (fileId == null || fileId.isEmpty) {
      if (lastKnownFileId != null && lastKnownFileId.isNotEmpty) {
        fileId = lastKnownFileId;
        msgId = lastKnownMsgId ?? 0;
      } else {
        return null;
      }
    }

    if (lastKnownMsgId != null && msgId != null && msgId == lastKnownMsgId) {
      return (
        msgId: msgId,
        fileId: fileId,
        unchanged: true,
        data: const <String, dynamic>{},
      );
    }

    final remotePath = await _resolveFilePath(fileId);
    final req = await _http.getUrl(_fileUri(remotePath));
    final resp = await req.close();
    if (resp.statusCode != HttpStatus.ok) {
      return null;
    }
    final text = await utf8.decodeStream(resp);
    final decoded = jsonDecode(text);
    if (decoded is! Map) return null;

    return (
      msgId: msgId ?? 0,
      fileId: fileId,
      unchanged: false,
      data: Map<String, dynamic>.from(decoded),
    );
  }

  Future<Map<String, dynamic>> _callJson(
    String method,
    Map<String, dynamic> payload,
  ) async {
    HttpClientResponse resp;
    try {
      final req = await _http.postUrl(_apiUri(method));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(payload));
      resp = await req.close();
    } on SocketException catch (e) {
      throw SocketException(
        '${e.message} — Could not reach $apiBaseUrl. Open "Proxy" in the top bar to use System Proxy or add a SOCKS5 / SOCKS4 / HTTP proxy.',
      );
    } on TimeoutException catch (_) {
      throw TimeoutException(
        'Connection to $apiBaseUrl timed out. Open "Proxy" in the top bar to use System Proxy or add a SOCKS5 / SOCKS4 / HTTP proxy.',
      );
    }
    final body = await utf8.decodeStream(resp);

    Map<String, dynamic> parsed;
    try {
      parsed = Map<String, dynamic>.from(jsonDecode(body) as Map);
    } catch (_) {
      throw HttpException(
        'Telegram Bot API ($method) returned invalid JSON (HTTP ${resp.statusCode}).',
      );
    }

    if (parsed['ok'] != true) {
      final desc = (parsed['description'] as String?) ?? 'Unknown Bot API error';
      final code = parsed['error_code'] ?? resp.statusCode;
      throw StateError('Telegram Bot API error ($code): $desc');
    }

    final result = parsed['result'];
    if (result is Map) {
      return Map<String, dynamic>.from(result);
    }
    return <String, dynamic>{'value': result};
  }

  Future<Map<String, dynamic>> _uploadDocumentMultipart({
    required String chatId,
    required String filePath,
    required String fileName,
    required String caption,
    void Function(int bytesSent)? onProgress,
  }) async {
    final file = File(filePath);
    final fileLength = await file.length();
    final boundary =
        '----OryvexDriveBot${DateTime.now().microsecondsSinceEpoch}${_random.nextInt(1 << 20)}';

    final safeFileName = fileName.replaceAll('"', '_').replaceAll('\r', '').replaceAll('\n', '');
    final prefixStr = '--$boundary\r\n'
        'Content-Disposition: form-data; name="chat_id"\r\n\r\n'
        '$chatId\r\n'
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="caption"\r\n\r\n'
        '$caption\r\n'
        '--$boundary\r\n'
        'Content-Disposition: form-data; name="document"; filename="$safeFileName"\r\n'
        'Content-Type: application/octet-stream\r\n\r\n';
    final suffixStr = '\r\n--$boundary--\r\n';

    final prefixBytes = utf8.encode(prefixStr);
    final suffixBytes = utf8.encode(suffixStr);

    final req = await _http.postUrl(_apiUri('sendDocument'));
    req.headers.set(
      HttpHeaders.contentTypeHeader,
      'multipart/form-data; boundary=$boundary',
    );
    req.contentLength = prefixBytes.length + fileLength + suffixBytes.length;

    req.add(prefixBytes);
    var sent = 0;
    var sinceFlush = 0;
    await for (final chunk in file.openRead()) {
      req.add(chunk);
      sent += chunk.length;
      sinceFlush += chunk.length;
      if (sinceFlush >= 512 * 1024) {
        await req.flush();
        sinceFlush = 0;
      }
      onProgress?.call(sent);
    }
    req.add(suffixBytes);

    final resp = await req.close();
    final body = await utf8.decodeStream(resp);
    Map<String, dynamic> parsed;
    try {
      parsed = Map<String, dynamic>.from(jsonDecode(body) as Map);
    } catch (_) {
      throw HttpException(
        'sendDocument returned invalid JSON (HTTP ${resp.statusCode}).',
      );
    }

    if (parsed['ok'] != true) {
      final desc = (parsed['description'] as String?) ?? 'Upload failed';
      final code = parsed['error_code'] ?? resp.statusCode;
      throw StateError('Telegram Bot API upload error ($code): $desc');
    }
    return Map<String, dynamic>.from(parsed['result'] as Map);
  }

  Future<void> disconnect() async {
    _filePathCache.clear();
    _http.close(force: true);
  }
}
