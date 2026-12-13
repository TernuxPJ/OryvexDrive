import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/app_info.dart';
import '../models/drive_node.dart';
import '../models/transfer_item.dart';
import 'index_store_service.dart';
import 'telegram_service.dart';

/// Callbacks connecting WebDAV filesystem operations to ChannelFolders, Encryption, and Preloaders.
class WebDavHooks {
  final Uint8List? Function()? getEncryptionKey;
  final bool Function()? canOpenEncrypted;
  final Future<ChatRef?> Function(String path)? resolveChannelForPath;
  final void Function(String path)? onFolderCreated;
  final void Function(String from, String to, bool isCopy)? onMovedOrCopied;
  final bool Function(String path)? beforeDelete;
  final void Function(List<DriveNode> files)? onDirectoryListed;

  const WebDavHooks({
    this.getEncryptionKey,
    this.canOpenEncrypted,
    this.resolveChannelForPath,
    this.onFolderCreated,
    this.onMovedOrCopied,
    this.beforeDelete,
    this.onDirectoryListed,
  });
}

/// Native Dart HTTP/WebDAV server bound strictly to `127.0.0.1` on an ephemeral port.
///
/// Implements `OPTIONS`, `PROPFIND`, `PROPPATCH`, `GET` (with `Range`), `HEAD`,
/// `PUT` (streaming with 1.9 GB auto-splitting), `DELETE`, `MKCOL`, `MOVE`,
/// `COPY`, `LOCK`, and `UNLOCK`, reporting 1 PB of virtual capacity to Windows.
class WebDavServer {
  static const int defaultMaxPartSizeBytes = 1900 * 1024 * 1024; // 1.9 GB per Telegram file
  static const int virtualCapacityBytes = 1125899906842624; // 1 PB (1024^5)

  static const Map<String, String> _mimeTypes = <String, String>{
    '.txt': 'text/plain',
    '.html': 'text/html',
    '.json': 'application/json',
    '.jpg': 'image/jpeg',
    '.jpeg': 'image/jpeg',
    '.png': 'image/png',
    '.gif': 'image/gif',
    '.webp': 'image/webp',
    '.mp4': 'video/mp4',
    '.mkv': 'video/x-matroska',
    '.mp3': 'audio/mpeg',
    '.pdf': 'application/pdf',
    '.zip': 'application/zip',
  };

  final IndexStoreService index;
  final DriveStorageBackend storage;
  final String bearerToken;
  final void Function(String msg) log;
  final void Function()? onActivityChanged;
  final WebDavHooks hooks;
  final int maxPartSizeBytes;

  HttpServer? _server;
  int port = 0;
  final Map<String, TransferItem> activeTransfers = <String, TransferItem>{};
  final Map<String, TransferControl> _transferControls = <String, TransferControl>{};

  void pauseTransfer(String id) {
    final ctrl = _transferControls[id];
    final item = activeTransfers[id];
    if (ctrl != null && item != null) {
      ctrl.pause();
      item.paused = true;
      item.speedBytesPerSec = 0;
      item.statusLabel = 'Paused';
      onActivityChanged?.call();
    }
  }

  void resumeTransfer(String id) {
    final ctrl = _transferControls[id];
    final item = activeTransfers[id];
    if (ctrl != null && item != null) {
      ctrl.resume();
      item.paused = false;
      item.statusLabel = null;
      onActivityChanged?.call();
    }
  }

  void cancelTransfer(String id) {
    final ctrl = _transferControls[id];
    final item = activeTransfers[id];
    if (ctrl != null && item != null) {
      item.cancelled = true;
      item.paused = false;
      item.statusLabel = 'Cancelling...';
      ctrl.cancel();
      onActivityChanged?.call();
    }
  }
  final Random _random = Random.secure();

  WebDavServer({
    required this.index,
    required this.storage,
    required this.bearerToken,
    required this.log,
    this.onActivityChanged,
    this.hooks = const WebDavHooks(),
    this.maxPartSizeBytes = defaultMaxPartSizeBytes,
  });

  static String generateBearerToken() {
    final rng = Random.secure();
    final bytes = List<int>.generate(32, (_) => rng.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<int> start({int bindPort = 0}) async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, bindPort);
    _server!.idleTimeout = const Duration(seconds: 30);
    port = _server!.port;
    _server!.listen((request) {
      _handleRequest(request).catchError((Object e) {
        _sendError(request.response, e);
      });
    });
    return port;
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
    port = 0;
  }

  String _escapeXml(String input) => input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll("'", '&apos;')
      .replaceAll('"', '&quot;');

  String _hrefOf(String path, bool isDir) {
    final encoded =
        path.split('/').map((s) => Uri.encodeComponent(s)).join('/');
    return isDir && !encoded.endsWith('/') ? '$encoded/' : encoded;
  }

  String _pathOf(HttpRequest req) {
    String decoded;
    try {
      decoded = Uri.decodeComponent(req.uri.path);
    } catch (_) {
      decoded = req.uri.path;
    }
    return normalizeDrivePath(decoded);
  }

  TransferItem _trackTransfer(String type, String name, int total) {
    final id = List<int>.generate(4, (_) => _random.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final item = TransferItem(
      id: id,
      type: type,
      name: name,
      total: total,
      startedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    activeTransfers[id] = item;
    onActivityChanged?.call();
    return item;
  }

  void _untrackTransfer(TransferItem item) {
    activeTransfers.remove(item.id);
    onActivityChanged?.call();
  }

  void _sendError(HttpResponse res, Object error) {
    var statusCode = HttpStatus.internalServerError;
    var message = error.toString();
    if (error is DriveFsException) {
      message = error.message;
      switch (error.code) {
        case 'ENOENT':
          statusCode = HttpStatus.notFound;
        case 'EEXIST':
          statusCode = HttpStatus.preconditionFailed;
        case 'EISDIR':
          statusCode = HttpStatus.methodNotAllowed;
        case 'ENOTDIR':
          statusCode = HttpStatus.conflict;
        case 'EPERM':
        case 'EACCES':
          statusCode = HttpStatus.forbidden;
        case 'EINVAL':
          statusCode = HttpStatus.badRequest;
      }
    } else {
      log('WebDAV error: $error');
    }

    try {
      res.statusCode = statusCode;
      res.headers.contentType = ContentType.text;
      res.write(message);
      res.close();
    } catch (_) {}
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final res = req.response;

    if (bearerToken.isNotEmpty) {
      final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
      if (auth != 'Bearer $bearerToken') {
        res.statusCode = HttpStatus.unauthorized;
        res.headers.set('WWW-Authenticate', 'Bearer');
        await res.close();
        return;
      }
    }

    final targetPath = _pathOf(req);
    res.headers.set('DAV', '1,2');
    res.headers.set('MS-Author-Via', 'DAV');

    switch (req.method.toUpperCase()) {
      case 'OPTIONS':
        res.statusCode = HttpStatus.ok;
        res.headers.set(
          'Allow',
          'OPTIONS, GET, HEAD, PUT, DELETE, PROPFIND, PROPPATCH, MKCOL, MOVE, COPY, LOCK, UNLOCK',
        );
        await res.close();
      case 'PROPFIND':
        await _handlePropfind(req, res, targetPath);
      case 'PROPPATCH':
        await _handleProppatch(req, res, targetPath);
      case 'GET':
      case 'HEAD':
        await _handleGetOrHead(req, res, targetPath);
      case 'PUT':
        await _handlePut(req, res, targetPath);
      case 'DELETE':
        await _handleDelete(req, res, targetPath);
      case 'MKCOL':
        await _handleMkcol(req, res, targetPath);
      case 'MOVE':
      case 'COPY':
        await _handleMoveOrCopy(req, res, targetPath);
      case 'LOCK':
        await _handleLock(req, res, targetPath);
      case 'UNLOCK':
        res.statusCode = HttpStatus.noContent;
        await res.close();
      default:
        res.statusCode = HttpStatus.methodNotAllowed;
        await res.close();
    }
  }

  String _formatPropXml(DriveNode node) {
    final mtimeHttp = HttpDate.format(
      DateTime.fromMillisecondsSinceEpoch(node.mtime, isUtc: true),
    );
    final ctimeIso =
        DateTime.fromMillisecondsSinceEpoch(node.ctime, isUtc: true)
            .toIso8601String();
    final displayName =
        node.path == '/' ? AppInfo.appName : baseName(node.path);

    final buf = StringBuffer()
      ..write('<D:displayname>${_escapeXml(displayName)}</D:displayname>')
      ..write('<D:getlastmodified>$mtimeHttp</D:getlastmodified>')
      ..write('<D:creationdate>$ctimeIso</D:creationdate>');

    if (node.isDir) {
      buf.write('<D:resourcetype><D:collection/></D:resourcetype>');
      if (node.path == '/') {
        final used = index.stats().bytes;
        final available = virtualCapacityBytes - used;
        buf
          ..write('<D:quota-used-bytes>$used</D:quota-used-bytes>')
          ..write(
            '<D:quota-available-bytes>${available > 0 ? available : 0}</D:quota-available-bytes>',
          );
      }
    } else {
      final ext = p.extension(node.path).toLowerCase();
      final mime = _mimeTypes[ext] ?? 'application/octet-stream';
      final etag =
          '"${node.parts.map((pt) => pt.tag).join('-')}-${node.size}"';
      buf
        ..write('<D:resourcetype/>')
        ..write('<D:getcontentlength>${node.size}</D:getcontentlength>')
        ..write('<D:getcontenttype>$mime</D:getcontenttype>')
        ..write('<D:getetag>${_escapeXml(etag)}</D:getetag>');
    }

    buf.write(
      '<D:supportedlock><D:lockentry><D:lockscope><D:exclusive/></D:lockscope><D:locktype><D:write/></D:locktype></D:lockentry></D:supportedlock>',
    );

    return '<D:response><D:href>${_escapeXml(_hrefOf(node.path, node.isDir))}</D:href>'
        '<D:propstat><D:prop>$buf</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>';
  }

  Future<void> _handlePropfind(
    HttpRequest req,
    HttpResponse res,
    String targetPath,
  ) async {
    await req.drain<void>();
    final node = index.get(targetPath);
    if (node == null) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }

    final depth = req.headers.value('depth') == '0' ? 0 : 1;
    final xml = StringBuffer()
      ..write('<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">')
      ..write(_formatPropXml(node));

    if (depth > 0 && node.isDir) {
      final children = index.list(targetPath);
      for (final child in children) {
        xml.write(_formatPropXml(child));
      }
      hooks.onDirectoryListed?.call(
        children.where((c) => c.isFile).toList(),
      );
    }

    xml.write('</D:multistatus>');
    res.statusCode = 207;
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/xml; charset=utf-8');
    res.write(xml.toString());
    await res.close();
  }

  Future<void> _handleProppatch(
    HttpRequest req,
    HttpResponse res,
    String targetPath,
  ) async {
    final body = await utf8.decoder.bind(req).join();
    final node = index.get(targetPath);
    if (node == null) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }

    final propMatches = RegExp(
      r'<(?:[\w-]+:)?(Win32\w+|getlastmodified|[\w-]+)\s*(?:xmlns[^>]*)?>',
    ).allMatches(body);
    final ignored = <String>{'propertyupdate', 'set', 'prop', 'remove'};
    final propNames = propMatches
        .map((m) => m.group(1)!)
        .where((name) => !ignored.contains(name))
        .toSet();
    final propsXml = propNames
        .map((n) => '<Z:$n xmlns:Z="urn:schemas-microsoft-com:"/>')
        .join();

    res.statusCode = 207;
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/xml; charset=utf-8');
    res.write(
      '<?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">'
      '<D:response><D:href>${_escapeXml(_hrefOf(node.path, node.isDir))}</D:href>'
      '<D:propstat><D:prop>$propsXml</D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>'
      '</D:response></D:multistatus>',
    );
    await res.close();
  }

  Future<void> _handleGetOrHead(
    HttpRequest req,
    HttpResponse res,
    String targetPath,
  ) async {
    final node = index.get(targetPath);
    if (node == null) {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      return;
    }

    if (node.isDir) {
      res.statusCode = HttpStatus.ok;
      res.headers.contentType = ContentType.html;
      if (req.method.toUpperCase() != 'HEAD') {
        final items = index
            .list(targetPath)
            .map(
              (c) =>
                  '<li><a href="${_escapeXml(_hrefOf(c.path, c.isDir))}">${_escapeXml(baseName(c.path))}${c.isDir ? '/' : ''}</a></li>',
            )
            .join();
        res.write(
          '<!doctype html><meta charset="utf-8"><h3>${_escapeXml(node.path)}</h3><ul>$items</ul>',
        );
      }
      await res.close();
      return;
    }

    if (node.parts.any((pt) => pt.isEncrypted) &&
        hooks.canOpenEncrypted != null &&
        !hooks.canOpenEncrypted!()) {
      log(
        'Encrypted file blocked (vault locked): ${node.path} — unlock in Options > Encryption.',
      );
      res.statusCode = HttpStatus.forbidden;
      res.write('Encrypted file: unlock the encryption vault in Options.');
      await res.close();
      return;
    }

    final totalSize = node.size;
    var start = 0;
    var end = totalSize - 1;
    var statusCode = HttpStatus.ok;

    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    if (rangeHeader != null && totalSize > 0) {
      final match = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(rangeHeader);
      if (match != null) {
        final sStr = match.group(1)!;
        final eStr = match.group(2)!;
        if (sStr.isEmpty && eStr.isNotEmpty) {
          final suffix = int.parse(eStr);
          start = (totalSize - suffix).clamp(0, totalSize - 1);
        } else {
          start = int.parse(sStr);
          if (eStr.isNotEmpty) {
            end = int.parse(eStr).clamp(0, totalSize - 1);
          }
        }
        if (start >= totalSize || start > end) {
          res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          res.headers.set('Content-Range', 'bytes */$totalSize');
          await res.close();
          return;
        }
        statusCode = HttpStatus.partialContent;
      }
    }

    final contentLength = totalSize == 0 ? 0 : (end - start + 1);
    final ext = p.extension(node.path).toLowerCase();
    res.statusCode = statusCode;
    res.headers.set(
      HttpHeaders.contentTypeHeader,
      _mimeTypes[ext] ?? 'application/octet-stream',
    );
    res.headers.contentLength = contentLength;
    res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    res.headers.set(
      HttpHeaders.lastModifiedHeader,
      HttpDate.format(
        DateTime.fromMillisecondsSinceEpoch(node.mtime, isUtc: true),
      ),
    );
    res.headers.set(
      HttpHeaders.etagHeader,
      '"${node.parts.map((pt) => pt.tag).join('-')}-$totalSize"',
    );
    if (statusCode == HttpStatus.partialContent) {
      res.headers.set('Content-Range', 'bytes $start-$end/$totalSize');
    }

    if (req.method.toUpperCase() == 'HEAD' || totalSize == 0) {
      await res.close();
      return;
    }

    final transfer = _trackTransfer('downloading', baseName(node.path), contentLength);
    try {
      var partOffset = 0;
      for (final part in node.parts) {
        final partEnd = partOffset + part.size - 1;
        if (partEnd >= start && partOffset <= end) {
          final s = (start > partOffset ? start : partOffset) - partOffset;
          final e = (end < partEnd ? end : partEnd) - partOffset;
          await for (final chunk in storage.readRange(part, s, e)) {
            res.add(chunk);
            transfer.done += chunk.length;
            final now = DateTime.now().millisecondsSinceEpoch;
            if (now - transfer.lastNotifiedMs > 800) {
              transfer.lastNotifiedMs = now;
              onActivityChanged?.call();
            }
          }
        }
        partOffset += part.size;
      }
      await res.close();
    } catch (e) {
      log('Failed to read ${node.path}: $e');
      rethrow;
    } finally {
      _untrackTransfer(transfer);
    }
  }

  Future<void> _handlePut(
    HttpRequest req,
    HttpResponse res,
    String targetPath,
  ) async {
    if (targetPath == '/') {
      res.statusCode = HttpStatus.methodNotAllowed;
      await res.close();
      return;
    }

    var parent = index.get(parentPath(targetPath));
    if (parent == null || !parent.isDir) {
      try {
        index.mkdirp(parentPath(targetPath));
        parent = index.get(parentPath(targetPath));
        if (parent != null && parent.isDir) {
          log('Created missing parent folder for upload: ${parentPath(targetPath)}');
        }
      } catch (_) {
        parent = null;
      }
    }
    if (parent == null || !parent.isDir) {
      await req.drain<void>();
      res.statusCode = HttpStatus.conflict;
      res.write('Parent folder does not exist.');
      await res.close();
      return;
    }

    final existing = index.get(targetPath);
    if (existing != null && existing.isDir) {
      await req.drain<void>();
      res.statusCode = HttpStatus.methodNotAllowed;
      await res.close();
      return;
    }

    final name = baseName(targetPath);
    final clHeader = req.headers.value(HttpHeaders.contentLengthHeader);
    final expectedTotal = (clHeader != null && RegExp(r'^\d+$').hasMatch(clHeader))
        ? int.parse(clHeader)
        : null;
    final totalParts = expectedTotal != null
        ? ((expectedTotal / maxPartSizeBytes).ceil().clamp(1, 9999))
        : null;
    final encKey = hooks.getEncryptionKey?.call();
    final parts = <FilePart>[];
    final transfer = _trackTransfer('uploading', name, expectedTotal ?? 0);
    final control = TransferControl();
    _transferControls[transfer.id] = control;

    ChatRef? targetChannel;
    StreamingUploadHandle? currentUpload;
    var writtenInPart = 0;
    var uploadedPriorParts = 0;

    try {
      targetChannel = hooks.resolveChannelForPath != null
          ? await hooks.resolveChannelForPath!(targetPath)
          : null;

      void openNextPart() {
        final idx = parts.length;
        final isMulti =
            totalParts != null ? totalParts > 1 : idx > 0;
        final tgFileName = encKey != null
            ? '${List<int>.generate(8, (_) => _random.nextInt(256)).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}.odx'
            : (isMulti
                ? '$name.part${(idx + 1).toString().padLeft(3, '0')}'
                : name);
        final partExpected = expectedTotal != null
            ? (expectedTotal - idx * maxPartSizeBytes)
                .clamp(0, maxPartSizeBytes)
            : null;
        currentUpload = storage.startUpload(
          fileName: tgFileName,
          expectedSize: partExpected,
          targetChat: targetChannel,
          encryptionKey: encKey,
          onProgress: (sent) {
            transfer.done = uploadedPriorParts + sent;
            final now = DateTime.now().millisecondsSinceEpoch;
            final elapsed = ((now - transfer.startedAtMs) / 1000.0).clamp(0.1, 999999.0);
            transfer.speedBytesPerSec = transfer.paused ? 0 : transfer.done / elapsed;
            if (now - transfer.lastNotifiedMs > 400) {
              transfer.lastNotifiedMs = now;
              onActivityChanged?.call();
            }
          },
        );
        writtenInPart = 0;
      }

      Future<void> closeCurrentPart() async {
        final idx = parts.length;
        final isMulti = (totalParts != null && totalParts > 1) || idx > 0;
        final caption = encKey != null
            ? 'OryvexDrive (encrypted file)'
            : '$targetPath${isMulti ? ' (part ${idx + 1}${totalParts != null ? '/$totalParts' : ''})' : ''}';
        final result = await currentUpload!.finish(caption);
        uploadedPriorParts += result.size;
        parts.add(
          FilePart(
            msgId: result.msgId,
            size: result.size,
            chat: targetChannel,
            owned: targetChannel != null,
            encryptionIv: result.encryptionIv,
            fileId: result.fileId,
          ),
        );
        currentUpload = null;
      }

      await for (final rawChunk in req) {
        await control.checkpoint();
        var chunk = rawChunk;
        while (chunk.isNotEmpty) {
          await control.checkpoint();
          if (currentUpload == null) openNextPart();
          final remainingSpace = maxPartSizeBytes - writtenInPart;
          final take =
              chunk.length < remainingSpace ? chunk.length : remainingSpace;
          await currentUpload!.write(chunk.sublist(0, take));
          writtenInPart += take;
          chunk = chunk.sublist(take);
          if (writtenInPart >= maxPartSizeBytes) {
            await control.checkpoint();
            await closeCurrentPart();
          }
        }
      }

      await control.checkpoint();
      if (currentUpload != null && writtenInPart > 0) {
        await closeCurrentPart();
      }

      final receivedBytes = parts.fold<int>(0, (sum, pt) => sum + pt.size);
      if (expectedTotal != null && receivedBytes != expectedTotal) {
        throw StateError(
          'Incomplete upload ($receivedBytes of $expectedTotal bytes).',
        );
      }

      final oldParts = index.putFile(targetPath, size: receivedBytes, parts: parts);
      final elapsedSec =
          ((DateTime.now().millisecondsSinceEpoch - transfer.startedAtMs) /
                  1000.0)
              .clamp(0.1, 999999.0);
      final mb = (receivedBytes / 1048576.0).toStringAsFixed(1);
      log(
        'Uploaded to Telegram: $targetPath ($mb MB in ${elapsedSec.round()}s${encKey != null ? ', encrypted' : ''})',
      );

      unawaited(deleteOrphanParts(oldParts, graceDelay: const Duration(minutes: 2)));
      res.statusCode = existing != null ? HttpStatus.noContent : HttpStatus.created;
      await res.close();
    } on TransferCancelledException {
      await currentUpload?.cancel();
      if (parts.isNotEmpty) {
        unawaited(
          storage
              .deleteMessages(parts.map((pt) => pt.msgId).toList(), targetChannel)
              .catchError((_) {}),
        );
      }
      log('Upload cancelled: $targetPath');
      res.statusCode = 499;
      await res.close();
    } catch (e) {
      await currentUpload?.cancel();
      if (parts.isNotEmpty) {
        unawaited(
          storage
              .deleteMessages(parts.map((pt) => pt.msgId).toList(), targetChannel)
              .catchError((_) {}),
        );
      }
      rethrow;
    } finally {
      _transferControls.remove(transfer.id);
      _untrackTransfer(transfer);
    }
  }

  /// Deletes Telegram messages no longer referenced by any file in the index.
  Future<void> deleteOrphanParts(
    List<FilePart> parts, {
    Duration? graceDelay,
  }) async {
    if (parts.isEmpty) return;
    if (graceDelay != null) {
      Timer(graceDelay, () {
        unawaited(deleteOrphanParts(parts).catchError((_) {}));
      });
      return;
    }

    final used = index.usedPartTags();
    final grouped = <String, ({ChatRef? chat, Set<int> ids})>{};
    for (final pt in parts) {
      if (pt.chat != null && !pt.owned) continue;
      if (used.contains(pt.tag)) continue;
      final groupKey = pt.chat?.key ?? '';
      grouped.putIfAbsent(
        groupKey,
        () => (chat: pt.chat, ids: <int>{}),
      ).ids.add(pt.msgId);
    }

    for (final entry in grouped.values) {
      try {
        await storage.deleteMessages(entry.ids.toList(), entry.chat);
      } catch (e) {
        log('Could not delete orphan Telegram messages: $e');
      }
    }
  }

  Future<void> _handleDelete(
    HttpRequest req,
    HttpResponse res,
    String targetPath,
  ) async {
    final keepMessages = hooks.beforeDelete?.call(targetPath) ?? false;
    final removed = index.remove(targetPath);
    if (!keepMessages) {
      await deleteOrphanParts(removed);
    }
    res.statusCode = HttpStatus.noContent;
    await res.close();
  }

  Future<void> _handleMkcol(
    HttpRequest req,
    HttpResponse res,
    String targetPath,
  ) async {
    await req.drain<void>();
    if (index.get(targetPath) != null) {
      res.statusCode = HttpStatus.methodNotAllowed;
      await res.close();
      return;
    }
    if (index.get(parentPath(targetPath)) == null) {
      res.statusCode = HttpStatus.conflict;
      await res.close();
      return;
    }
    index.mkdir(targetPath);
    hooks.onFolderCreated?.call(targetPath);
    res.statusCode = HttpStatus.created;
    await res.close();
  }

  Future<void> _handleMoveOrCopy(
    HttpRequest req,
    HttpResponse res,
    String targetPath,
  ) async {
    final destHeader = req.headers.value('destination');
    if (destHeader == null || destHeader.isEmpty) {
      res.statusCode = HttpStatus.badRequest;
      res.write('Missing Destination header.');
      await res.close();
      return;
    }

    String destPath;
    try {
      final parsed = Uri.parse(destHeader);
      destPath = normalizeDrivePath(Uri.decodeComponent(parsed.path));
    } catch (_) {
      res.statusCode = HttpStatus.badRequest;
      await res.close();
      return;
    }

    final overwrite =
        (req.headers.value('overwrite') ?? 'T').toUpperCase() != 'F';
    final existed = index.get(destPath) != null;
    final isCopy = req.method.toUpperCase() == 'COPY';

    final removed = isCopy
        ? index.copy(targetPath, destPath, overwrite: overwrite)
        : index.move(targetPath, destPath, overwrite: overwrite);

    await deleteOrphanParts(removed);
    hooks.onMovedOrCopied?.call(targetPath, destPath, isCopy);

    res.statusCode = existed ? HttpStatus.noContent : HttpStatus.created;
    await res.close();
  }

  Future<void> _handleLock(
    HttpRequest req,
    HttpResponse res,
    String targetPath,
  ) async {
    await req.drain<void>();
    final tokenId = List<int>.generate(16, (_) => _random.nextInt(256))
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final lockToken = 'opaquelocktoken:$tokenId';

    if (index.get(targetPath) == null) {
      final parent = index.get(parentPath(targetPath));
      if (parent != null && parent.isDir) {
        index.putFile(targetPath, size: 0, parts: const <FilePart>[]);
      }
    }

    res.statusCode = HttpStatus.ok;
    res.headers.set(HttpHeaders.contentTypeHeader, 'application/xml; charset=utf-8');
    res.headers.set('Lock-Token', '<$lockToken>');
    res.write(
      '<?xml version="1.0" encoding="utf-8"?><D:prop xmlns:D="DAV:">'
      '<D:lockdiscovery><D:activelock><D:locktype><D:write/></D:locktype>'
      '<D:lockscope><D:exclusive/></D:lockscope><D:depth>0</D:depth>'
      '<D:timeout>Second-3600</D:timeout><D:locktoken><D:href>$lockToken</D:href></D:locktoken>'
      '</D:activelock></D:lockdiscovery></D:prop>',
    );
    await res.close();
  }
}
