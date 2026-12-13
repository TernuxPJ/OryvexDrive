import 'drive_node.dart';

/// Represents a Telegram chat available for media/file sync into `\Telegram\<Chat>`.
class SyncChatItem {
  final String key;
  final String title;

  /// One of: `saved`, `channel`, `group`.
  final String kind;
  final ChatRef ref;
  final bool isCreator;
  final bool isPrivate;
  bool enabled;
  int lastId;
  int updatedAtMs;

  SyncChatItem({
    required this.key,
    required this.title,
    required this.kind,
    required this.ref,
    this.isCreator = false,
    this.isPrivate = false,
    this.enabled = false,
    this.lastId = 0,
    this.updatedAtMs = 0,
  });

  bool get alreadySynced => lastId > 0;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'key': key,
        'title': title,
        'kind': kind,
        'ref': ref.toJson(),
        'on': enabled,
        'lastId': lastId,
        'at': updatedAtMs,
      };

  factory SyncChatItem.fromJson(Map<String, dynamic> json) => SyncChatItem(
        key: (json['key'] as String?) ?? '',
        title: (json['title'] as String?) ?? 'Chat',
        kind: (json['kind'] as String?) ?? 'group',
        ref: ChatRef.fromJson(
          Map<String, dynamic>.from(json['ref'] as Map? ?? <String, dynamic>{}),
        ),
        enabled: (json['on'] as bool?) ?? false,
        lastId: (json['lastId'] as num?)?.toInt() ?? 0,
        updatedAtMs: (json['at'] as num?)?.toInt() ?? 0,
      );
}

/// Represents a root folder linked two-way to a private Telegram channel.
class ChannelFolderInfo {
  final String key;
  final String path;
  final String title;
  final bool removedFromDrive;
  final bool deletedOnTelegram;
  final int fileCount;

  const ChannelFolderInfo({
    required this.key,
    required this.path,
    required this.title,
    required this.removedFromDrive,
    required this.deletedOnTelegram,
    required this.fileCount,
  });
}

/// Live progress snapshot while syncing selected chats.
class SyncProgress {
  final String chatTitle;
  final int scanned;
  final int imported;

  const SyncProgress({
    required this.chatTitle,
    required this.scanned,
    required this.imported,
  });
}

/// Aggregated sync status displayed in the Sync screen.
class SyncStatusSnapshot {
  final bool running;
  final SyncProgress? progress;
  final int? lastSyncMs;
  final int selectedChatsCount;
  final bool autoSync;
  final String scheduleMode; // 'interval' | 'daily'
  final int intervalMinutes;
  final String dailyTime;
  final int? nextSyncMs;
  final List<ChannelFolderInfo> channelFolders;

  const SyncStatusSnapshot({
    this.running = false,
    this.progress,
    this.lastSyncMs,
    this.selectedChatsCount = 0,
    this.autoSync = true,
    this.scheduleMode = 'interval',
    this.intervalMinutes = 15,
    this.dailyTime = '03:00',
    this.nextSyncMs,
    this.channelFolders = const <ChannelFolderInfo>[],
  });
}
