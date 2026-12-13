import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../models/proxy_config.dart';

/// Reads exact [count] bytes from a stream queue of byte chunks.
class _ByteReader {
  final StreamIterator<Uint8List> _iter;
  Uint8List _buf = Uint8List(0);
  int _offset = 0;

  _ByteReader(Stream<Uint8List> stream) : _iter = StreamIterator<Uint8List>(stream);

  Future<Uint8List> readExact(int count) async {
    final out = Uint8List(count);
    var filled = 0;
    while (filled < count) {
      if (_offset < _buf.length) {
        final avail = _buf.length - _offset;
        final take = avail < (count - filled) ? avail : (count - filled);
        out.setRange(filled, filled + take, _buf, _offset);
        _offset += take;
        filled += take;
      } else {
        final hasNext = await _iter.moveNext();
        if (!hasNext) {
          throw const SocketException('Unexpected EOF during proxy handshake.');
        }
        _buf = _iter.current;
        _offset = 0;
      }
    }
    return out;
  }

  /// Reads until `\r\n\r\n` (for HTTP CONNECT headers), capped at [maxBytes].
  Future<({String headerText, Uint8List leftover})> readHttpHeaders({
    int maxBytes = 16384,
  }) async {
    final builder = BytesBuilder(copy: false);
    while (builder.length < maxBytes) {
      if (_offset < _buf.length) {
        builder.add(_buf.sublist(_offset));
        _offset = _buf.length;
      } else {
        final hasNext = await _iter.moveNext();
        if (!hasNext) break;
        builder.add(_iter.current);
      }
      final data = builder.toBytes();
      final endIdx = _indexOfHeaderEnd(data);
      if (endIdx != -1) {
        final headerBytes = data.sublist(0, endIdx);
        final rest = data.sublist(endIdx + 4);
        return (
          headerText: latin1.decode(headerBytes, allowInvalid: true),
          leftover: rest,
        );
      }
    }
    throw const SocketException('Incomplete HTTP proxy request headers.');
  }

  static int _indexOfHeaderEnd(Uint8List data) {
    for (var i = 0; i <= data.length - 4; i++) {
      if (data[i] == 13 &&
          data[i + 1] == 10 &&
          data[i + 2] == 13 &&
          data[i + 3] == 10) {
        return i;
      }
    }
    return -1;
  }

  Uint8List takeRemaining() {
    if (_offset >= _buf.length) return Uint8List(0);
    final rem = _buf.sublist(_offset);
    _offset = _buf.length;
    return rem;
  }

  Stream<Uint8List> restStream() async* {
    final rem = takeRemaining();
    if (rem.isNotEmpty) yield rem;
    while (await _iter.moveNext()) {
      yield _iter.current;
    }
  }
}

/// Pure-Dart local loopback HTTP CONNECT bridge that tunnels traffic over
/// a SOCKS5 (RFC 1928/1929) or SOCKS4a upstream proxy with remote DNS.
class LocalSocksBridge {
  ProxyEntry _upstream;
  ServerSocket? _server;

  LocalSocksBridge(this._upstream);

  ProxyEntry get upstream => _upstream;
  int? get port => _server?.port;
  bool get isRunning => _server != null;

  void updateUpstream(ProxyEntry proxy) {
    _upstream = proxy;
  }

  Future<int> start() async {
    if (_server != null) return _server!.port;
    _server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(
      (client) {
        unawaited(_handleClient(client));
      },
      onError: (_) {},
    );
    return _server!.port;
  }

  Future<void> stop() async {
    await _server?.close();
    _server = null;
  }

  Future<void> _handleClient(Socket client) async {
    Socket? remote;
    try {
      final reader = _ByteReader(client);
      final req = await reader.readHttpHeaders();
      final lines = req.headerText.split('\r\n');
      if (lines.isEmpty) {
        client.destroy();
        return;
      }
      final parts = lines.first.split(' ');
      if (parts.length < 2) {
        client.destroy();
        return;
      }

      final method = parts[0].toUpperCase();
      final target = parts[1];

      if (method == 'CONNECT') {
        final hp = _parseHostPort(target, defaultPort: 443);
        final tunnel = await ProxyService.connectViaSocks(
          _upstream,
          hp.host,
          hp.port,
          timeout: const Duration(seconds: 20),
        );
        remote = tunnel.socket;
        client.add(utf8.encode('HTTP/1.1 200 Connection Established\r\n\r\n'));
        await client.flush();
        if (req.leftover.isNotEmpty) {
          remote.add(req.leftover);
        }
        await _pipeBidirectional(
          client,
          reader.restStream(),
          remote,
          tunnel.stream,
        );
      } else {
        // Plain HTTP proxy request: GET http://host:port/path HTTP/1.1
        final uri = Uri.tryParse(target);
        if (uri == null || uri.host.isEmpty) {
          client.add(utf8.encode('HTTP/1.1 400 Bad Request\r\n\r\n'));
          await client.close();
          return;
        }
        final port = uri.hasPort ? uri.port : (uri.scheme == 'https' ? 443 : 80);
        final tunnel = await ProxyService.connectViaSocks(
          _upstream,
          uri.host,
          port,
          timeout: const Duration(seconds: 20),
        );
        remote = tunnel.socket;
        final pathAndQuery =
            '${uri.path.isEmpty ? '/' : uri.path}${uri.hasQuery ? '?${uri.query}' : ''}';
        final version = parts.length >= 3 ? parts[2] : 'HTTP/1.1';
        final rebuiltHeaders = <String>[
          '$method $pathAndQuery $version',
          for (var i = 1; i < lines.length; i++)
            if (!lines[i].toLowerCase().startsWith('proxy-connection:'))
              lines[i],
        ].join('\r\n');
        remote.add(latin1.encode('$rebuiltHeaders\r\n\r\n'));
        if (req.leftover.isNotEmpty) {
          remote.add(req.leftover);
        }
        await _pipeBidirectional(
          client,
          reader.restStream(),
          remote,
          tunnel.stream,
        );
      }
    } catch (_) {
      try {
        client.add(utf8.encode('HTTP/1.1 502 Bad Gateway\r\n\r\n'));
      } catch (_) {}
      try {
        client.destroy();
      } catch (_) {}
      try {
        remote?.destroy();
      } catch (_) {}
    }
  }

  Future<void> _pipeBidirectional(
    Socket client,
    Stream<Uint8List> clientIn,
    Socket remote,
    Stream<Uint8List> remoteIn,
  ) async {
    final c2r = clientIn.listen(
      (data) {
        try {
          remote.add(data);
        } catch (_) {}
      },
      onError: (_) => remote.destroy(),
      onDone: () {
        try {
          remote.close();
        } catch (_) {}
      },
      cancelOnError: true,
    );

    final r2c = remoteIn.listen(
      (data) {
        try {
          client.add(data);
        } catch (_) {}
      },
      onError: (_) => client.destroy(),
      onDone: () {
        try {
          client.close();
        } catch (_) {}
      },
      cancelOnError: true,
    );

    await Future.wait<void>(<Future<void>>[
      c2r.asFuture<void>().catchError((_) {}),
      r2c.asFuture<void>().catchError((_) {}),
    ]);
  }

  static ({String host, int port}) _parseHostPort(
    String raw, {
    required int defaultPort,
  }) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('[')) {
      final close = trimmed.indexOf(']');
      if (close != -1) {
        final host = trimmed.substring(1, close);
        final rest = trimmed.substring(close + 1);
        final port = rest.startsWith(':')
            ? (int.tryParse(rest.substring(1)) ?? defaultPort)
            : defaultPort;
        return (host: host, port: port);
      }
    }
    final colon = trimmed.lastIndexOf(':');
    if (colon != -1) {
      final host = trimmed.substring(0, colon);
      final port = int.tryParse(trimmed.substring(colon + 1)) ?? defaultPort;
      return (host: host, port: port);
    }
    return (host: trimmed, port: defaultPort);
  }
}

/// Unified SOCKS5, SOCKS4a, HTTP, and Windows System Proxy manager.
class ProxyService {
  LocalSocksBridge? _socksBridge;

  int? get localSocksBridgePort => _socksBridge?.port;

  /// Parses proxy host/port/type from environment variables or Windows Registry.
  static Future<ProxyEntry?> detectSystemProxy() async {
    // 1. Check standard environment variables first.
    final env = Platform.environment;
    for (final key in const <String>[
      'HTTPS_PROXY',
      'https_proxy',
      'ALL_PROXY',
      'all_proxy',
      'HTTP_PROXY',
      'http_proxy',
    ]) {
      final val = env[key]?.trim();
      if (val != null && val.isNotEmpty) {
        final parsed = parseProxyUrl(val);
        if (parsed != null) return parsed;
      }
    }

    // 2. On Windows, read WinINET Internet Settings registry keys
    //    (used by v2rayN, Hiddify, Clash, Nekoray, Shadowsocks, etc.).
    if (Platform.isWindows) {
      try {
        final enableRes = await Process.run('reg', const <String>[
          'query',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
          '/v',
          'ProxyEnable',
        ]);
        if (enableRes.exitCode != 0) return null;
        final enableOut = enableRes.stdout.toString();
        if (!RegExp(r'ProxyEnable\s+REG_DWORD\s+0x0*1\b', caseSensitive: false)
            .hasMatch(enableOut)) {
          return null;
        }

        final serverRes = await Process.run('reg', const <String>[
          'query',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
          '/v',
          'ProxyServer',
        ]);
        if (serverRes.exitCode != 0) return null;
        final match = RegExp(
          r'ProxyServer\s+REG_SZ\s+(.+)',
          caseSensitive: false,
        ).firstMatch(serverRes.stdout.toString());
        if (match == null) return null;
        return parseWindowsProxyServer(match.group(1)!.trim());
      } catch (_) {
        return null;
      }
    }

    return null;
  }

  /// Parses a Windows `ProxyServer` registry value such as:
  /// - `127.0.0.1:10809`
  /// - `http=127.0.0.1:10809;https=127.0.0.1:10809;socks=127.0.0.1:10808`
  /// - `socks=127.0.0.1:10808`
  static ProxyEntry? parseWindowsProxyServer(String raw) {
    final clean = raw.trim();
    if (clean.isEmpty) return null;

    if (!clean.contains('=')) {
      return parseProxyUrl(clean.contains('://') ? clean : 'http://$clean');
    }

    final map = <String, String>{};
    for (final segment in clean.split(';')) {
      final eq = segment.indexOf('=');
      if (eq <= 0) continue;
      final scheme = segment.substring(0, eq).trim().toLowerCase();
      final val = segment.substring(eq + 1).trim();
      if (val.isNotEmpty) map[scheme] = val;
    }

    if (map.containsKey('https')) {
      return parseProxyUrl('http://${map['https']}');
    }
    if (map.containsKey('http')) {
      return parseProxyUrl('http://${map['http']}');
    }
    if (map.containsKey('socks')) {
      return parseProxyUrl('socks5://${map['socks']}');
    }
    if (map.containsKey('socks5')) {
      return parseProxyUrl('socks5://${map['socks5']}');
    }
    if (map.containsKey('socks4')) {
      return parseProxyUrl('socks4://${map['socks4']}');
    }
    return null;
  }

  /// Parses a proxy URI like `socks5://user:pass@127.0.0.1:10808`, `socks4://...`, or `http://...`.
  static ProxyEntry? parseProxyUrl(String raw) {
    final clean = raw.trim();
    if (clean.isEmpty) return null;
    final withScheme = clean.contains('://') ? clean : 'http://$clean';
    final uri = Uri.tryParse(withScheme);
    if (uri == null || uri.host.isEmpty) return null;

    final scheme = uri.scheme.toLowerCase();
    final type = (scheme == 'socks5' || scheme == 'socks5h' || scheme == 'socks')
        ? ProxyType.socks5
        : (scheme == 'socks4' || scheme == 'socks4a')
            ? ProxyType.socks4
            : ProxyType.http;
    final port = uri.hasPort
        ? uri.port
        : (type == ProxyType.http ? 8080 : 1080);
    if (port <= 0 || port > 65535) return null;

    var user = '';
    var pass = '';
    if (uri.userInfo.isNotEmpty) {
      final idx = uri.userInfo.indexOf(':');
      if (idx == -1) {
        user = Uri.decodeComponent(uri.userInfo);
      } else {
        user = Uri.decodeComponent(uri.userInfo.substring(0, idx));
        pass = Uri.decodeComponent(uri.userInfo.substring(idx + 1));
      }
    }

    return ProxyEntry(
      id: 'system',
      type: type,
      host: uri.host,
      port: port,
      username: user,
      password: pass,
    );
  }

  /// Configures a Dart [HttpClient] to route through [proxy] (or DIRECT if null).
  Future<void> configureHttpClient(HttpClient client, ProxyEntry? proxy) async {
    if (proxy == null) {
      client.findProxy = (_) => 'DIRECT';
      return;
    }

    if (proxy.type == ProxyType.http) {
      final host = proxy.host;
      final port = proxy.port;
      client.findProxy = (_) => 'PROXY $host:$port';
      if (proxy.username.isNotEmpty) {
        client.addProxyCredentials(
          host,
          port,
          '',
          HttpClientBasicCredentials(proxy.username, proxy.password),
        );
      }
      return;
    }

    // SOCKS5 or SOCKS4: route through our local loopback HTTP-to-SOCKS bridge.
    final bridgePort = await ensureSocksBridge(proxy);
    client.findProxy = (_) => 'PROXY 127.0.0.1:$bridgePort';
  }

  /// Ensures the local HTTP-to-SOCKS loopback bridge is running for [proxy].
  Future<int> ensureSocksBridge(ProxyEntry proxy) async {
    if (_socksBridge == null) {
      _socksBridge = LocalSocksBridge(proxy);
      return _socksBridge!.start();
    }
    _socksBridge!.updateUpstream(proxy);
    return _socksBridge!.start();
  }

  /// Opens a TCP tunnel to [targetHost]:[targetPort] via SOCKS5 or SOCKS4a.
  /// Returns both the writable [Socket] and the single-subscription continuation [Stream].
  static Future<({Socket socket, Stream<Uint8List> stream})> connectViaSocks(
    ProxyEntry proxy,
    String targetHost,
    int targetPort, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final socket = await Socket.connect(
      proxy.host,
      proxy.port,
      timeout: timeout,
    );
    try {
      final reader = _ByteReader(socket);
      if (proxy.type == ProxyType.socks5) {
        await _handshakeSocks5(socket, reader, proxy, targetHost, targetPort)
            .timeout(timeout);
      } else {
        await _handshakeSocks4a(socket, reader, proxy, targetHost, targetPort)
            .timeout(timeout);
      }
      return (socket: socket, stream: reader.restStream());
    } catch (_) {
      socket.destroy();
      rethrow;
    }
  }

  static Future<void> _handshakeSocks5(
    Socket socket,
    _ByteReader reader,
    ProxyEntry proxy,
    String targetHost,
    int targetPort,
  ) async {
    final hasAuth = proxy.username.isNotEmpty || proxy.password.isNotEmpty;
    // Greeting: VER=5, NMETHODS, METHODS
    socket.add(
      hasAuth
          ? Uint8List.fromList(<int>[0x05, 0x02, 0x00, 0x02])
          : Uint8List.fromList(<int>[0x05, 0x01, 0x00]),
    );
    await socket.flush();

    final methodReply = await reader.readExact(2);
    if (methodReply[0] != 0x05) {
      throw const SocketException('Invalid SOCKS5 server response.');
    }
    final chosenMethod = methodReply[1];
    if (chosenMethod == 0xFF) {
      throw const SocketException('SOCKS5 proxy rejected authentication methods.');
    }

    if (chosenMethod == 0x02) {
      // RFC 1929 Username/Password authentication
      final uBytes = utf8.encode(proxy.username);
      final pBytes = utf8.encode(proxy.password);
      final authReq = BytesBuilder()
        ..addByte(0x01)
        ..addByte(uBytes.length)
        ..add(uBytes)
        ..addByte(pBytes.length)
        ..add(pBytes);
      socket.add(authReq.takeBytes());
      await socket.flush();

      final authReply = await reader.readExact(2);
      if (authReply[1] != 0x00) {
        throw const SocketException('SOCKS5 username/password authentication failed.');
      }
    }

    // CONNECT request with ATYP=0x03 (domain name resolved remotely by proxy)
    final hostBytes = utf8.encode(targetHost);
    final req = BytesBuilder()
      ..add(<int>[0x05, 0x01, 0x00, 0x03, hostBytes.length])
      ..add(hostBytes)
      ..addByte((targetPort >> 8) & 0xFF)
      ..addByte(targetPort & 0xFF);
    socket.add(req.takeBytes());
    await socket.flush();

    final header = await reader.readExact(4);
    if (header[0] != 0x05 || header[1] != 0x00) {
      throw SocketException('SOCKS5 CONNECT failed (code 0x${header[1].toRadixString(16)}).');
    }
    final atyp = header[3];
    if (atyp == 0x01) {
      await reader.readExact(4 + 2); // IPv4 + port
    } else if (atyp == 0x03) {
      final lenByte = await reader.readExact(1);
      await reader.readExact(lenByte[0] + 2); // domain + port
    } else if (atyp == 0x04) {
      await reader.readExact(16 + 2); // IPv6 + port
    }
  }

  static Future<void> _handshakeSocks4a(
    Socket socket,
    _ByteReader reader,
    ProxyEntry proxy,
    String targetHost,
    int targetPort,
  ) async {
    final userBytes = utf8.encode(proxy.username);
    final hostBytes = utf8.encode(targetHost);
    // SOCKS4a: VER=4, CMD=1(CONNECT), PORT(2), DSTIP=0.0.0.1, USERID\0, HOST\0
    final req = BytesBuilder()
      ..add(<int>[
        0x04,
        0x01,
        (targetPort >> 8) & 0xFF,
        targetPort & 0xFF,
        0x00,
        0x00,
        0x00,
        0x01,
      ])
      ..add(userBytes)
      ..addByte(0x00)
      ..add(hostBytes)
      ..addByte(0x00);
    socket.add(req.takeBytes());
    await socket.flush();

    final reply = await reader.readExact(8);
    if (reply[1] != 0x5A) {
      throw SocketException(
        'SOCKS4a CONNECT rejected (code 0x${reply[1].toRadixString(16)}).',
      );
    }
  }

  /// Probes whether [proxy] can establish a tunnel to Telegram (`api.telegram.org:443`).
  static Future<ProxyCheckStatus> checkProxy(
    ProxyEntry proxy, {
    String testHost = 'api.telegram.org',
    int testPort = 443,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final sw = Stopwatch()..start();
    Socket? sock;
    try {
      if (proxy.type == ProxyType.socks5 || proxy.type == ProxyType.socks4) {
        final tunnel = await connectViaSocks(
          proxy,
          testHost,
          testPort,
          timeout: timeout,
        );
        sock = tunnel.socket;
      } else {
        sock = await Socket.connect(proxy.host, proxy.port, timeout: timeout);
        final buf = StringBuffer()
          ..write('CONNECT $testHost:$testPort HTTP/1.1\r\n')
          ..write('Host: $testHost:$testPort\r\n');
        if (proxy.username.isNotEmpty) {
          final cred = base64Encode(
            utf8.encode('${proxy.username}:${proxy.password}'),
          );
          buf.write('Proxy-Authorization: Basic $cred\r\n');
        }
        buf.write('\r\n');
        sock.add(utf8.encode(buf.toString()));
        await sock.flush();

        final reader = _ByteReader(sock);
        final resp = await reader.readHttpHeaders().timeout(timeout);
        final statusLine = resp.headerText.split('\r\n').first;
        if (!statusLine.contains(' 200')) {
          throw SocketException('HTTP proxy returned: $statusLine');
        }
      }
      sw.stop();
      return ProxyCheckStatus(
        state: ProxyCheckState.online,
        pingMs: sw.elapsedMilliseconds.clamp(1, 99999),
      );
    } catch (e) {
      return ProxyCheckStatus(
        state: ProxyCheckState.offline,
        error: e.toString(),
      );
    } finally {
      try {
        sock?.destroy();
      } catch (_) {}
    }
  }

  Future<void> dispose() async {
    await _socksBridge?.stop();
    _socksBridge = null;
  }
}
