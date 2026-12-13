import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:launch_at_startup/launch_at_startup.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/app_info.dart';
import '../core/config_store.dart';
import '../core/logger.dart';
import '../models/app_state.dart';
import '../models/drive_node.dart';
import '../models/proxy_config.dart';
import '../models/sync_config.dart';
import '../models/transfer_item.dart';
import 'api_key_service.dart';
import 'bot_telegram_service.dart';
import 'channel_folders_service.dart';
import 'chat_sync_service.dart';
import 'encryption_service.dart';
import 'index_store_service.dart';
import 'mount_service.dart';
import 'preview_cache_service.dart';
import 'proxy_service.dart';
import 'telegram_service.dart';
import 'thumbnail_preloader.dart';
import 'update_checker_service.dart';
import 'webdav_server.dart';

/// Central application controller orchestrating Telegram, IndexStore, WebDAV, Mount,
/// Sync, Encryption, Preview Cache, Thumbnails, Launch at Startup, and Updates.
class EngineController extends ChangeNotifier {
  late final String dataDir;
  late final AppLogger logger;
  late final ConfigStore config;
  late final ApiKeyService apiKeyService;
  late final IndexStoreService index;
  late final MountService mounter;
  late final ChannelFoldersService channelFolders;
  late final ThumbnailPreloader thumbnails;
  late final UpdateCheckerService updateChecker;
  final ProxyService proxyService = ProxyService();

  TelegramService? _tg;
  TelegramBotService? _botTg;
  WebDavServer? _webdav;

  DriveStorageBackend? get _activeStorage => _botTg ?? _tg;

  Uint8List? get _activeEncryptionKey =>
      _botTg != null ? _botTg!.masterEncryptionKey : _tg?.masterEncryptionKey;

  void _setActiveEncryptionKey(Uint8List? key) {
    _tg?.masterEncryptionKey = key;
    _botTg?.masterEncryptionKey = key;
  }
  PreviewCacheService? _previewCache;
  String _bearerToken = '';

  AuthStatus _status = AuthStatus.disconnected;
  bool _offlineRetrying = false;
  TelegramUser? _user;
  String? _qrLink;
  List<String> _freeLetters = <String>['T', 'U', 'V', 'W', 'X', 'Y', 'Z'];
  UpdateBannerInfo? _availableUpdate;
  final Map<String, TransferItem> _directTransfers = <String, TransferItem>{};
  final Map<String, TransferControl> _directControls = <String, TransferControl>{};
  final Random _uploadRandom = Random.secure();
  int _directTransferSeq = 0;
  ProxySettings _proxySettings = const ProxySettings();
  final Map<String, ProxyCheckStatus> _proxyStatuses =
      <String, ProxyCheckStatus>{};
  ProxyEntry? _detectedSystemProxy;
  ProxyEntry? _activeProxy;

  bool _syncRunning = false;
  SyncProgress? _syncProgress;
  int? _lastAutoSyncMs;
  int? _timersStartedAtMs;
  int? _lastReconcileMs;
  bool _stopping = false;
  bool _backingUp = false;

  Timer? _backupTimer;
  Timer? _pollRemoteTimer;
  Timer? _autoSyncTimer;
  Timer? _foldersTimer;
  Timer? _emitDebounce;
  Future<void> _serialQueue = Future<void>.value();

  AppState _state = const AppState();
  AppState get state => _state;

  Future<void> initialize() async {
    final supportDir = await getApplicationSupportDirectory();
    dataDir = p.join(supportDir.path, 'OryvexDriveData');
    await Directory(dataDir).create(recursive: true);

    logger = AppLogger(dataDir: dataDir);
    config = ConfigStore(filePath: p.join(dataDir, 'config.json'))..load();
    apiKeyService = ApiKeyService(config);
    _proxySettings = config.proxySettings;
    index = IndexStoreService(p.join(dataDir, 'index.json'));
    updateChecker = UpdateCheckerService();

    mounter = MountService(
      rclonePath: MountService.locateRclonePath(),
      cacheDir: p.join(_effectiveCacheRoot(), 'cache'),
      log: logger.info,
    );
    mounter.onUnexpectedExit = (_) {
      thumbnails.stop();
      logger.warn('The virtual drive was unmounted unexpectedly.');
      if (_status == AuthStatus.mounted) {
        _status = AuthStatus.connected;
      }
      _scheduleEmit();
    };

    channelFolders = ChannelFoldersService(
      index: index,
      getTelegram: () => _tg,
      deleteOrphans: deleteOrphanParts,
      log: logger.info,
    );

    thumbnails = ThumbnailPreloader(
      dataDir: dataDir,
      index: index,
      getMountedLetter: () =>
          mounter.activeMode == 'rclone' ? mounter.activeLetter : null,
      log: logger.info,
      onChange: _scheduleEmit,
    );

    index.onChange = () {
      _scheduleBackup();
      _scheduleEmit();
    };

    if (Platform.isWindows) {
      launchAtStartup.setup(
        appName: AppInfo.appName,
        appPath: Platform.resolvedExecutable,
      );
    }

    try {
      _detectedSystemProxy = await ProxyService.detectSystemProxy()
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
    } catch (_) {
      _detectedSystemProxy = null;
    }
    _activeProxy = _proxySettings.mode == ProxyMode.disabled
        ? null
        : (_proxySettings.mode == ProxyMode.system
            ? _detectedSystemProxy
            : _proxySettings.activeCustomProxy);

    await refreshDriveLetters();
    _emitNow();

    unawaited(checkForUpdates(force: false));

    final canResumeBot = config.authMode == 'bot' &&
        config.botToken.isNotEmpty &&
        config.botChannelId.isNotEmpty &&
        config.session == 'bot_active';
    final canResumeTdlib = config.authMode == 'tdlib' &&
        apiKeyService.hasCredentials &&
        config.session.isNotEmpty;
    if (canResumeBot || canResumeTdlib) {
      unawaited(resumeSavedSession());
    }
  }

  String _effectiveCacheRoot() =>
      config.cacheDir.isNotEmpty ? config.cacheDir : dataDir;

  void _scheduleEmit() {
    _emitDebounce?.cancel();
    _emitDebounce = Timer(const Duration(milliseconds: 100), _emitNow);
  }

  void _emitNow() {
    _emitDebounce?.cancel();
    final creds = apiKeyService.getCredentials();
    final mounted = mounter.activeLetter != null
        ? MountInfo(
            letter: mounter.activeLetter!,
            mode: mounter.activeMode ?? 'rclone',
          )
        : null;

    _state = AppState(
      status: _status,
      offlineRetrying: _offlineRetrying,
      authMode: _botTg != null
          ? 'bot'
          : (_tg != null ? 'tdlib' : config.authMode),
      user: _user,
      hasApiKey: creds != null,
      apiId: creds?.apiId,
      hasBotCredentials:
          config.botToken.isNotEmpty && config.botChannelId.isNotEmpty,
      botChannelId:
          config.botChannelId.isNotEmpty ? config.botChannelId : null,
      botApiBaseUrl:
          config.botApiBaseUrl.isNotEmpty ? config.botApiBaseUrl : null,
      qrLink: _qrLink,
      channelTitle: (config.channel?['title'] as String?) ??
          AppInfo.defaultChannelTitle,
      mounted: mounted,
      selectedLetter: config.driveLetter,
      freeLetters: _freeLetters,
      winfspInstalled: MountService.isWinFspInstalled(),
      rcloneAvailable: mounter.hasRclone,
      tdlibAvailable: TelegramService.isTdlibPresent(),
      autoMount: config.autoMount,
      autoStart: config.autoStart,
      uploadMode: config.uploadMode,
      cacheSizeGb: config.cacheSizeGb,
      previewCacheMb: config.previewCacheMb,
      cacheDir: _effectiveCacheRoot(),
      dataDir: dataDir,
      stats: index.stats(),
      activeTransfers: _visibleTransfers(),
      encryption: _encryptionStatus(),
      sync: _buildSyncSnapshot(),
      previewCache: _previewCache?.info(),
      thumbnails: thumbnails.info(enabled: config.preloadThumbnails),
      availableUpdate: _availableUpdate,
      proxySettings: _proxySettings,
      proxyStatuses: Map<String, ProxyCheckStatus>.unmodifiable(_proxyStatuses),
      detectedSystemProxy: _detectedSystemProxy,
      activeProxy: _activeProxy,
      logs: logger.lines,
    );
    notifyListeners();
  }

  List<TransferItem> _visibleTransfers() {
    final list = <TransferItem>[..._directTransfers.values];
    final server = _webdav;
    if (server != null) {
      final currentThumbFile = thumbnails.currentPath != null
          ? p.posix.basename(thumbnails.currentPath!)
          : null;
      list.addAll(
        server.activeTransfers.values.where(
          (t) =>
              t.type != 'downloading' ||
              (t.name != currentThumbFile && t.done >= 8 * 1024 * 1024),
        ),
      );
    }
    return list;
  }

  EncryptionStatus _encryptionStatus() {
    final vault = _currentVault();
    final hasKey = _activeEncryptionKey != null;
    return EncryptionStatus(
      enabledForNewUploads: config.encryptUploads && hasKey,
      vaultExists: vault != null,
      unlocked: hasKey,
      needsPassword: vault != null && !hasKey,
    );
  }

  EncryptionVault? _currentVault() {
    final raw = index.meta['vault'] ?? index.meta['cifra'];
    if (raw is Map<String, dynamic>) {
      return EncryptionVault.fromJson(raw);
    }
    return null;
  }

  Future<void> refreshDriveLetters() async {
    _freeLetters =
        await MountService.listFreeLetters(exclude: mounter.activeLetter);
    _scheduleEmit();
  }

  // -------------------- Proxy Settings (SOCKS5 / SOCKS4 / HTTP) --------------------

  Future<void> refreshSystemProxy() async {
    _detectedSystemProxy = await ProxyService.detectSystemProxy();
    if (_proxySettings.mode == ProxyMode.system) {
      _activeProxy = _detectedSystemProxy;
    }
    _emitNow();
  }

  Future<ProxyEntry?> _resolveEffectiveProxy() async {
    switch (_proxySettings.mode) {
      case ProxyMode.disabled:
        return null;
      case ProxyMode.system:
        _detectedSystemProxy = await ProxyService.detectSystemProxy();
        return _detectedSystemProxy;
      case ProxyMode.custom:
        final primary = _proxySettings.activeCustomProxy;
        if (primary == null) return null;
        if (!_proxySettings.autoSwitch || _proxySettings.proxies.length <= 1) {
          return primary;
        }
        final primaryCheck = await ProxyService.checkProxy(primary);
        _proxyStatuses[primary.id] = primaryCheck;
        if (primaryCheck.state == ProxyCheckState.online) {
          return primary;
        }
        for (final candidate in _proxySettings.proxies) {
          if (candidate.id == primary.id) continue;
          final res = await ProxyService.checkProxy(candidate);
          _proxyStatuses[candidate.id] = res;
          if (res.state == ProxyCheckState.online) {
            _proxySettings = _proxySettings.copyWith(selectedProxyId: candidate.id);
            config.setProxySettings(_proxySettings);
            logger.info(
              'Auto-switched proxy to ${candidate.typeLabel} ${candidate.endpoint} (${res.pingMs} ms).',
            );
            return candidate;
          }
        }
        return primary;
    }
  }

  Future<void> _applyActiveProxyToTdlib() async {
    final tg = _tg;
    if (tg == null) return;
    final proxy = _activeProxy;
    int? bridgePort;
    if (proxy != null && proxy.type == ProxyType.socks4) {
      bridgePort = await proxyService.ensureSocksBridge(proxy);
    }
    await tg.applyProxy(proxy, localHttpBridgePort: bridgePort);
  }

  Future<void> _applyProxyLive() async {
    _activeProxy = await _resolveEffectiveProxy();
    if (_botTg != null) {
      await _botTg!.applyProxy(_activeProxy);
    }
    if (_tg != null) {
      await _applyActiveProxyToTdlib();
    }
    if (_activeProxy != null) {
      logger.info(
        'Proxy active: ${_activeProxy!.typeLabel} ${_activeProxy!.endpoint} (${_proxySettings.mode.name}).',
      );
    } else {
      logger.info('Proxy disabled (direct connection).');
    }
    _emitNow();
  }

  Future<void> setProxyMode(ProxyMode mode) async {
    _proxySettings = _proxySettings.copyWith(mode: mode);
    config.setProxySettings(_proxySettings);
    await _applyProxyLive();
  }

  Future<void> setProxyAutoSwitch(bool enabled) async {
    _proxySettings = _proxySettings.copyWith(autoSwitch: enabled);
    config.setProxySettings(_proxySettings);
    _emitNow();
  }

  Future<void> selectCustomProxy(String id) async {
    _proxySettings = _proxySettings.copyWith(
      mode: ProxyMode.custom,
      selectedProxyId: id,
    );
    config.setProxySettings(_proxySettings);
    await _applyProxyLive();
  }

  Future<void> saveCustomProxy(ProxyEntry entry) async {
    final list = List<ProxyEntry>.from(_proxySettings.proxies);
    final idx = list.indexWhere((p) => p.id == entry.id);
    if (idx >= 0) {
      list[idx] = entry;
    } else {
      list.add(entry);
    }
    _proxySettings = _proxySettings.copyWith(
      mode: ProxyMode.custom,
      selectedProxyId: entry.id,
      proxies: list,
    );
    config.setProxySettings(_proxySettings);
    await _applyProxyLive();
    unawaited(checkSingleProxy(entry));
  }

  Future<void> deleteCustomProxy(String id) async {
    final list =
        _proxySettings.proxies.where((p) => p.id != id).toList();
    _proxyStatuses.remove(id);
    final nextSelected = list.isNotEmpty
        ? (list.any((p) => p.id == _proxySettings.selectedProxyId)
            ? _proxySettings.selectedProxyId
            : list.first.id)
        : null;
    _proxySettings = _proxySettings.copyWith(
      proxies: list,
      selectedProxyId: nextSelected,
      clearSelected: nextSelected == null,
      mode: list.isEmpty && _proxySettings.mode == ProxyMode.custom
          ? ProxyMode.disabled
          : _proxySettings.mode,
    );
    config.setProxySettings(_proxySettings);
    await _applyProxyLive();
  }

  Future<void> checkSingleProxy(ProxyEntry entry) async {
    _proxyStatuses[entry.id] =
        const ProxyCheckStatus(state: ProxyCheckState.checking);
    _emitNow();
    final res = await ProxyService.checkProxy(entry);
    _proxyStatuses[entry.id] = res;
    _emitNow();
  }

  Future<void> checkAllProxies() async {
    final list = List<ProxyEntry>.from(_proxySettings.proxies);
    if (list.isEmpty) return;
    for (final p in list) {
      _proxyStatuses[p.id] =
          const ProxyCheckStatus(state: ProxyCheckState.checking);
    }
    _emitNow();
    await Future.wait<void>(
      list.map((p) async {
        final res = await ProxyService.checkProxy(p);
        _proxyStatuses[p.id] = res;
        _scheduleEmit();
      }),
    );
    _emitNow();
  }

  // -------------------- API Key Setup --------------------

  Future<void> saveApiKey(String apiId, String apiHash) async {
    final changed = apiKeyService.saveCredentials(apiId, apiHash);
    logger.info('Telegram API key saved (api_id: ${apiId.trim()}).');
    if (changed && config.session.isNotEmpty) {
      await signOut();
    } else {
      _emitNow();
    }
  }

  Future<void> clearApiKey() async {
    apiKeyService.clearCredentials();
    logger.info('Telegram API key cleared.');
    if (config.session.isNotEmpty) {
      await signOut();
    } else {
      _emitNow();
    }
  }

  // -------------------- Authentication & Session --------------------

  Future<void> _createTelegramClient() async {
    await _botTg?.disconnect();
    _botTg = null;
    await _tg?.disconnect();
    final creds = apiKeyService.getCredentials();
    if (creds == null) {
      throw StateError('Configure your Telegram api_id and api_hash first.');
    }

    final limitMb = config.previewCacheMb;
    _previewCache = limitMb > 0
        ? PreviewCacheService(
            dirPath: p.join(_effectiveCacheRoot(), 'previews'),
            limitBytes: limitMb * 1024 * 1024,
          )
        : null;

    _tg = TelegramService(
      apiId: creds.numericApiId,
      apiHash: creds.apiHash,
      tdlibDbDir: p.join(dataDir, 'tdlib_db'),
      tempDir: p.join(_effectiveCacheRoot(), 'tmp'),
      previewCache: _previewCache,
      log: logger.info,
    );
    _loadSavedEncryptionKey();
  }

  void _loadSavedEncryptionKey() {
    if (_activeStorage == null) return;
    _setActiveEncryptionKey(null);
    final b64 = config.encryptionKey;
    if (b64.isEmpty) return;
    try {
      final keyBytes = Uint8List.fromList(base64Decode(b64));
      final vault = _currentVault();
      if (keyBytes.length == 32 &&
          (vault == null ||
              vault.keyId.isEmpty ||
              vault.keyId == EncryptionService.keyFingerprint(keyBytes))) {
        _setActiveEncryptionKey(keyBytes);
      }
    } catch (_) {}
  }

  /// Way 2: Connects using a `@BotFather` token and private channel ID (zero `api_id` needed).
  Future<void> signInWithBot({
    required String botToken,
    required String channelId,
    String apiBaseUrl = '',
  }) async {
    final cleanToken = TelegramBotService.normalizeToken(botToken);
    final cleanChannel = TelegramBotService.normalizeChannelId(channelId);
    final cleanBaseUrl = TelegramBotService.normalizeApiBaseUrl(apiBaseUrl);

    cancelQrLogin();
    await _tg?.disconnect();
    _tg = null;
    await _botTg?.disconnect();
    _botTg = null;

    final limitMb = config.previewCacheMb;
    _previewCache = limitMb > 0
        ? PreviewCacheService(
            dirPath: p.join(_effectiveCacheRoot(), 'previews'),
            limitBytes: limitMb * 1024 * 1024,
          )
        : null;

    final bot = TelegramBotService(
      botToken: cleanToken,
      channelId: cleanChannel,
      apiBaseUrl: cleanBaseUrl,
      tempDir: p.join(_effectiveCacheRoot(), 'tmp'),
      previewCache: _previewCache,
      proxyService: proxyService,
      log: logger.info,
    );

    try {
      final proxy = await _resolveEffectiveProxy();
      _activeProxy = proxy;
      await bot.applyProxy(proxy);
      if (proxy != null) {
        logger.info('Bot Mode routing via ${proxy.typeLabel} ${proxy.endpoint}.');
      }
      final conn = await bot.validateAndConnect();
      _botTg = bot;
      _user = conn.user;
      _offlineRetrying = false;

      config.data['authMode'] = 'bot';
      config.data['botToken'] = cleanToken;
      config.data['botChannelId'] = cleanChannel;
      config.data['botApiBaseUrl'] =
          cleanBaseUrl == TelegramBotService.defaultApiBaseUrl
              ? ''
              : cleanBaseUrl;
      config.data['session'] = 'bot_active';
      config.data['channel'] = <String, dynamic>{
        'id': conn.chatId,
        'title': conn.title,
      };
      config.save();

      logger.info(
        'Connected in Bot Mode as ${_user!.displayName} -> channel "${conn.title}" (${conn.chatId}).',
      );
      await _loadOrRestoreIndex(freshChannel: false);
      _loadSavedEncryptionKey();

      if (_currentVault() != null && _activeEncryptionKey == null) {
        logger.warn(
          'Encrypted files exist in this channel. Unlock the vault in Options > Encryption.',
        );
      }

      _status = AuthStatus.connected;
      await _startWebDavServer();
      _startBackgroundTimers();
      _emitNow();

      if (config.autoMount) {
        unawaited(mountDrive().catchError((Object e) {
          logger.error('Auto-mount failed: $e');
        }));
      }
    } catch (_) {
      await bot.disconnect();
      rethrow;
    }
  }

  Future<void> resumeSavedSession() async {
    final isBot = config.authMode == 'bot';
    if (isBot) {
      if (config.botToken.isEmpty ||
          config.botChannelId.isEmpty ||
          config.session != 'bot_active') {
        _status = AuthStatus.disconnected;
        _emitNow();
        return;
      }
    } else if (!apiKeyService.hasCredentials || config.session.isEmpty) {
      _status = AuthStatus.disconnected;
      _emitNow();
      return;
    }

    _status = AuthStatus.reconnecting;
    _offlineRetrying = false;
    logger.info(
      isBot
          ? 'Reconnecting in Bot Mode...'
          : 'Reconnecting with saved Telegram session...',
    );
    _emitNow();

    var attempt = 0;
    while (_status == AuthStatus.reconnecting) {
      try {
        if (isBot) {
          await signInWithBot(
            botToken: config.botToken,
            channelId: config.botChannelId,
            apiBaseUrl: config.botApiBaseUrl,
          );
          return;
        }
        await _createTelegramClient();
        await _tg!.connect();
        await _applyActiveProxyToTdlib();
        final valid = await _tg!.isSessionValid();
        if (!valid) {
          logger.warn('Telegram ended this session. Please sign in again.');
          config.data['session'] = '';
          config.save();
          _status = AuthStatus.disconnected;
          _offlineRetrying = false;
          _emitNow();
          return;
        }
        if (_status != AuthStatus.reconnecting) return;
        await _completeSignIn();
        return;
      } catch (e) {
        if (_status != AuthStatus.reconnecting) return;
        attempt++;
        final delaySec = (5 * attempt).clamp(5, 30);
        _offlineRetrying = true;
        logger.warn(
          'Unable to reach Telegram ($e). Retrying in ${delaySec}s...',
        );
        _emitNow();
        await Future<void>.delayed(Duration(seconds: delaySec));
      }
    }
  }

  void cancelReconnect() {
    if (_status != AuthStatus.reconnecting) return;
    _status = AuthStatus.disconnected;
    _offlineRetrying = false;
    unawaited(_tg?.disconnect());
    unawaited(_botTg?.disconnect());
    _emitNow();
  }

  Future<void> startQrLogin() async {
    if (_status == AuthStatus.reconnecting || _status == AuthStatus.awaitingQr) {
      return;
    }
    _qrLink = null;
    _status = AuthStatus.awaitingQr;
    _emitNow();

    try {
      await _createTelegramClient();
      await _tg!.connect();
      await _applyActiveProxyToTdlib();
      final step = await _tg!.startQrLogin((link) {
        _qrLink = link;
        _emitNow();
      });
      _qrLink = null;
      if (step == 'password') {
        _status = AuthStatus.awaitingPassword;
        _emitNow();
        return;
      }
      await _completeSignIn();
    } catch (e) {
      _qrLink = null;
      if (_status == AuthStatus.awaitingQr) {
        _status = AuthStatus.disconnected;
      }
      logger.error('QR login failed: $e');
      _emitNow();
      rethrow;
    }
  }

  void cancelQrLogin() {
    if (_status == AuthStatus.awaitingQr) {
      _status = AuthStatus.disconnected;
      _qrLink = null;
      unawaited(_tg?.disconnect());
      _emitNow();
    }
  }

  static String normalizePhoneNumber(String raw) {
    final trimmed = raw.trim();
    var digits = trimmed.replaceAll(RegExp(r'[^0-9]'), '');
    if (trimmed.startsWith('00') && digits.length >= 2) {
      digits = digits.substring(2);
    }
    if (digits.length < 8) {
      throw ArgumentError(
        'Incomplete phone number. Include the country code, e.g. +1 555 000 0000.',
      );
    }
    return '+$digits';
  }

  Future<void> sendPhoneCode(String rawPhone) async {
    final phone = normalizePhoneNumber(rawPhone);
    cancelQrLogin();
    await _createTelegramClient();
    await _tg!.connect();
    await _applyActiveProxyToTdlib();
    await _tg!.sendPhoneCode(phone);
    _status = AuthStatus.awaitingCode;
    logger.info('Verification code sent to $phone.');
    _emitNow();
  }

  Future<void> submitVerificationCode(String code) async {
    final step = await _tg!.submitAuthCode(code);
    if (step == 'password') {
      _status = AuthStatus.awaitingPassword;
      _emitNow();
      return;
    }
    await _completeSignIn();
  }

  Future<void> submitCloudPassword(String password) async {
    await _tg!.submitCloudPassword(password);
    await _completeSignIn();
  }

  Future<void> _completeSignIn() async {
    _qrLink = null;
    _offlineRetrying = false;
    _user = await _tg!.getMe();
    logger.info('Signed in as ${_user!.displayName}.');

    final ch = await _tg!.ensureStorageChannel(config.channel);
    logger.info(
      ch.created
          ? 'Created private storage channel "${ch.title}".'
          : 'Connected to storage channel "${ch.title}".',
    );

    config.data['authMode'] = 'tdlib';
    config.data['session'] = 'tdlib_active';
    config.data['channel'] = <String, dynamic>{
      'id': ch.chatId,
      'title': ch.title,
    };
    config.save();

    await _loadOrRestoreIndex(freshChannel: ch.created);
    _loadSavedEncryptionKey();

    if (_currentVault() != null && _tg?.masterEncryptionKey == null) {
      logger.warn(
        'Encrypted files exist in this account. Unlock the vault in Options > Encryption.',
      );
    }

    _status = AuthStatus.connected;
    await _startWebDavServer();
    _startBackgroundTimers();
    _emitNow();

    if (config.autoMount) {
      unawaited(mountDrive().catchError((Object e) {
        logger.error('Auto-mount failed: $e');
      }));
    }
  }

  // -------------------- Index & Multi-PC 3-Way Merge --------------------

  String get _baseIndexFile => p.join(dataDir, 'index-base.json');

  Map<String, dynamic>? _readBaseIndex() {
    try {
      final f = File(_baseIndexFile);
      if (!f.existsSync()) return null;
      return Map<String, dynamic>.from(jsonDecode(f.readAsStringSync()) as Map);
    } catch (_) {
      return null;
    }
  }

  void _writeBaseIndex(Map<String, dynamic> json) {
    try {
      File(_baseIndexFile).writeAsStringSync(jsonEncode(json));
    } catch (_) {}
  }

  Future<void> _loadOrRestoreIndex({required bool freshChannel}) async {
    final hasLocal = index.load();
    if (freshChannel) {
      if (!hasLocal) index.saveNow();
      return;
    }

    try {
      int? remoteMsgId;
      String? remoteFileId;
      Map<String, dynamic>? remoteData;

      if (_botTg != null) {
        final remote = await _botTg!.findLatestIndex(
          lastKnownMsgId: hasLocal ? config.lastBackupMsgId : null,
          lastKnownFileId: config.lastBackupFileId,
        );
        if (remote != null && !remote.unchanged) {
          remoteMsgId = remote.msgId;
          remoteFileId = remote.fileId;
          remoteData = remote.data;
        }
      } else if (_tg != null) {
        final remote = await _tg!.findLatestIndex(
          hasLocal ? config.lastBackupMsgId : null,
        );
        if (remote != null && !remote.unchanged) {
          remoteMsgId = remote.msgId;
          remoteData = remote.data;
        }
      }

      if (remoteData != null && remoteMsgId != null) {
        if (!hasLocal) {
          index.fromJson(remoteData);
          index.saveNow();
          _writeBaseIndex(remoteData);
          config.data['lastBackupMsgId'] = remoteMsgId;
          if (remoteFileId != null && remoteFileId.isNotEmpty) {
            config.data['lastBackupFileId'] = remoteFileId;
          }
          config.save();
          logger.info(
            'Restored index from Telegram (${index.stats().files} files).',
          );
        } else {
          if (remoteFileId != null && remoteFileId.isNotEmpty) {
            config.data['lastBackupFileId'] = remoteFileId;
          }
          _applyRemoteIndex(remoteMsgId, remoteData);
        }
      }
    } catch (e) {
      logger.warn('Could not load index backup from Telegram: $e');
    }

    final stats = index.stats();
    logger.info('Index ready: ${stats.files} files, ${stats.dirs} folders.');
  }

  void _applyRemoteIndex(int remoteMsgId, Map<String, dynamic> remoteData) {
    final lastId = config.lastBackupMsgId;
    if (lastId != null && remoteMsgId <= lastId) return;

    final prevOwnedParts = <FilePart>[];
    for (final node in index.allNodes) {
      if (node.isFile) {
        for (final pt in node.parts) {
          if (pt.chat == null || pt.owned) prevOwnedParts.add(pt);
        }
      }
    }

    final beforeCount = index.stats().files;
    final merged = IndexStoreService.mergeIndices(
      _readBaseIndex(),
      index.toJson(),
      remoteData,
    );

    index.fromJson(merged.mergedJson);
    index.saveNow();
    _writeBaseIndex(remoteData);
    config.data['lastBackupMsgId'] = remoteMsgId;
    config.save();

    if (!merged.identicalToRemote) {
      index.changed();
    }
    if (prevOwnedParts.isNotEmpty) {
      unawaited(deleteOrphanParts(prevOwnedParts).catchError((_) {}));
    }
    _loadSavedEncryptionKey();

    final diff = index.stats().files - beforeCount;
    final sign = diff >= 0 ? '+' : '';
    logger.info('Applied remote changes from another PC ($sign$diff files).');
    _emitNow();
  }

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _serialQueue = _serialQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<bool> checkRemoteChanges() {
    return _serialized<bool>(() async {
      final bot = _botTg;
      if (bot != null) {
        final remote = await bot.findLatestIndex(
          lastKnownMsgId: config.lastBackupMsgId,
          lastKnownFileId: config.lastBackupFileId,
        );
        if (remote == null || remote.unchanged) return false;
        if (remote.fileId.isNotEmpty) {
          config.data['lastBackupFileId'] = remote.fileId;
        }
        _applyRemoteIndex(remote.msgId, remote.data);
        return true;
      }
      final tg = _tg;
      if (tg == null || tg.mainChannelChatId == null) return false;
      final remote = await tg.findLatestIndex(config.lastBackupMsgId);
      if (remote == null || remote.unchanged) return false;
      _applyRemoteIndex(remote.msgId, remote.data);
      return true;
    });
  }

  void _scheduleBackup() {
    _backupTimer?.cancel();
    _backupTimer = Timer(const Duration(seconds: 30), () {
      unawaited(backupIndexNow().catchError((Object e) {
        logger.warn('Scheduled index backup failed: $e');
      }));
    });
  }

  Future<void> backupIndexNow() async {
    final bot = _botTg;
    final tg = _tg;
    if (_backingUp) return;
    if (bot == null && (tg == null || tg.mainChannelChatId == null)) return;
    _backingUp = true;
    try {
      await _serialized<void>(() async {
        if (bot != null) {
          try {
            final remote = await bot.findLatestIndex(
              lastKnownMsgId: config.lastBackupMsgId,
              lastKnownFileId: config.lastBackupFileId,
            );
            if (remote != null && !remote.unchanged) {
              if (remote.fileId.isNotEmpty) {
                config.data['lastBackupFileId'] = remote.fileId;
              }
              _applyRemoteIndex(remote.msgId, remote.data);
            }
          } catch (_) {}

          final oldMsgId = config.lastBackupMsgId;
          final snapshot = index.toJson();
          final res = await bot.backupIndex(snapshot);
          _backupTimer?.cancel();
          _backupTimer = null;
          config.data['lastBackupMsgId'] = res.msgId;
          if (res.fileId.isNotEmpty) {
            config.data['lastBackupFileId'] = res.fileId;
          }
          config.save();
          _writeBaseIndex(snapshot);
          if (oldMsgId != null && oldMsgId != res.msgId) {
            await bot.deleteMessages(<int>[oldMsgId]).catchError((_) {});
          }
          logger.info('Index backed up via Bot API (rev ${index.rev}).');
          return;
        }

        try {
          final remote = await tg!.findLatestIndex(config.lastBackupMsgId);
          if (remote != null && !remote.unchanged) {
            _applyRemoteIndex(remote.msgId, remote.data);
          }
        } catch (_) {}

        final oldMsgId = config.lastBackupMsgId;
        final snapshot = index.toJson();
        final newMsgId = await tg!.backupIndex(snapshot);
        _backupTimer?.cancel();
        _backupTimer = null;
        config.data['lastBackupMsgId'] = newMsgId;
        config.save();
        _writeBaseIndex(snapshot);
        if (oldMsgId != null && oldMsgId != newMsgId) {
          await tg.deleteMessages(<int>[oldMsgId]).catchError((_) {});
        }
        logger.info('Index backed up to Telegram (rev ${index.rev}).');
      });
    } finally {
      _backingUp = false;
    }
  }

  // -------------------- Local WebDAV Server & Mount --------------------

  Future<void> _startWebDavServer() async {
    if (_webdav != null) return;
    final storage = _activeStorage;
    if (storage == null) return;
    final isBot = _botTg != null;
    _bearerToken = WebDavServer.generateBearerToken();
    _webdav = WebDavServer(
      index: index,
      storage: storage,
      bearerToken: _bearerToken,
      log: logger.info,
      onActivityChanged: _scheduleEmit,
      maxPartSizeBytes: isBot
          ? TelegramBotService.maxPartSizeBytes
          : WebDavServer.defaultMaxPartSizeBytes,
      hooks: WebDavHooks(
        getEncryptionKey: () =>
            config.encryptUploads ? _activeEncryptionKey : null,
        canOpenEncrypted: () => _activeEncryptionKey != null,
        resolveChannelForPath:
            isBot ? null : channelFolders.resolveChannelForPath,
        onFolderCreated: isBot ? null : channelFolders.onFolderCreated,
        onMovedOrCopied: isBot ? null : channelFolders.onMovedOrCopied,
        beforeDelete: isBot ? null : channelFolders.beforeDelete,
        onDirectoryListed: thumbnails.prioritize,
      ),
    );
    final port = await _webdav!.start();
    logger.info(
      'Local WebDAV server listening on 127.0.0.1:$port (${isBot ? 'Bot Mode: 19 MB parts' : 'TDLib Mode: 1.9 GB parts'})',
    );
  }

  // -------------------- Direct In-App Upload & Transfer Controls --------------------

  void pauseTransfer(String id) {
    final ctrl = _directControls[id];
    final item = _directTransfers[id];
    if (ctrl != null && item != null) {
      ctrl.pause();
      item.paused = true;
      item.speedBytesPerSec = 0;
      item.statusLabel = 'Paused';
      _emitNow();
      return;
    }
    _webdav?.pauseTransfer(id);
  }

  void resumeTransfer(String id) {
    final ctrl = _directControls[id];
    final item = _directTransfers[id];
    if (ctrl != null && item != null) {
      ctrl.resume();
      item.paused = false;
      item.statusLabel = null;
      _emitNow();
      return;
    }
    _webdav?.resumeTransfer(id);
  }

  void cancelTransfer(String id) {
    final ctrl = _directControls[id];
    final item = _directTransfers[id];
    if (ctrl != null && item != null) {
      item.cancelled = true;
      item.paused = false;
      item.statusLabel = 'Cancelling...';
      ctrl.cancel();
      _emitNow();
      return;
    }
    _webdav?.cancelTransfer(id);
  }

  void pauseAllTransfers() {
    for (final t in _visibleTransfers()) {
      if (t.canControl && !t.paused && !t.cancelled) {
        pauseTransfer(t.id);
      }
    }
  }

  void resumeAllTransfers() {
    for (final t in _visibleTransfers()) {
      if (t.canControl && t.paused && !t.cancelled) {
        resumeTransfer(t.id);
      }
    }
  }

  void cancelAllTransfers() {
    for (final t in _visibleTransfers()) {
      if (t.canControl && !t.cancelled) {
        cancelTransfer(t.id);
      }
    }
  }

  /// Uploads local files directly to Telegram in the background without freezing Windows Explorer.
  Future<void> uploadLocalFiles(
    List<String> filePaths, {
    String targetDir = '/',
  }) async {
    final storage = _activeStorage;
    if (storage == null) throw StateError('Sign in to Telegram first.');

    for (final rawPath in filePaths) {
      final file = File(rawPath);
      if (!await file.exists()) continue;
      unawaited(_uploadSingleLocalFile(file, targetDir: targetDir));
    }
  }

  Future<void> _uploadSingleLocalFile(
    File file, {
    required String targetDir,
  }) async {
    final storage = _activeStorage;
    if (storage == null) return;

    final name = p.basename(file.path);
    final totalSize = await file.length();
    final cleanDir = targetDir.endsWith('/') ? targetDir : '$targetDir/';
    final targetPath = '$cleanDir$name';

    final maxPart = _botTg != null
        ? TelegramBotService.maxPartSizeBytes
        : WebDavServer.defaultMaxPartSizeBytes;
    final totalParts =
        totalSize > 0 ? ((totalSize / maxPart).ceil().clamp(1, 9999)) : 1;
    final encKey = config.encryptUploads ? _activeEncryptionKey : null;

    final id = 'direct_${++_directTransferSeq}';
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final item = TransferItem(
      id: id,
      type: 'uploading',
      name: name,
      total: totalSize,
      startedAtMs: nowMs,
      lastNotifiedMs: nowMs,
      statusLabel: totalParts > 1 ? 'Part 1/$totalParts' : null,
      canControl: true,
    );
    final control = TransferControl();
    _directTransfers[id] = item;
    _directControls[id] = control;
    _emitNow();

    final parts = <FilePart>[];
    StreamingUploadHandle? currentUpload;
    var uploadedPriorParts = 0;

    try {
      final targetChannel = _botTg == null
          ? await channelFolders.resolveChannelForPath(targetPath)
          : null;

      final raf = await file.open(mode: FileMode.read);
      try {
        var offset = 0;
        var partIdx = 0;
        const readBufSize = 256 * 1024; // 256 KB smooth chunks

        while (offset < totalSize || (totalSize == 0 && partIdx == 0)) {
          await control.checkpoint();
          final partLimit =
              (totalSize - offset).clamp(0, maxPart);
          final isMulti = totalParts > 1;
          final tgFileName = encKey != null
              ? '${List<int>.generate(8, (_) => _uploadRandom.nextInt(256)).map((b) => b.toRadixString(16).padLeft(2, '0')).join()}.odx'
              : (isMulti
                  ? '$name.part${(partIdx + 1).toString().padLeft(3, '0')}'
                  : name);

          item.statusLabel = isMulti ? 'Part ${partIdx + 1}/$totalParts' : null;
          _scheduleEmit();

          currentUpload = storage.startUpload(
            fileName: tgFileName,
            expectedSize: partLimit,
            targetChat: targetChannel,
            encryptionKey: encKey,
            onProgress: (sent) {
              item.done = (uploadedPriorParts + sent).clamp(0, totalSize);
              final now = DateTime.now().millisecondsSinceEpoch;
              final elapsed =
                  ((now - item.startedAtMs) / 1000.0).clamp(0.1, 999999.0);
              item.speedBytesPerSec = item.paused ? 0 : item.done / elapsed;
              if (now - item.lastNotifiedMs > 350) {
                item.lastNotifiedMs = now;
                _scheduleEmit();
              }
            },
          );

          var writtenInPart = 0;
          while (writtenInPart < partLimit) {
            await control.checkpoint();
            final toRead = (partLimit - writtenInPart) < readBufSize
                ? (partLimit - writtenInPart)
                : readBufSize;
            final chunk = await raf.read(toRead);
            if (chunk.isEmpty) break;
            await currentUpload.write(chunk);
            writtenInPart += chunk.length;
            offset += chunk.length;
          }

          await control.checkpoint();
          final caption = encKey != null
              ? 'OryvexDrive (encrypted file)'
              : '$targetPath${isMulti ? ' (part ${partIdx + 1}/$totalParts)' : ''}';
          final result = await currentUpload.finish(caption);
          currentUpload = null;
          uploadedPriorParts += result.size;
          item.done = uploadedPriorParts.clamp(0, totalSize);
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
          partIdx++;
          if (totalSize == 0) break;
        }
      } finally {
        await raf.close();
      }

      final oldParts =
          index.putFile(targetPath, size: totalSize, parts: parts);
      final elapsedSec =
          ((DateTime.now().millisecondsSinceEpoch - item.startedAtMs) / 1000.0)
              .clamp(0.1, 999999.0);
      final mb = (totalSize / 1048576.0).toStringAsFixed(1);
      logger.info(
        'Uploaded directly to Telegram: $targetPath ($mb MB in ${elapsedSec.round()}s${encKey != null ? ', encrypted' : ''})',
      );
      if (oldParts.isNotEmpty) {
        unawaited(deleteOrphanParts(oldParts).catchError((_) {}));
      }
    } on TransferCancelledException {
      await currentUpload?.cancel();
      if (parts.isNotEmpty) {
        unawaited(
          storage
              .deleteMessages(parts.map((pt) => pt.msgId).toList())
              .catchError((_) {}),
        );
      }
      logger.info('Upload cancelled: $name');
    } catch (e) {
      await currentUpload?.cancel();
      if (parts.isNotEmpty) {
        unawaited(
          storage
              .deleteMessages(parts.map((pt) => pt.msgId).toList())
              .catchError((_) {}),
        );
      }
      logger.error('Direct upload failed ($name): $e');
    } finally {
      _directControls.remove(id);
      _directTransfers.remove(id);
      _emitNow();
    }
  }

  Future<void> deleteOrphanParts(List<FilePart> parts) async {
    if (_webdav != null && parts.isNotEmpty) {
      await _webdav!.deleteOrphanParts(parts);
    }
  }

  Future<void> mountDrive([String? letter]) async {
    if (_webdav == null) throw StateError('Sign in to Telegram first.');
    if (mounter.activeLetter != null) return;

    if (letter != null && letter.isNotEmpty) {
      config.data['driveLetter'] = letter.toUpperCase();
      config.save();
    } else {
      final free = await MountService.listFreeLetters();
      final preferred = config.driveLetter;
      if (!free.contains(preferred) && free.isNotEmpty) {
        config.data['driveLetter'] = free.contains('T') ? 'T' : free.last;
        config.save();
      }
    }

    final mountInfo = await mounter.mount(
      letter: config.driveLetter,
      port: _webdav!.port,
      bearerToken: _bearerToken,
      label: AppInfo.appName,
      cacheSizeGb: config.cacheSizeGb,
      useDiskCache: config.uploadMode == 'cache',
    );
    _status = AuthStatus.mounted;

    if (mountInfo.mode == 'rclone' && config.preloadThumbnails) {
      thumbnails.start();
    }
    unawaited(_pruneStaleCaches(inUse: mountInfo.mode == 'rclone' && config.uploadMode == 'cache'));
    logger.info(
      'Drive ${mountInfo.letter}: mounted (${mountInfo.mode == 'rclone' ? 'WinFsp Full Mode' : 'Windows Native Mode'}).',
    );
    await refreshDriveLetters();
    _emitNow();
  }

  Future<void> _pruneStaleCaches({required bool inUse}) async {
    try {
      String? keepFolder;
      if (inUse) {
        final vfsDir = Directory(p.join(mounter.cacheDir, 'vfs'));
        if (await vfsDir.exists()) {
          DateTime newest = DateTime.fromMillisecondsSinceEpoch(0);
          await for (final entity in vfsDir.list()) {
            if (entity is! Directory) continue;
            final stat = await entity.stat();
            if (stat.modified.isAfter(newest)) {
              newest = stat.modified;
              keepFolder = p.basename(entity.path);
            }
          }
        }
      }
      final res = await MountService.pruneStaleCache(
        mounter.cacheDir,
        keepFolderName: keepFolder,
      );
      if (res.deletedFolders > 0) {
        final gb = (res.freedBytes / 1073741824.0).toStringAsFixed(2);
        logger.info('Pruned ${res.deletedFolders} stale cache folder(s) ($gb GB freed).');
      }
    } catch (e) {
      logger.warn('Cache pruning skipped: $e');
    }
  }

  Future<void> unmountDrive() async {
    thumbnails.stop();
    await mounter.unmount();
    if (_status == AuthStatus.mounted) {
      _status = AuthStatus.connected;
    }
    logger.info('Drive unmounted.');
    await refreshDriveLetters();
    _emitNow();
  }

  Future<void> openDriveInExplorer() async {
    final letter = mounter.activeLetter;
    if (letter == null || !Platform.isWindows) return;
    await Process.start('explorer.exe', <String>['$letter:\\']);
  }

  Future<void> openDataFolder() async {
    if (!Platform.isWindows) return;
    await Process.start('explorer.exe', <String>[dataDir]);
  }

  Future<bool> installWinFsp() async {
    final ok = await mounter.installWinFsp();
    _emitNow();
    return ok;
  }

  // -------------------- Sync & Folders = Private Channels --------------------

  SyncStatusSnapshot _buildSyncSnapshot() {
    final sy = (index.meta['sync'] as Map?) ?? const {};
    final chatsMap = (sy['chats'] as Map?) ?? const {};
    var selectedCount = 0;
    for (final v in chatsMap.values) {
      if (v is Map && v['on'] == true) selectedCount++;
    }
    return SyncStatusSnapshot(
      running: _syncRunning,
      progress: _syncProgress,
      lastSyncMs: (sy['lastSync'] as num?)?.toInt(),
      selectedChatsCount: selectedCount,
      autoSync: config.syncAuto,
      scheduleMode: config.syncMode,
      intervalMinutes: config.syncIntervalMinutes,
      dailyTime: config.syncDailyTime,
      nextSyncMs: _computeNextSyncMs(),
      channelFolders: channelFolders.listFolders(),
    );
  }

  int? _computeNextSyncMs() {
    if (!config.syncAuto) return null;
    final sy = (index.meta['sync'] as Map?) ?? const {};
    final last = _lastAutoSyncMs ?? (sy['lastSync'] as num?)?.toInt() ?? 0;
    final now = DateTime.now();

    if (config.syncMode == 'daily') {
      final parts = config.syncDailyTime.split(':');
      final h = parts.isNotEmpty ? int.tryParse(parts[0]) ?? 3 : 3;
      final m = parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
      var target = DateTime(now.year, now.month, now.day, h, m);
      if (last >= target.millisecondsSinceEpoch ||
          now.difference(target).inHours > 6) {
        target = target.add(const Duration(days: 1));
      }
      return target.millisecondsSinceEpoch;
    }

    final intervalTarget = last + config.syncIntervalMinutes * 60 * 1000;
    final bootFloor =
        _timersStartedAtMs != null ? _timersStartedAtMs! + 20 * 1000 : 0;
    return intervalTarget > bootFloor ? intervalTarget : bootFloor;
  }

  Future<List<SyncChatItem>> fetchSyncableChats() async {
    if (_botTg != null) {
      throw StateError(
        'Chat Sync requires Way 1 (Default TDLib Account). Bot Mode only accesses its assigned private channel.',
      );
    }
    final tg = _tg;
    if (tg == null) throw StateError('Sign in to Telegram first.');
    final folderChannelIds = channelFolders
        .listFolders()
        .map((f) => f.key)
        .toSet();
    final chats = await tg.listChats();
    final savedMap = ((index.meta['sync'] as Map?)?['chats'] as Map?) ?? const {};
    final hasSavedConfig = savedMap.isNotEmpty;

    final filtered = <SyncChatItem>[];
    for (final c in chats) {
      if (c.kind == 'channel' && c.isCreator && c.isPrivate) continue;
      if (folderChannelIds.contains(c.key)) continue;
      final saved = savedMap[c.key] as Map?;
      c.enabled = saved != null
          ? saved['on'] == true
          : (!hasSavedConfig && (c.kind == 'saved' || c.isCreator));
      c.lastId = (saved?['lastId'] as num?)?.toInt() ?? 0;
      filtered.add(c);
    }
    return filtered;
  }

  void saveSyncSettings({
    List<SyncChatItem>? chats,
    bool? autoSync,
    String? scheduleMode,
    int? intervalMinutes,
    String? dailyTime,
  }) {
    if (autoSync != null) config.data['syncAuto'] = autoSync;
    if (scheduleMode != null) {
      config.data['syncMode'] = scheduleMode == 'daily' ? 'daily' : 'interval';
    }
    if (intervalMinutes != null) {
      config.data['syncIntervalMinutes'] = intervalMinutes.clamp(5, 1440);
    }
    if (dailyTime != null && RegExp(r'^\d{1,2}:\d{2}$').hasMatch(dailyTime)) {
      config.data['syncDailyTime'] = dailyTime.padLeft(5, '0');
    }
    config.save();

    if (chats != null) {
      final sy = (index.meta['sync'] as Map<String, dynamic>?) ??
          <String, dynamic>{};
      final savedChats =
          (sy['chats'] as Map<String, dynamic>?) ?? <String, dynamic>{};
      for (final c in chats) {
        final existing = savedChats[c.key] as Map<String, dynamic>?;
        if (existing == null && !c.enabled) continue;
        savedChats[c.key] = <String, dynamic>{
          ...?existing,
          'key': c.key,
          'title': c.title,
          'kind': c.kind,
          'ref': c.ref.toJson(),
          'on': c.enabled,
          'at': DateTime.now().millisecondsSinceEpoch,
        };
      }
      sy['chats'] = savedChats;
      index.meta['sync'] = sy;
      index.changed();
    }
    _emitNow();
  }

  Future<int> runSyncNow() async {
    if (_syncRunning || _tg == null) return 0;
    _syncRunning = true;
    _syncProgress = null;
    _emitNow();

    try {
      await checkRemoteChanges().catchError((Object e) {
        logger.warn('Remote change check skipped: $e');
        return false;
      });
      await runChannelFoldersCycle(fullReconcile: true).catchError((Object e) {
        logger.warn('Channel folders sync issue: $e');
      });

      final sy = (index.meta['sync'] as Map<String, dynamic>?) ??
          <String, dynamic>{};
      final rawChats = (sy['chats'] as Map?) ?? const {};
      final enabledChats = rawChats.values
          .whereType<Map>()
          .map((m) => SyncChatItem.fromJson(Map<String, dynamic>.from(m)))
          .where((c) => c.enabled)
          .toList();

      if (enabledChats.isEmpty) {
        sy['lastSync'] = DateTime.now().millisecondsSinceEpoch;
        index.meta['sync'] = sy;
        index.changed();
        return 0;
      }

      logger.info('Syncing ${enabledChats.length} selected chat(s)...');
      final imported = await ChatSyncService.importChats(
        scanner: _tg!,
        index: index,
        chats: enabledChats,
        log: logger.info,
        onProgress: (p) {
          _syncProgress = p;
          _scheduleEmit();
        },
        isCancelled: () => _stopping,
      );

      for (final c in enabledChats) {
        final map = (sy['chats'] as Map<String, dynamic>?)?[c.key];
        if (map is Map<String, dynamic>) {
          map['lastId'] = c.lastId;
          map['at'] = c.updatedAtMs;
        }
      }
      sy['lastSync'] = DateTime.now().millisecondsSinceEpoch;
      index.meta['sync'] = sy;
      index.changed();

      logger.info('Sync finished: $imported new file(s) added to \\Telegram.');
      return imported;
    } finally {
      _syncRunning = false;
      _syncProgress = null;
      _emitNow();
    }
  }

  Future<void> runChannelFoldersCycle({bool fullReconcile = false}) {
    return _serialized<void>(() async {
      final tg = _tg;
      if (tg == null || tg.mainChannelChatId == null) return;
      await channelFolders.processPending();
      await channelFolders.detectChannels();
      await channelFolders.importChannelFiles();

      final now = DateTime.now().millisecondsSinceEpoch;
      if (fullReconcile ||
          _lastReconcileMs == null ||
          (now - _lastReconcileMs!) >= 5 * 60 * 1000) {
        _lastReconcileMs = now;
        await channelFolders.verifyDeletedMessages();
        await ChatSyncService.reconcileMainChannel(
          scanner: tg,
          index: index,
          log: logger.info,
          deleteOrphans: deleteOrphanParts,
        );
      }
      _scheduleEmit();
    });
  }

  void reactivateChannelFolder(String key) {
    channelFolders.reactivateFolder(key);
    unawaited(runChannelFoldersCycle());
    _emitNow();
  }

  void forgetChannelFolder(String key) {
    channelFolders.forgetFolder(key);
    _emitNow();
  }

  void _startBackgroundTimers() {
    _stopBackgroundTimers();
    _stopping = false;
    _timersStartedAtMs = DateTime.now().millisecondsSinceEpoch;

    _pollRemoteTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (!_syncRunning) {
        unawaited(checkRemoteChanges().catchError((_) => false));
      }
    });

    _autoSyncTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      final nextMs = _computeNextSyncMs();
      if (nextMs == null ||
          DateTime.now().millisecondsSinceEpoch < nextMs ||
          _syncRunning ||
          _buildSyncSnapshot().selectedChatsCount == 0) {
        return;
      }
      _lastAutoSyncMs = DateTime.now().millisecondsSinceEpoch;
      unawaited(runSyncNow().catchError((_) => 0));
    });

    _foldersTimer = Timer.periodic(const Duration(minutes: 2), (_) {
      if (!_syncRunning) {
        unawaited(runChannelFoldersCycle().catchError((_) {}));
      }
    });
  }

  void _stopBackgroundTimers() {
    _stopping = true;
    _pollRemoteTimer?.cancel();
    _autoSyncTimer?.cancel();
    _foldersTimer?.cancel();
  }

  // -------------------- Encryption Vault --------------------

  Future<void> enableEncryption(String password) async {
    if (_activeStorage == null) throw StateError('Sign in to Telegram first.');
    await checkRemoteChanges().catchError((_) => false);

    Uint8List masterKey;
    final existingVault = _currentVault();
    if (existingVault != null &&
        _activeEncryptionKey != null &&
        password.isEmpty) {
      masterKey = _activeEncryptionKey!;
    } else if (existingVault != null) {
      masterKey = EncryptionService.unlockVault(existingVault, password);
    } else {
      final created = EncryptionService.createVault(password);
      masterKey = created.masterKey;
      index.meta['vault'] = created.vault.toJson();
      index.changed();
      logger.info(
        'AES-256 encryption vault created. Store your password safely — it cannot be recovered.',
      );
    }

    config.data['encryptionKey'] = base64Encode(masterKey);
    config.data['encryptUploads'] = true;
    _setActiveEncryptionKey(masterKey);
    config.save();
    logger.info('Client-side AES-256 encryption enabled for new uploads.');
    _emitNow();
  }

  void disableEncryptionForNewUploads() {
    config.data['encryptUploads'] = false;
    config.save();
    logger.info(
      'Encryption turned off for new uploads (existing encrypted files remain readable).',
    );
    _emitNow();
  }

  void unlockEncryptionVault(String password) {
    final vault = _currentVault();
    if (vault == null) {
      throw StateError('No encrypted vault exists in this account.');
    }
    final masterKey = EncryptionService.unlockVault(vault, password);
    config.data['encryptionKey'] = base64Encode(masterKey);
    _setActiveEncryptionKey(masterKey);
    config.save();
    logger.info('Encryption vault unlocked on this computer.');
    _emitNow();
  }

  void changeEncryptionPassword(String currentPassword, String newPassword) {
    final vault = _currentVault();
    if (vault == null) {
      throw StateError('Encryption is not enabled yet.');
    }
    final masterKey = EncryptionService.unlockVault(vault, currentPassword);
    final rewrapped = EncryptionService.wrapMasterKey(masterKey, newPassword);
    index.meta['vault'] = rewrapped.toJson();
    index.changed();
    config.data['encryptionKey'] = base64Encode(masterKey);
    _setActiveEncryptionKey(masterKey);
    config.save();
    logger.info('Encryption vault password updated.');
    _emitNow();
  }

  // -------------------- Options & Updates --------------------

  Future<bool> saveOptions({
    required bool autoMount,
    required bool autoStart,
    required String uploadMode,
    required int cacheSizeGb,
    required int previewCacheMb,
    required bool preloadThumbnails,
    String? customCacheDir,
  }) async {
    final normalizedMode = uploadMode == 'cache' ? 'cache' : 'direct';
    var needsRemount = config.uploadMode != normalizedMode;

    config.data['autoMount'] = autoMount;
    config.data['autoStart'] = autoStart;
    config.data['uploadMode'] = normalizedMode;
    config.data['cacheSizeGb'] = cacheSizeGb.clamp(1, 500);
    config.data['previewCacheMb'] = previewCacheMb.clamp(0, 102400);
    config.data['preloadThumbnails'] = preloadThumbnails;

    if (customCacheDir != null) {
      final clean = customCacheDir.trim();
      if (config.cacheDir != clean) {
        if (clean.isNotEmpty) {
          await Directory(clean).create(recursive: true);
        }
        config.data['cacheDir'] = clean;
        mounter.cacheDir = p.join(_effectiveCacheRoot(), 'cache');
        if (normalizedMode == 'cache') needsRemount = true;
      }
    }

    config.save();

    if (Platform.isWindows) {
      try {
        if (autoStart) {
          await launchAtStartup.enable();
        } else {
          await launchAtStartup.disable();
        }
      } catch (e) {
        logger.warn('Could not update Windows startup setting: $e');
      }
    }

    if (!preloadThumbnails) {
      thumbnails.stop();
    } else if (mounter.activeMode == 'rclone') {
      thumbnails.start(initialDelay: const Duration(seconds: 2));
    }

    if (_activeStorage != null) {
      final limitBytes = config.previewCacheMb * 1024 * 1024;
      if (limitBytes <= 0) {
        await _previewCache?.clear();
        _previewCache = null;
        _tg?.previewCache = null;
        _botTg?.previewCache = null;
      } else {
        final dir = p.join(_effectiveCacheRoot(), 'previews');
        if (_previewCache == null || _previewCache!.dirPath != dir) {
          _previewCache = PreviewCacheService(
            dirPath: dir,
            limitBytes: limitBytes,
          );
          _tg?.previewCache = _previewCache;
          _botTg?.previewCache = _previewCache;
        } else {
          _previewCache!.limitBytes = limitBytes;
          unawaited(_previewCache!.evictToLimit());
        }
      }
    }

    if (needsRemount && mounter.activeLetter != null) {
      final currentLetter = mounter.activeLetter!;
      await unmountDrive();
      await mountDrive(currentLetter);
    }

    logger.info('Options saved.');
    _emitNow();
    return needsRemount;
  }

  Future<void> clearPreviewCache() async {
    await _previewCache?.clear();
    logger.info('Read-preview cache cleared.');
    _emitNow();
  }

  Future<bool> checkForUpdates({bool force = false}) async {
    var cache = config.updateCache;
    if (force || UpdateCheckerService.needsCheck(cache)) {
      try {
        final release = await updateChecker.fetchLatestRelease();
        cache = <String, dynamic>{
          'tag': release.tag,
          'url': release.url,
          'checkedAt': DateTime.now().millisecondsSinceEpoch,
        };
        config.data['updateCache'] = cache;
        config.save();
      } catch (e) {
        if (force) logger.warn('Update check failed: $e');
      }
    }

    final available = updateChecker.evaluate(
      currentVersion: AppInfo.version,
      cache: cache,
      skippedVersion: config.skippedUpdateVersion,
    );

    _availableUpdate = available != null
        ? UpdateBannerInfo(
            version: available.version,
            currentVersion: AppInfo.version,
            url: available.url,
          )
        : null;
    _emitNow();
    return _availableUpdate != null;
  }

  void skipUpdateVersion(String version) {
    config.data['skippedUpdateVersion'] = version;
    config.save();
    _availableUpdate = null;
    _emitNow();
  }

  // -------------------- Sign Out & Clean Shutdown --------------------

  Future<void> signOut() async {
    await shutdown();
    await _tg?.logOut();
    await _tg?.disconnect();
    _tg = null;
    await _botTg?.disconnect();
    _botTg = null;

    config.data['session'] = '';
    config.data.remove('channel');
    config.data.remove('lastBackupMsgId');
    config.data.remove('lastBackupFileId');
    config.data['encryptionKey'] = '';
    config.data['encryptUploads'] = false;
    config.save();

    for (final path in <String>[p.join(dataDir, 'index.json'), _baseIndexFile]) {
      final f = File(path);
      if (f.existsSync()) f.deleteSync();
    }
    index.reset();
    _user = null;
    _status = AuthStatus.disconnected;
    logger.info('Signed out of Telegram.');
    _emitNow();
  }

  Future<void> shutdown() async {
    _stopBackgroundTimers();
    cancelAllTransfers();
    thumbnails.stop();
    await mounter.unmount();
    if (_backupTimer != null && index.rev > 0) {
      _backupTimer?.cancel();
      _backupTimer = null;
      await backupIndexNow().catchError((_) {});
    }
    try {
      index.saveNow();
    } catch (_) {}
    await _webdav?.stop();
    _webdav = null;
    if (_status == AuthStatus.mounted) {
      _status = AuthStatus.connected;
    }
  }

  @override
  void dispose() {
    _emitDebounce?.cancel();
    _backupTimer?.cancel();
    _stopBackgroundTimers();
    channelFolders.dispose();
    index.dispose();
    unawaited(proxyService.dispose());
    logger.dispose();
    super.dispose();
  }
}
