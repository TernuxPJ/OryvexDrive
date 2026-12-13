/// Proxy operation mode matching Telegram Desktop proxy settings.
enum ProxyMode {
  disabled,
  system,
  custom,
}

/// Supported proxy transport protocols (SOCKS5, SOCKS4, HTTP only).
enum ProxyType {
  socks5,
  socks4,
  http,
}

/// Live connectivity check state for a single proxy entry.
enum ProxyCheckState {
  idle,
  checking,
  online,
  offline,
}

/// Result of probing a proxy against Telegram.
class ProxyCheckStatus {
  final ProxyCheckState state;
  final int? pingMs;
  final String? error;

  const ProxyCheckStatus({
    this.state = ProxyCheckState.idle,
    this.pingMs,
    this.error,
  });
}

/// A single saved SOCKS5, SOCKS4, or HTTP proxy server.
class ProxyEntry {
  final String id;
  final ProxyType type;
  final String host;
  final int port;
  final String username;
  final String password;

  const ProxyEntry({
    required this.id,
    required this.type,
    required this.host,
    required this.port,
    this.username = '',
    this.password = '',
  });

  String get typeLabel {
    switch (type) {
      case ProxyType.socks5:
        return 'SOCKS5';
      case ProxyType.socks4:
        return 'SOCKS4';
      case ProxyType.http:
        return 'HTTP';
    }
  }

  String get endpoint => '$host:$port';

  ProxyEntry copyWith({
    String? id,
    ProxyType? type,
    String? host,
    int? port,
    String? username,
    String? password,
  }) {
    return ProxyEntry(
      id: id ?? this.id,
      type: type ?? this.type,
      host: host ?? this.host,
      port: port ?? this.port,
      username: username ?? this.username,
      password: password ?? this.password,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'type': type.name,
        'host': host,
        'port': port,
        if (username.isNotEmpty) 'username': username,
        if (password.isNotEmpty) 'password': password,
      };

  factory ProxyEntry.fromJson(Map<String, dynamic> json) {
    final rawType = (json['type'] as String?)?.toLowerCase() ?? 'socks5';
    final type = rawType == 'http'
        ? ProxyType.http
        : (rawType == 'socks4' ? ProxyType.socks4 : ProxyType.socks5);
    return ProxyEntry(
      id: (json['id'] as String?) ?? '',
      type: type,
      host: (json['host'] as String?) ?? '',
      port: (json['port'] as num?)?.toInt() ?? 1080,
      username: (json['username'] as String?) ?? '',
      password: (json['password'] as String?) ?? '',
    );
  }
}

/// Persistent proxy configuration and saved proxy list.
class ProxySettings {
  final ProxyMode mode;
  final bool autoSwitch;
  final String? selectedProxyId;
  final List<ProxyEntry> proxies;

  const ProxySettings({
    this.mode = ProxyMode.system,
    this.autoSwitch = false,
    this.selectedProxyId,
    this.proxies = const <ProxyEntry>[],
  });

  ProxyEntry? get activeCustomProxy {
    if (proxies.isEmpty) return null;
    if (selectedProxyId != null) {
      for (final p in proxies) {
        if (p.id == selectedProxyId) return p;
      }
    }
    return proxies.first;
  }

  ProxySettings copyWith({
    ProxyMode? mode,
    bool? autoSwitch,
    String? selectedProxyId,
    bool clearSelected = false,
    List<ProxyEntry>? proxies,
  }) {
    return ProxySettings(
      mode: mode ?? this.mode,
      autoSwitch: autoSwitch ?? this.autoSwitch,
      selectedProxyId:
          clearSelected ? null : (selectedProxyId ?? this.selectedProxyId),
      proxies: proxies ?? this.proxies,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'mode': mode.name,
        'autoSwitch': autoSwitch,
        if (selectedProxyId != null) 'selectedProxyId': selectedProxyId,
        'proxies': proxies.map((p) => p.toJson()).toList(),
      };

  factory ProxySettings.fromJson(Map<String, dynamic> json) {
    final rawMode = (json['mode'] as String?)?.toLowerCase() ?? 'system';
    final mode = rawMode == 'disabled'
        ? ProxyMode.disabled
        : (rawMode == 'custom' ? ProxyMode.custom : ProxyMode.system);
    final rawList = json['proxies'];
    final list = rawList is List
        ? rawList
            .whereType<Map>()
            .map((m) => ProxyEntry.fromJson(Map<String, dynamic>.from(m)))
            .where((p) => p.host.isNotEmpty && p.port > 0 && p.port <= 65535)
            .toList()
        : <ProxyEntry>[];
    return ProxySettings(
      mode: mode,
      autoSwitch: (json['autoSwitch'] as bool?) ?? false,
      selectedProxyId: json['selectedProxyId'] as String?,
      proxies: list,
    );
  }
}
