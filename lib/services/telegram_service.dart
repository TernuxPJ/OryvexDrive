import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../core/app_info.dart';
import '../models/app_state.dart';
import '../models/drive_node.dart';
import '../models/proxy_config.dart';
import '../models/sync_config.dart';
import 'chat_sync_service.dart';
import 'encryption_service.dart';
import 'preview_cache_service.dart';

typedef _TdCreateClientIdNative = Int32 Function();
typedef _TdCreateClientIdDart = int Function();

typedef _TdSendNative = Void Function(Int32 clientId, Pointer<Utf8> request);
typedef _TdSendDart = void Function(int clientId, Pointer<Utf8> request);

typedef _TdReceiveNative = Pointer<Utf8> Function(Double timeout);
typedef _TdReceiveDart = Pointer<Utf8> Function(double timeout);

typedef _TdExecuteNative = Pointer<Utf8> Function(Pointer<Utf8> request);
typedef _TdExecuteDart = Pointer<Utf8> Function(Pointer<Utf8> request);

/// Result of completing a streaming upload to Telegram.
class UploadPartResult {
  final int msgId;
  final int size;
  final String? encryptionIv;
  final String? fileId;

  const UploadPartResult({
    required this.msgId,
    required this.size,
    this.encryptionIv,
    this.fileId,
  });
}

/// Active streaming upload handle for a single file part (up to 1.9 GB).
class StreamingUploadHandle {
  final String tempFilePath;
  final String displayName;
  final ChatRef? targetChat;
  final StreamFileCipher? cipher;
  final void Function(int bytesSent)? onProgress;
  final Future<UploadPartResult> Function(
    String filePath,
    String displayName,
    String caption,
    ChatRef? targetChat,
    String? encryptionIv,
    int totalBytes,
    void Function(int bytesSent)? onProgress,
  ) _uploader;

  IOSink? _sink;
  int _writtenBytes = 0;
  bool _cancelled = false;

  StreamingUploadHandle({
    required this.tempFilePath,
    required this.displayName,
    required this.targetChat,
    required this.cipher,
    required this.onProgress,
    required Future<UploadPartResult> Function(
      String filePath,
      String displayName,
      String caption,
      ChatRef? targetChat,
      String? encryptionIv,
      int totalBytes,
      void Function(int bytesSent)? onProgress,
    ) uploader,
  }) : _uploader = uploader {
    final file = File(tempFilePath);
    file.parent.createSync(recursive: true);
    _sink = file.openWrite();
  }

  Future<void> write(Uint8List chunk) async {
    if (_cancelled || chunk.isEmpty) return;
    final out = cipher != null ? cipher!.process(chunk) : chunk;
    _sink?.add(out);
    _writtenBytes += chunk.length;
    // Report ingestion progress up to 50% while buffering, then 50-100% during TDLib upload.
    onProgress?.call(_writtenBytes ~/ 2);
  }

  Future<UploadPartResult> finish(String caption) async {
    if (_cancelled) {
      throw StateError('Upload was cancelled.');
    }
    await _sink?.flush();
    await _sink?.close();
    _sink = null;
    try {
      return await _uploader(
        tempFilePath,
        displayName,
        caption,
        targetChat,
        cipher?.ivBase64,
        _writtenBytes,
        (uploaded) => onProgress?.call((_writtenBytes ~/ 2) + (uploaded ~/ 2)),
      );
    } finally {
      await _cleanupTemp();
    }
  }

  Future<void> cancel() async {
    _cancelled = true;
    try {
      await _sink?.close();
    } catch (_) {}
    _sink = null;
    await _cleanupTemp();
  }

  Future<void> _cleanupTemp() async {
    try {
      final f = File(tempFilePath);
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
}

/// Abstract storage backend interface consumed by [WebDavServer].
abstract class DriveStorageBackend {
  StreamingUploadHandle startUpload({
    required String fileName,
    int? expectedSize,
    ChatRef? targetChat,
    Uint8List? encryptionKey,
    void Function(int bytesSent)? onProgress,
  });

  Stream<Uint8List> readRange(FilePart part, int start, int end);

  Future<void> deleteMessages(List<int> messageIds, [ChatRef? chat]);
}

/// TDLib (`tdjson.dll`) native MTProto client bound via `dart:ffi`.
class TelegramService implements DriveStorageBackend, TelegramMediaScanner {
  static const int readChunkSize = 1024 * 1024; // 1 MiB ranged read chunk
  static const String indexFileName = 'oryvexdrive-index.json';

  final int apiId;
  final String apiHash;
  final String tdlibDbDir;
  final String tempDir;
  final String? tdjsonDllPath;
  final void Function(String msg) log;

  PreviewCacheService? previewCache;
  Uint8List? masterEncryptionKey;

  int? _clientId;
  int? mainChannelChatId;
  String? mainChannelTitle;

  DynamicLibrary? _tdlib;
  _TdCreateClientIdDart? _tdCreateClientId;
  _TdSendDart? _tdSend;
  _TdExecuteDart? _tdExecute;

  Isolate? _receiverIsolate;
  ReceivePort? _receivePort;
  StreamSubscription<dynamic>? _receiveSub;

  int _requestCounter = 0;
  final Map<String, Completer<Map<String, dynamic>>> _pending =
      <String, Completer<Map<String, dynamic>>>{};

  String _authStateType = '';
  String? _currentQrLink;
  void Function(String qrLink)? _onQrUpdated;
  Completer<bool>? _authReadyCompleter;
  Completer<String>? _authStepCompleter;

  bool _connected = false;
  bool _disposed = false;

  TelegramService({
    required this.apiId,
    required this.apiHash,
    required this.tdlibDbDir,
    required this.tempDir,
    this.tdjsonDllPath,
    this.previewCache,
    required this.log,
  });

  /// Resolves `tdjson.dll` next to the executable or under `vendor/tdlib/`.
  static String? locateTdjsonDll() {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final candidates = <String>[
      p.join(exeDir, 'tdjson.dll'),
      p.join(exeDir, 'vendor', 'tdlib', 'tdjson.dll'),
      p.join(Directory.current.path, 'vendor', 'tdlib', 'tdjson.dll'),
      p.join(Directory.current.path, 'tdjson.dll'),
    ];
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  static bool isTdlibPresent() => locateTdjsonDll() != null;

  /// Loads `tdjson.dll`, starts the background receiver isolate, and initializes TDLib.
  Future<void> connect() async {
    if (_connected) return;
    final dllPath = tdjsonDllPath ?? locateTdjsonDll();
    if (dllPath == null || !File(dllPath).existsSync()) {
      throw StateError(
        'tdjson.dll was not found. Place TDLib binaries in vendor/tdlib/ or next to OryvexDrive.exe.',
      );
    }

    _tdlib = DynamicLibrary.open(dllPath);
    _tdCreateClientId = _tdlib!
        .lookupFunction<_TdCreateClientIdNative, _TdCreateClientIdDart>(
      'td_create_client_id',
    );
    _tdSend = _tdlib!.lookupFunction<_TdSendNative, _TdSendDart>('td_send');
    _tdExecute =
        _tdlib!.lookupFunction<_TdExecuteNative, _TdExecuteDart>('td_execute');

    // Suppress verbose TDLib console logging.
    _executeSync(<String, dynamic>{
      '@type': 'setLogVerbosityLevel',
      'new_verbosity_level': 1,
    });

    _clientId = _tdCreateClientId!();
    _receivePort = ReceivePort();
    _receiveSub = _receivePort!.listen(_handleIncomingPayload);
    _receiverIsolate = await Isolate.spawn<_ReceiverConfig>(
      _tdReceiveLoop,
      _ReceiverConfig(dllPath: dllPath, sendPort: _receivePort!.sendPort),
    );

    _connected = true;
    await _sendTdlibParameters();
  }

  void _executeSync(Map<String, dynamic> request) {
    final ptr = jsonEncode(request).toNativeUtf8();
    try {
      _tdExecute?.call(ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  Future<Map<String, dynamic>> send(
    Map<String, dynamic> request, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    if (!_connected || _clientId == null || _tdSend == null) {
      throw StateError('TDLib client is not connected.');
    }
    final extra = 'req_${++_requestCounter}';
    final payload = Map<String, dynamic>.from(request)..['@extra'] = extra;
    final completer = Completer<Map<String, dynamic>>();
    _pending[extra] = completer;

    final rawPtr = jsonEncode(payload).toNativeUtf8();
    try {
      _tdSend!(_clientId!, rawPtr);
    } finally {
      calloc.free(rawPtr);
    }

    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(extra);
        throw TimeoutException(
          'TDLib request ${request['@type']} timed out after ${timeout.inSeconds}s.',
        );
      },
    );
  }


  /// Applies a SOCKS5, SOCKS4 (via local HTTP bridge), or HTTP proxy to TDLib.
  Future<void> applyProxy(
    ProxyEntry? proxy, {
    int? localHttpBridgePort,
  }) async {
    if (!_connected) return;
    try {
      if (proxy == null) {
        await send(const <String, dynamic>{'@type': 'disableProxy'});
        return;
      }
      if (proxy.type == ProxyType.socks5) {
        await send(<String, dynamic>{
          '@type': 'addProxy',
          'server': proxy.host,
          'port': proxy.port,
          'enable': true,
          'type': <String, dynamic>{
            '@type': 'proxyTypeSocks5',
            'username': proxy.username,
            'password': proxy.password,
          },
        });
      } else if (proxy.type == ProxyType.http) {
        await send(<String, dynamic>{
          '@type': 'addProxy',
          'server': proxy.host,
          'port': proxy.port,
          'enable': true,
          'type': <String, dynamic>{
            '@type': 'proxyTypeHttp',
            'username': proxy.username,
            'password': proxy.password,
            'http_only': false,
          },
        });
      } else if (proxy.type == ProxyType.socks4 && localHttpBridgePort != null) {
        await send(<String, dynamic>{
          '@type': 'addProxy',
          'server': '127.0.0.1',
          'port': localHttpBridgePort,
          'enable': true,
          'type': const <String, dynamic>{
            '@type': 'proxyTypeHttp',
            'username': '',
            'password': '',
            'http_only': false,
          },
        });
      }
    } catch (e) {
      log('Could not apply TDLib proxy: $e');
    }
  }

  Future<void> _sendTdlibParameters() async {
    final dbDir = Directory(tdlibDbDir);
    if (!await dbDir.exists()) {
      await dbDir.create(recursive: true);
    }
    await send(<String, dynamic>{
      '@type': 'setTdlibParameters',
      'use_test_dc': false,
      'database_directory': tdlibDbDir,
      'files_directory': p.join(tdlibDbDir, 'files'),
      'database_encryption_key': '',
      'use_file_database': true,
      'use_chat_info_database': true,
      'use_message_database': true,
      'use_secret_chats': false,
      'api_id': apiId,
      'api_hash': apiHash,
      'system_language_code': 'en',
      'device_model': 'OryvexDrive Windows',
      'system_version': Platform.operatingSystemVersion,
      'application_version': AppInfo.version,
    });
  }

  void _handleIncomingPayload(dynamic message) {
    if (_disposed || message is! String) return;
    Map<String, dynamic> data;
    try {
      final decoded = jsonDecode(message);
      if (decoded is! Map<String, dynamic>) return;
      data = decoded;
    } catch (_) {
      return;
    }

    final extra = data['@extra'] as String?;
    if (extra != null && _pending.containsKey(extra)) {
      final completer = _pending.remove(extra)!;
      if (data['@type'] == 'error') {
        completer.completeError(
          StateError(
            'TDLib error ${data['code']}: ${data['message'] ?? 'Unknown error'}',
          ),
        );
      } else {
        completer.complete(data);
      }
      return;
    }

    if (data['@type'] == 'updateAuthorizationState') {
      final state = data['authorization_state'] as Map<String, dynamic>?;
      if (state == null) return;
      final type = (state['@type'] as String?) ?? '';
      _authStateType = type;

      if (type == 'authorizationStateWaitOtherDeviceConfirmation') {
        final link = state['link'] as String?;
        if (link != null && link.isNotEmpty) {
          _currentQrLink = link;
          _onQrUpdated?.call(link);
        }
      } else if (type == 'authorizationStateReady') {
        _completeIfPending(_authReadyCompleter, true);
        _completeStepIfPending('ready');
      } else if (type == 'authorizationStateWaitPassword') {
        _completeStepIfPending('password');
      } else if (type == 'authorizationStateWaitCode') {
        _completeStepIfPending('code');
      } else if (type == 'authorizationStateClosed' ||
          type == 'authorizationStateWaitPhoneNumber') {
        _completeIfPending(_authReadyCompleter, false);
      }
    }
  }

  void _completeIfPending(Completer<bool>? c, bool value) {
    if (c != null && !c.isCompleted) c.complete(value);
  }

  void _completeStepIfPending(String step) {
    final c = _authStepCompleter;
    if (c != null && !c.isCompleted) c.complete(step);
  }

  /// Checks whether the persisted TDLib session is already authorized.
  Future<bool> isSessionValid({Duration timeout = const Duration(seconds: 20)}) async {
    if (_authStateType == 'authorizationStateReady') return true;
    final state = await send(<String, dynamic>{'@type': 'getAuthorizationState'});
    final type = state['@type'] as String?;
    if (type == 'authorizationStateReady') return true;
    if (type == 'authorizationStateWaitPhoneNumber' ||
        type == 'authorizationStateClosed') {
      return false;
    }
    _authReadyCompleter = Completer<bool>();
    return _authReadyCompleter!.future.timeout(timeout, onTimeout: () => false);
  }

  /// Initiates QR code login. Returns `'ready'` or `'password'`.
  Future<String> startQrLogin(void Function(String qrLink) onQrLink) async {
    _onQrUpdated = onQrLink;
    _authStepCompleter = Completer<String>();
    await send(<String, dynamic>{
      '@type': 'requestQrCodeAuthentication',
      'other_user_ids': <int>[],
    });
    if (_currentQrLink != null) {
      onQrLink(_currentQrLink!);
    }
    return _authStepCompleter!.future;
  }

  /// Sends a verification code to [phoneNumber] (international format `+...`).
  Future<void> sendPhoneCode(String phoneNumber) async {
    _authStepCompleter = Completer<String>();
    await send(<String, dynamic>{
      '@type': 'setAuthenticationPhoneNumber',
      'phone_number': phoneNumber,
    });
    await _authStepCompleter!.future.timeout(const Duration(seconds: 25));
  }

  /// Submits the login verification [code]. Returns `'ready'` or `'password'`.
  Future<String> submitAuthCode(String code) async {
    _authStepCompleter = Completer<String>();
    await send(<String, dynamic>{
      '@type': 'checkAuthenticationCode',
      'code': code.trim(),
    });
    return _authStepCompleter!.future.timeout(const Duration(seconds: 25));
  }

  /// Submits the Telegram 2FA cloud password.
  Future<void> submitCloudPassword(String password) async {
    _authStepCompleter = Completer<String>();
    await send(<String, dynamic>{
      '@type': 'checkAuthenticationPassword',
      'password': password,
    });
    final step =
        await _authStepCompleter!.future.timeout(const Duration(seconds: 25));
    if (step != 'ready') {
      throw StateError('Authentication did not complete after password.');
    }
  }

  /// Fetches the currently signed-in Telegram user profile.
  Future<TelegramUser> getMe() async {
    final res = await send(<String, dynamic>{'@type': 'getMe'});
    final first = (res['first_name'] as String?) ?? '';
    final last = (res['last_name'] as String?) ?? '';
    final fullName = '$first $last'.trim();
    final usernames = res['usernames'] as Map<String, dynamic>?;
    final activeUsernames = usernames?['active_usernames'] as List?;
    final username = (activeUsernames != null && activeUsernames.isNotEmpty)
        ? activeUsernames.first.toString()
        : '';
    return TelegramUser(
      id: (res['id'] as num?)?.toInt() ?? 0,
      name: fullName,
      phone: (res['phone_number'] as String?) ?? '',
      username: username,
    );
  }

  /// Finds or creates the private storage channel (`OryvexDrive`).
  Future<({int chatId, String title, bool created})> ensureStorageChannel(
    Map<String, dynamic>? savedChannel,
  ) async {
    final savedId = (savedChannel?['id'] as num?)?.toInt();
    if (savedId != null && savedId != 0) {
      try {
        final chat = await send(<String, dynamic>{
          '@type': 'getChat',
          'chat_id': savedId,
        });
        mainChannelChatId = savedId;
        mainChannelTitle =
            (chat['title'] as String?) ?? AppInfo.defaultChannelTitle;
        return (chatId: savedId, title: mainChannelTitle!, created: false);
      } catch (_) {
        // Channel no longer accessible; search existing channels or create a new one.
      }
    }

    final existingChannels = await listOwnedPrivateChannels();
    for (final ch in existingChannels) {
      if (ch.title == AppInfo.defaultChannelTitle || ch.title == 'Tele2Drive') {
        final cid = int.tryParse(ch.ref.id) ?? 0;
        if (cid != 0) {
          mainChannelChatId = cid;
          mainChannelTitle = ch.title;
          return (chatId: cid, title: ch.title, created: false);
        }
      }
    }

    final created = await createPrivateChannel(AppInfo.defaultChannelTitle);
    final cid = int.parse(created.id);
    mainChannelChatId = cid;
    mainChannelTitle = AppInfo.defaultChannelTitle;
    return (chatId: cid, title: AppInfo.defaultChannelTitle, created: true);
  }

  /// Creates a new private Telegram broadcast channel.
  Future<ChatRef> createPrivateChannel(String title) async {
    final res = await send(<String, dynamic>{
      '@type': 'createNewSupergroupChat',
      'title': title,
      'is_channel': true,
      'description': 'Private cloud storage managed by OryvexDrive.',
    });
    final chatId = (res['id'] as num).toInt();
    return ChatRef(type: 'channel', id: chatId.toString());
  }

  /// Renames an existing private channel.
  Future<void> renameChannel(ChatRef ref, String newTitle) async {
    await send(<String, dynamic>{
      '@type': 'setChatTitle',
      'chat_id': int.parse(ref.id),
      'title': newTitle,
    });
  }

  /// Checks whether a channel still exists and is reachable.
  Future<bool> channelExists(ChatRef ref) async {
    try {
      await send(<String, dynamic>{
        '@type': 'getChat',
        'chat_id': int.parse(ref.id),
      });
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Lists all chats (Saved Messages, groups, channels) available for sync.
  Future<List<SyncChatItem>> listChats({int limit = 200}) async {
    final res = await send(<String, dynamic>{
      '@type': 'getChats',
      'limit': limit,
    });
    final ids = (res['chat_ids'] as List?) ?? const <dynamic>[];
    final items = <SyncChatItem>[];
    final me = await getMe();

    for (final rawId in ids) {
      final cid = (rawId as num).toInt();
      if (cid == mainChannelChatId) continue;
      try {
        final chat = await send(<String, dynamic>{
          '@type': 'getChat',
          'chat_id': cid,
        });
        final title = (chat['title'] as String?) ?? 'Chat';
        final typeMap = chat['type'] as Map<String, dynamic>?;
        final typeName = typeMap?['@type'] as String? ?? '';

        if (cid == me.id) {
          final ref = ChatRef(type: 'self', id: cid.toString());
          items.add(
            SyncChatItem(
              key: ref.key,
              title: 'Saved Messages',
              kind: 'saved',
              ref: ref,
              isCreator: true,
              isPrivate: true,
            ),
          );
          continue;
        }

        if (typeName == 'chatTypeSupergroup') {
          final isChannel = typeMap?['is_channel'] == true;
          final sgId = (typeMap?['supergroup_id'] as num?)?.toInt();
          var isCreator = false;
          var isPrivate = true;
          if (sgId != null) {
            final sg = await send(<String, dynamic>{
              '@type': 'getSupergroup',
              'supergroup_id': sgId,
            });
            final status = sg['status'] as Map<String, dynamic>?;
            isCreator = status?['@type'] == 'chatMemberStatusCreator';
            final usernames = sg['usernames'] as Map<String, dynamic>?;
            final active = usernames?['active_usernames'] as List?;
            isPrivate = active == null || active.isEmpty;
          }
          final ref = ChatRef(type: 'channel', id: cid.toString());
          items.add(
            SyncChatItem(
              key: ref.key,
              title: title,
              kind: isChannel ? 'channel' : 'group',
              ref: ref,
              isCreator: isCreator,
              isPrivate: isPrivate,
            ),
          );
        } else if (typeName == 'chatTypeBasicGroup') {
          final ref = ChatRef(type: 'chat', id: cid.toString());
          items.add(
            SyncChatItem(
              key: ref.key,
              title: title,
              kind: 'group',
              ref: ref,
            ),
          );
        }
      } catch (_) {}
    }
    return items;
  }

  /// Lists private broadcast channels owned by the current user (excluding main storage channel).
  Future<List<SyncChatItem>> listOwnedPrivateChannels() async {
    final all = await listChats();
    return all
        .where((c) => c.kind == 'channel' && c.isCreator && c.isPrivate)
        .toList();
  }

  /// Forwards messages from [sourceChat] (null = main channel) to [destChat].
  Future<List<int>> forwardMessages(
    ChatRef? sourceChat,
    List<int> messageIds,
    ChatRef destChat,
  ) async {
    final fromChatId =
        sourceChat != null ? int.parse(sourceChat.id) : mainChannelChatId!;
    final toChatId = int.parse(destChat.id);
    final res = await send(<String, dynamic>{
      '@type': 'forwardMessages',
      'chat_id': toChatId,
      'from_chat_id': fromChatId,
      'message_ids': messageIds,
      'send_copy': true,
      'remove_caption': false,
    });
    final messages = (res['messages'] as List?) ?? const <dynamic>[];
    return messages
        .map((m) => (m is Map ? (m['id'] as num?)?.toInt() ?? 0 : 0))
        .toList();
  }

  /// Uploads and pins the JSON index backup to the main storage channel.
  Future<int> backupIndex(Map<String, dynamic> indexJson) async {
    if (mainChannelChatId == null) {
      throw StateError('Storage channel is not initialized.');
    }
    final backupPath = p.join(tempDir, indexFileName);
    final file = File(backupPath);
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(indexJson), flush: true);

    try {
      final res = await send(<String, dynamic>{
        '@type': 'sendMessage',
        'chat_id': mainChannelChatId,
        'input_message_content': <String, dynamic>{
          '@type': 'inputMessageDocument',
          'document': <String, dynamic>{
            '@type': 'inputFileLocal',
            'path': backupPath,
          },
          'caption': <String, dynamic>{
            '@type': 'formattedText',
            'text': 'OryvexDrive index backup (rev ${indexJson['rev'] ?? 0})',
          },
        },
      }, timeout: const Duration(minutes: 2));

      final msgId = (res['id'] as num).toInt();
      await send(<String, dynamic>{
        '@type': 'pinChatMessage',
        'chat_id': mainChannelChatId,
        'message_id': msgId,
        'disable_notification': true,
      }).catchError((_) => <String, dynamic>{});

      return msgId;
    } finally {
      if (await file.exists()) {
        await file.delete().catchError((_) => file);
      }
    }
  }

  /// Finds and downloads the latest pinned index JSON backup from the main storage channel.
  Future<({int msgId, Map<String, dynamic> data, bool unchanged})?>
      findLatestIndex(int? lastKnownMsgId) async {
    if (mainChannelChatId == null) return null;
    final res = await send(<String, dynamic>{
      '@type': 'getChatPinnedMessage',
      'chat_id': mainChannelChatId,
    }).catchError((_) => <String, dynamic>{});

    final msgId = (res['id'] as num?)?.toInt();
    if (msgId == null || msgId == 0) return null;
    if (lastKnownMsgId != null && msgId == lastKnownMsgId) {
      return (msgId: msgId, data: <String, dynamic>{}, unchanged: true);
    }

    final content = res['content'] as Map<String, dynamic>?;
    final doc = content?['document'] as Map<String, dynamic>?;
    final fileObj = doc?['document'] as Map<String, dynamic>?;
    final fileId = (fileObj?['id'] as num?)?.toInt();
    if (fileId == null) return null;

    final downloaded = await send(<String, dynamic>{
      '@type': 'downloadFile',
      'file_id': fileId,
      'priority': 32,
      'synchronous': true,
    }, timeout: const Duration(minutes: 2));

    final localPath = (downloaded['local'] as Map?)?['path'] as String?;
    if (localPath == null || !File(localPath).existsSync()) return null;

    final parsed = jsonDecode(await File(localPath).readAsString());
    if (parsed is! Map<String, dynamic>) return null;
    return (msgId: msgId, data: parsed, unchanged: false);
  }

  @override
  StreamingUploadHandle startUpload({
    required String fileName,
    int? expectedSize,
    ChatRef? targetChat,
    Uint8List? encryptionKey,
    void Function(int bytesSent)? onProgress,
  }) {
    final safeTemp = p.join(
      tempDir,
      'upload_${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    final cipher = encryptionKey != null
        ? EncryptionService.createStreamCipher(encryptionKey)
        : null;

    return StreamingUploadHandle(
      tempFilePath: safeTemp,
      displayName: fileName,
      targetChat: targetChat,
      cipher: cipher,
      onProgress: onProgress,
      uploader: _uploadDocumentFile,
    );
  }

  Future<UploadPartResult> _uploadDocumentFile(
    String filePath,
    String displayName,
    String caption,
    ChatRef? targetChat,
    String? encryptionIv,
    int totalBytes,
    void Function(int bytesSent)? onProgress,
  ) async {
    final chatId =
        targetChat != null ? int.parse(targetChat.id) : mainChannelChatId;
    if (chatId == null) {
      throw StateError('Storage channel is not ready.');
    }

    final res = await send(<String, dynamic>{
      '@type': 'sendMessage',
      'chat_id': chatId,
      'input_message_content': <String, dynamic>{
        '@type': 'inputMessageDocument',
        'document': <String, dynamic>{
          '@type': 'inputFileLocal',
          'path': filePath,
        },
        'caption': <String, dynamic>{
          '@type': 'formattedText',
          'text': caption,
        },
      },
    }, timeout: const Duration(hours: 2));

    final msgId = (res['id'] as num).toInt();
    onProgress?.call(totalBytes);
    return UploadPartResult(
      msgId: msgId,
      size: totalBytes,
      encryptionIv: encryptionIv,
    );
  }

  @override
  Stream<Uint8List> readRange(FilePart part, int start, int end) async* {
    if (start > end) return;
    final chatId =
        part.chat != null ? int.parse(part.chat!.id) : mainChannelChatId;
    if (chatId == null) {
      throw StateError('Storage channel is not ready.');
    }

    final cacheKey = part.tag;
    var cursor = start;

    // Serve cached 1 MiB preview blocks when available.
    if (previewCache != null && start < readChunkSize) {
      final cached = await previewCache!.read(cacheKey, 0);
      if (cached != null && cached.isNotEmpty) {
        final sliceEnd = (end + 1) < cached.length ? (end + 1) : cached.length;
        if (sliceEnd > cursor) {
          var slice = cached.sublist(cursor, sliceEnd);
          if (part.isEncrypted && masterEncryptionKey != null) {
            slice = EncryptionService.applyCtr(
              masterEncryptionKey!,
              part.encryptionIv!,
              cursor,
              slice,
            );
          }
          yield slice;
          cursor = sliceEnd;
          if (cursor > end) return;
        }
      }
    }

    final msg = await send(<String, dynamic>{
      '@type': 'getMessage',
      'chat_id': chatId,
      'message_id': part.msgId,
    });

    final fileId = _extractFileId(msg);
    if (fileId == null) {
      throw StateError('Message ${part.msgId} does not contain a downloadable file.');
    }

    while (cursor <= end) {
      final remaining = end - cursor + 1;
      final chunkLen = remaining < readChunkSize ? remaining : readChunkSize;
      final dl = await send(<String, dynamic>{
        '@type': 'downloadFile',
        'file_id': fileId,
        'priority': 16,
        'offset': cursor,
        'limit': chunkLen,
        'synchronous': true,
      }, timeout: const Duration(minutes: 5));

      final localPath = (dl['local'] as Map?)?['path'] as String?;
      if (localPath == null || !File(localPath).existsSync()) {
        throw StateError('TDLib did not materialize downloaded file chunk.');
      }

      final raf = await File(localPath).open();
      try {
        await raf.setPosition(cursor);
        var bytes = await raf.read(chunkLen);
        if (bytes.isEmpty) break;

        if (previewCache != null && cursor == 0 && bytes.length <= readChunkSize) {
          unawaited(previewCache!.write(cacheKey, 0, bytes));
        }

        if (part.isEncrypted && masterEncryptionKey != null) {
          bytes = EncryptionService.applyCtr(
            masterEncryptionKey!,
            part.encryptionIv!,
            cursor,
            bytes,
          );
        }

        yield bytes;
        cursor += bytes.length;
      } finally {
        await raf.close();
      }
    }
  }

  int? _extractFileId(Map<String, dynamic> msg) {
    final content = msg['content'] as Map<String, dynamic>?;
    if (content == null) return null;
    final type = content['@type'] as String?;
    switch (type) {
      case 'messageDocument':
        return ((content['document'] as Map?)?['document'] as Map?)?['id'] as int?;
      case 'messageVideo':
        return ((content['video'] as Map?)?['video'] as Map?)?['id'] as int?;
      case 'messageAudio':
        return ((content['audio'] as Map?)?['audio'] as Map?)?['id'] as int?;
      case 'messagePhoto':
        final sizes = ((content['photo'] as Map?)?['sizes'] as List?) ?? const [];
        if (sizes.isEmpty) return null;
        final largest = sizes.last as Map?;
        return (largest?['photo'] as Map?)?['id'] as int?;
      default:
        return null;
    }
  }

  @override
  Future<void> deleteMessages(List<int> messageIds, [ChatRef? chat]) async {
    if (messageIds.isEmpty) return;
    final chatId = chat != null ? int.parse(chat.id) : mainChannelChatId;
    if (chatId == null) return;
    await send(<String, dynamic>{
      '@type': 'deleteMessages',
      'chat_id': chatId,
      'message_ids': messageIds,
      'revoke': true,
    });
  }

  @override
  Stream<ScannedMediaItem> scanChatMedia(ChatRef chat, int minMessageId) async* {
    final chatId = int.parse(chat.id);
    var fromMessageId = 0;

    while (true) {
      final res = await send(<String, dynamic>{
        '@type': 'getChatHistory',
        'chat_id': chatId,
        'from_message_id': fromMessageId,
        'offset': 0,
        'limit': 100,
        'only_local': false,
      });
      final messages = (res['messages'] as List?) ?? const <dynamic>[];
      if (messages.isEmpty) break;

      var reachedKnown = false;
      for (final raw in messages) {
        if (raw is! Map<String, dynamic>) continue;
        final msgId = (raw['id'] as num?)?.toInt() ?? 0;
        fromMessageId = msgId;
        if (msgId <= minMessageId) {
          reachedKnown = true;
          break;
        }
        final item = _parseMediaMessage(raw);
        if (item != null) yield item;
      }
      if (reachedKnown) break;
    }
  }

  ScannedMediaItem? _parseMediaMessage(Map<String, dynamic> msg) {
    final content = msg['content'] as Map<String, dynamic>?;
    if (content == null) return null;
    final type = content['@type'] as String? ?? '';
    final msgId = (msg['id'] as num?)?.toInt() ?? 0;
    final date = (msg['date'] as num?)?.toInt() ?? 0;

    // Exclude stickers, animations/GIFs, voice notes, and round video notes.
    if (type == 'messageSticker' ||
        type == 'messageAnimation' ||
        type == 'messageVoiceNote' ||
        type == 'messageVideoNote') {
      return null;
    }

    String fileName = '';
    String mimeType = '';
    int size = 0;
    final caption = ((content['caption'] as Map?)?['text'] as String?) ?? '';

    if (type == 'messageDocument') {
      final doc = content['document'] as Map<String, dynamic>?;
      fileName = (doc?['file_name'] as String?) ?? 'file_$msgId';
      mimeType = (doc?['mime_type'] as String?) ?? '';
      size = ((doc?['document'] as Map?)?['size'] as num?)?.toInt() ?? 0;
    } else if (type == 'messageVideo') {
      final vid = content['video'] as Map<String, dynamic>?;
      fileName = (vid?['file_name'] as String?) ?? 'video_$msgId.mp4';
      mimeType = (vid?['mime_type'] as String?) ?? 'video/mp4';
      size = ((vid?['video'] as Map?)?['size'] as num?)?.toInt() ?? 0;
    } else if (type == 'messageAudio') {
      final aud = content['audio'] as Map<String, dynamic>?;
      fileName = (aud?['file_name'] as String?) ?? 'audio_$msgId.mp3';
      mimeType = (aud?['mime_type'] as String?) ?? 'audio/mpeg';
      size = ((aud?['audio'] as Map?)?['size'] as num?)?.toInt() ?? 0;
    } else if (type == 'messagePhoto') {
      final sizes = ((content['photo'] as Map?)?['sizes'] as List?) ?? const [];
      if (sizes.isEmpty) return null;
      final largest = sizes.last as Map<String, dynamic>;
      fileName = 'photo_$msgId.jpg';
      mimeType = 'image/jpeg';
      size = ((largest['photo'] as Map?)?['size'] as num?)?.toInt() ?? 0;
    } else {
      return null;
    }

    if (size <= 0) return null;
    return ScannedMediaItem(
      messageId: msgId,
      dateSeconds: date,
      fileName: fileName,
      mimeType: mimeType,
      size: size,
      caption: caption,
    );
  }

  @override
  Future<List<bool>> messagesExist(ChatRef? chat, List<int> messageIds) async {
    final chatId = chat != null ? int.parse(chat.id) : mainChannelChatId;
    if (chatId == null) return List<bool>.filled(messageIds.length, true);
    final res = await send(<String, dynamic>{
      '@type': 'getMessages',
      'chat_id': chatId,
      'message_ids': messageIds,
    });
    final list = (res['messages'] as List?) ?? const <dynamic>[];
    return List<bool>.generate(
      messageIds.length,
      (i) => i < list.length && list[i] != null,
    );
  }

  /// Logs out of Telegram and invalidates the current TDLib session.
  Future<void> logOut() async {
    if (!_connected) return;
    await send(<String, dynamic>{'@type': 'logOut'}).catchError((_) => <String, dynamic>{});
  }

  /// Cleanly shuts down the TDLib client and receiver isolate.
  Future<void> disconnect() async {
    _disposed = true;
    _connected = false;
    await _receiveSub?.cancel();
    _receiveSub = null;
    _receivePort?.close();
    _receivePort = null;
    _receiverIsolate?.kill(priority: Isolate.immediate);
    _receiverIsolate = null;
    for (final c in _pending.values) {
      if (!c.isCompleted) {
        c.completeError(StateError('TDLib client disconnected.'));
      }
    }
    _pending.clear();
  }
}

class _ReceiverConfig {
  final String dllPath;
  final SendPort sendPort;

  const _ReceiverConfig({required this.dllPath, required this.sendPort});
}

void _tdReceiveLoop(_ReceiverConfig config) {
  final lib = DynamicLibrary.open(config.dllPath);
  final tdReceive =
      lib.lookupFunction<_TdReceiveNative, _TdReceiveDart>('td_receive');

  while (true) {
    final ptr = tdReceive(0.5);
    if (ptr != nullptr) {
      final raw = ptr.toDartString();
      if (raw.isNotEmpty) {
        config.sendPort.send(raw);
      }
    }
  }
}
