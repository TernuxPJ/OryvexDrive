import 'drive_node.dart';
import 'proxy_config.dart';
import 'sync_config.dart';
import 'transfer_item.dart';

/// Connection & authentication lifecycle states.
enum AuthStatus {
  reconnecting,
  disconnected,
  awaitingQr,
  awaitingCode,
  awaitingPassword,
  connected,
  mounted,
}

/// Signed-in Telegram user or bot profile summary.
class TelegramUser {
  final int id;
  final String name;
  final String phone;
  final String username;

  const TelegramUser({
    required this.id,
    required this.name,
    this.phone = '',
    this.username = '',
  });

  String get displayName =>
      name.isNotEmpty ? name : (username.isNotEmpty ? '@$username' : phone);
}

/// Active drive mount state.
class MountInfo {
  final String letter;
  final String mode; // 'rclone' | 'netuse'

  const MountInfo({required this.letter, required this.mode});
}

/// Client-side AES-256 encryption vault status.
class EncryptionStatus {
  final bool enabledForNewUploads;
  final bool vaultExists;
  final bool unlocked;
  final bool needsPassword;

  const EncryptionStatus({
    this.enabledForNewUploads = false,
    this.vaultExists = false,
    this.unlocked = false,
    this.needsPassword = false,
  });
}

/// Read-preview cache usage summary.
class PreviewCacheInfo {
  final int files;
  final int bytes;
  final int limitBytes;

  const PreviewCacheInfo({
    this.files = 0,
    this.bytes = 0,
    this.limitBytes = 0,
  });
}

/// Background Windows thumbnail preloader status.
class ThumbnailPreloadInfo {
  final bool enabled;
  final bool active;
  final bool running;
  final int done;
  final int total;
  final String? currentPath;

  const ThumbnailPreloadInfo({
    this.enabled = true,
    this.active = false,
    this.running = false,
    this.done = 0,
    this.total = 0,
    this.currentPath,
  });
}

/// Update availability banner payload.
class UpdateBannerInfo {
  final String version;
  final String currentVersion;
  final String url;

  const UpdateBannerInfo({
    required this.version,
    required this.currentVersion,
    required this.url,
  });
}

/// Immutable snapshot of the complete OryvexDrive application state.
class AppState {
  final AuthStatus status;
  final bool offlineRetrying;
  final String authMode; // 'tdlib' | 'bot'
  final TelegramUser? user;
  final bool hasApiKey;
  final String? apiId;
  final bool hasBotCredentials;
  final String? botChannelId;
  final String? botApiBaseUrl;
  final String? qrLink;
  final int? qrExpiresAt;
  final String channelTitle;
  final MountInfo? mounted;
  final String selectedLetter;
  final List<String> freeLetters;
  final bool winfspInstalled;
  final bool rcloneAvailable;
  final bool tdlibAvailable;
  final bool autoMount;
  final bool autoStart;
  final String uploadMode; // 'direct' | 'cache'
  final int cacheSizeGb;
  final int previewCacheMb;
  final String cacheDir;
  final String dataDir;
  final DriveStats stats;
  final List<TransferItem> activeTransfers;
  final EncryptionStatus encryption;
  final SyncStatusSnapshot sync;
  final PreviewCacheInfo? previewCache;
  final ThumbnailPreloadInfo thumbnails;
  final UpdateBannerInfo? availableUpdate;
  final ProxySettings proxySettings;
  final Map<String, ProxyCheckStatus> proxyStatuses;
  final ProxyEntry? detectedSystemProxy;
  final ProxyEntry? activeProxy;
  final List<String> logs;

  const AppState({
    this.status = AuthStatus.disconnected,
    this.offlineRetrying = false,
    this.authMode = 'tdlib',
    this.user,
    this.hasApiKey = false,
    this.apiId,
    this.hasBotCredentials = false,
    this.botChannelId,
    this.botApiBaseUrl,
    this.qrLink,
    this.qrExpiresAt,
    this.channelTitle = 'OryvexDrive',
    this.mounted,
    this.selectedLetter = 'T',
    this.freeLetters = const <String>['T', 'U', 'V', 'W', 'X', 'Y', 'Z'],
    this.winfspInstalled = false,
    this.rcloneAvailable = false,
    this.tdlibAvailable = false,
    this.autoMount = true,
    this.autoStart = false,
    this.uploadMode = 'direct',
    this.cacheSizeGb = 10,
    this.previewCacheMb = 1024,
    this.cacheDir = '',
    this.dataDir = '',
    this.stats = const DriveStats(),
    this.activeTransfers = const <TransferItem>[],
    this.encryption = const EncryptionStatus(),
    this.sync = const SyncStatusSnapshot(),
    this.previewCache,
    this.thumbnails = const ThumbnailPreloadInfo(),
    this.availableUpdate,
    this.proxySettings = const ProxySettings(),
    this.proxyStatuses = const <String, ProxyCheckStatus>{},
    this.detectedSystemProxy,
    this.activeProxy,
    this.logs = const <String>[],
  });

  bool get isLoggedIn =>
      status == AuthStatus.connected || status == AuthStatus.mounted;

  bool get isBotMode => authMode == 'bot';
}
