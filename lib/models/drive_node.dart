/// Reference to a Telegram chat or private channel.
class ChatRef {
  /// One of: `self`, `channel`, `chat`, `user`.
  final String type;
  final String id;
  final String? accessHash;

  const ChatRef({
    required this.type,
    required this.id,
    this.accessHash,
  });

  String get key {
    if (type == 'self') return 'self';
    final prefix = type == 'channel'
        ? 'c'
        : type == 'chat'
            ? 'g'
            : 'u';
    return '$prefix$id';
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type,
        'id': id,
        if (accessHash != null && accessHash!.isNotEmpty) 'hash': accessHash,
      };

  factory ChatRef.fromJson(Map<String, dynamic> json) => ChatRef(
        type: (json['type'] as String?) ?? 'channel',
        id: (json['id'] ?? '').toString(),
        accessHash: json['hash']?.toString(),
      );

  @override
  bool operator ==(Object other) =>
      other is ChatRef && other.type == type && other.id == id;

  @override
  int get hashCode => Object.hash(type, id);
}

/// A single Telegram message chunk representing all or part of a stored file.
class FilePart {
  final int msgId;
  final int size;
  final ChatRef? chat;

  /// True when the message belongs to an OryvexDrive-managed channel and can be safely deleted.
  final bool owned;

  /// Base64-encoded 16-byte AES-256-CTR IV if this part is encrypted.
  final String? encryptionIv;

  /// Optional Telegram thumbnail metadata.
  final Map<String, dynamic>? thumb;

  /// Optional Telegram Bot API `file_id` for direct Bot Mode downloads.
  final String? fileId;

  const FilePart({
    required this.msgId,
    required this.size,
    this.chat,
    this.owned = false,
    this.encryptionIv,
    this.thumb,
    this.fileId,
  });

  bool get isEncrypted => encryptionIv != null && encryptionIv!.isNotEmpty;

  String get tag =>
      chat != null ? '${chat!.key}:$msgId' : 'odc:$msgId';

  FilePart copyWith({
    int? msgId,
    int? size,
    ChatRef? chat,
    bool? owned,
    String? encryptionIv,
    Map<String, dynamic>? thumb,
    String? fileId,
  }) {
    return FilePart(
      msgId: msgId ?? this.msgId,
      size: size ?? this.size,
      chat: chat ?? this.chat,
      owned: owned ?? this.owned,
      encryptionIv: encryptionIv ?? this.encryptionIv,
      thumb: thumb ?? this.thumb,
      fileId: fileId ?? this.fileId,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'msgId': msgId,
        'size': size,
        if (chat != null) 'chat': chat!.toJson(),
        if (owned) 'owned': true,
        if (encryptionIv != null) 'cx': encryptionIv,
        if (thumb != null) 'thumb': thumb,
        if (fileId != null && fileId!.isNotEmpty) 'fid': fileId,
      };

  factory FilePart.fromJson(Map<String, dynamic> json) => FilePart(
        msgId: (json['msgId'] as num).toInt(),
        size: (json['size'] as num?)?.toInt() ?? 0,
        chat: json['chat'] is Map<String, dynamic>
            ? ChatRef.fromJson(json['chat'] as Map<String, dynamic>)
            : null,
        owned: (json['owned'] as bool?) ?? (json['dono'] as bool?) ?? false,
        encryptionIv: json['cx'] as String?,
        thumb: json['thumb'] is Map<String, dynamic>
            ? Map<String, dynamic>.from(json['thumb'] as Map<String, dynamic>)
            : null,
        fileId: json['fid'] as String?,
      );
}

/// A virtual file or folder inside the OryvexDrive filesystem tree.
class DriveNode {
  final String path;
  final String type; // 'dir' | 'file'
  final int size;
  final List<FilePart> parts;
  final int mtime;
  final int ctime;

  const DriveNode({
    required this.path,
    required this.type,
    this.size = 0,
    this.parts = const <FilePart>[],
    required this.mtime,
    required this.ctime,
  });

  bool get isDir => type == 'dir';
  bool get isFile => type == 'file';

  DriveNode copyWith({
    String? path,
    String? type,
    int? size,
    List<FilePart>? parts,
    int? mtime,
    int? ctime,
  }) {
    return DriveNode(
      path: path ?? this.path,
      type: type ?? this.type,
      size: size ?? this.size,
      parts: parts ?? this.parts,
      mtime: mtime ?? this.mtime,
      ctime: ctime ?? this.ctime,
    );
  }

  Map<String, dynamic> toJson() {
    if (isDir) {
      return <String, dynamic>{
        'path': path,
        'type': 'dir',
        'mtime': mtime,
        'ctime': ctime,
      };
    }
    return <String, dynamic>{
      'path': path,
      'type': 'file',
      'size': size,
      'parts': parts.map((e) => e.toJson()).toList(),
      'mtime': mtime,
      'ctime': ctime,
    };
  }

  factory DriveNode.fromJson(Map<String, dynamic> json) {
    final type = (json['type'] as String?) ?? 'file';
    final now = DateTime.now().millisecondsSinceEpoch;
    return DriveNode(
      path: (json['path'] as String?) ?? '/',
      type: type,
      size: (json['size'] as num?)?.toInt() ?? 0,
      parts: type == 'file' && json['parts'] is List
          ? (json['parts'] as List)
              .whereType<Map<String, dynamic>>()
              .map(FilePart.fromJson)
              .toList()
          : const <FilePart>[],
      mtime: (json['mtime'] as num?)?.toInt() ?? now,
      ctime: (json['ctime'] as num?)?.toInt() ?? now,
    );
  }
}

/// Summary statistics for the virtual drive index.
class DriveStats {
  final int files;
  final int dirs;
  final int bytes;

  const DriveStats({
    this.files = 0,
    this.dirs = 0,
    this.bytes = 0,
  });
}
