import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/app_info.dart';
import '../models/app_state.dart';

/// Result of pruning stale non-dirty rclone VFS cache directories.
class CachePruneResult {
  final int deletedFolders;
  final int freedBytes;
  final int keptDirtyFolders;

  const CachePruneResult({
    this.deletedFolders = 0,
    this.freedBytes = 0,
    this.keptDirtyFolders = 0,
  });
}

/// Mounts the local OryvexDrive WebDAV server as a Windows drive letter.
///
/// Primary mode: `rclone.exe` + WinFsp (unlimited file size, Direct upload or Disk Cache).
/// Fallback mode: Windows native `net use` (50 MB per-file limit) when WinFsp is missing.
class MountService {
  final String rclonePath;
  String cacheDir;
  final void Function(String msg) log;
  void Function(int exitCode)? onUnexpectedExit;

  Process? _rcloneProcess;
  String? activeMode; // 'rclone' | 'netuse'
  String? activeLetter;

  MountService({
    required this.rclonePath,
    required this.cacheDir,
    required this.log,
  });

  static bool isWinFspInstalled() {
    if (!Platform.isWindows) return false;
    const candidates = <String>[
      r'C:\Program Files (x86)\WinFsp\bin\winfsp-x64.dll',
      r'C:\Program Files\WinFsp\bin\winfsp-x64.dll',
    ];
    return candidates.any((path) => File(path).existsSync());
  }

  /// Resolves the bundled `rclone.exe` binary path.
  static String locateRclonePath() {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final candidates = <String>[
      p.join(exeDir, 'rclone.exe'),
      p.join(exeDir, 'vendor', 'rclone.exe'),
      p.join(Directory.current.path, 'vendor', 'rclone.exe'),
    ];
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    return candidates.first;
  }

  /// Resolves the bundled `winfsp.msi` installer path.
  static String? locateWinFspInstaller() {
    final exeDir = p.dirname(Platform.resolvedExecutable);
    final candidates = <String>[
      p.join(exeDir, 'winfsp.msi'),
      p.join(exeDir, 'vendor', 'winfsp.msi'),
      p.join(Directory.current.path, 'vendor', 'winfsp.msi'),
    ];
    for (final c in candidates) {
      if (File(c).existsSync()) return c;
    }
    return null;
  }

  bool get hasRclone => File(rclonePath).existsSync();

  /// Deadlock-safe async check for whether a Windows drive letter is currently occupied.
  ///
  /// IMPORTANT: Never call synchronous filesystem APIs (`*Sync`) on mounted drive letters
  /// inside this process, because this process itself serves the mounted WebDAV drive.
  static Future<bool> driveExists(String letter) async {
    if (!Platform.isWindows) return false;
    try {
      return await Directory('$letter:\\')
          .exists()
          .timeout(const Duration(seconds: 3), onTimeout: () => true);
    } catch (_) {
      return true;
    }
  }

  /// Returns all available drive letters from `D:` to `Z:`.
  static Future<List<String>> listFreeLetters({String? exclude}) async {
    final all = List<String>.generate(23, (i) => String.fromCharCode(68 + i));
    final checks = await Future.wait(
      all.map((l) async => l == exclude ? true : await driveExists(l)),
    );
    final free = <String>[];
    for (var i = 0; i < all.length; i++) {
      if (!checks[i]) free.add(all[i]);
    }
    return free;
  }

  /// Deletes stale rclone VFS cache directories that have no pending `"Dirty": true` uploads.
  static Future<CachePruneResult> pruneStaleCache(
    String rootCacheDir, {
    String? keepFolderName,
  }) async {
    var deleted = 0;
    var freed = 0;
    var kept = 0;

    final vfsDataDir = Directory(p.join(rootCacheDir, 'vfs'));
    final vfsMetaDir = Directory(p.join(rootCacheDir, 'vfsMeta'));
    if (!await vfsDataDir.exists()) {
      return const CachePruneResult();
    }

    await for (final entity in vfsDataDir.list()) {
      if (entity is! Directory) continue;
      final folderName = p.basename(entity.path);
      if (keepFolderName != null && folderName == keepFolderName) continue;

      final metaFolder = Directory(p.join(vfsMetaDir.path, folderName));
      if (await _hasDirtyUpload(metaFolder)) {
        kept++;
        continue;
      }

      freed += await _directorySize(entity);
      await entity.delete(recursive: true).catchError((_) => entity);
      if (await metaFolder.exists()) {
        await metaFolder.delete(recursive: true).catchError((_) => metaFolder);
      }
      deleted++;
    }

    return CachePruneResult(
      deletedFolders: deleted,
      freedBytes: freed,
      keptDirtyFolders: kept,
    );
  }

  static Future<bool> _hasDirtyUpload(Directory metaDir) async {
    if (!await metaDir.exists()) return false;
    try {
      await for (final entity in metaDir.list(recursive: true)) {
        if (entity is! File) continue;
        final text = await entity.readAsString().catchError((_) => '');
        if (RegExp(r'"Dirty"\s*:\s*true').hasMatch(text)) return true;
      }
    } catch (_) {}
    return false;
  }

  static Future<int> _directorySize(Directory dir) async {
    var total = 0;
    try {
      await for (final entity in dir.list(recursive: true)) {
        if (entity is File) {
          total += await entity.length().catchError((_) => 0);
        }
      }
    } catch (_) {}
    return total;
  }

  /// Launches the bundled `winfsp.msi` installer via `msiexec`.
  Future<bool> installWinFsp() async {
    final msiPath = locateWinFspInstaller();
    if (msiPath == null) {
      throw StateError(
        'winfsp.msi was not found in the application directory. Download WinFsp from https://winfsp.dev.',
      );
    }
    log('Launching WinFsp installer: $msiPath');
    final result = await Process.run(
      'msiexec',
      <String>['/i', msiPath, '/passive'],
      runInShell: false,
    );
    return result.exitCode == 0 && isWinFspInstalled();
  }

  Future<MountInfo> mount({
    required String letter,
    required int port,
    required String bearerToken,
    String label = AppInfo.appName,
    int cacheSizeGb = 10,
    bool useDiskCache = false,
  }) async {
    final cleanLetter = letter.replaceAll(RegExp(r'[^A-Za-z]'), '').toUpperCase();
    final driveLetter = cleanLetter.isNotEmpty ? cleanLetter[0] : 'T';

    if (await driveExists(driveLetter)) {
      throw StateError(
        'Drive $driveLetter: is already in use. Choose another drive letter.',
      );
    }

    if (hasRclone && isWinFspInstalled()) {
      return _mountRclone(
        letter: driveLetter,
        port: port,
        bearerToken: bearerToken,
        label: label,
        cacheSizeGb: cacheSizeGb,
        useDiskCache: useDiskCache,
      );
    }

    if (!isWinFspInstalled()) {
      log(
        'WinFsp is not installed — falling back to Windows native WebDAV (50 MB per-file limit).',
      );
    }
    return _mountNetUse(letter: driveLetter, port: port);
  }

  Future<MountInfo> _mountRclone({
    required String letter,
    required int port,
    required String bearerToken,
    required String label,
    required int cacheSizeGb,
    required bool useDiskCache,
  }) async {
    final cacheRoot = Directory(cacheDir);
    if (!await cacheRoot.exists()) {
      await cacheRoot.create(recursive: true);
    }

    final tmpRclone = Directory(p.join(cacheDir, 'tmp'));
    if (!await tmpRclone.exists()) {
      await tmpRclone.create(recursive: true);
    }

    final emptyConf = File(p.join(cacheDir, 'rclone-empty.conf'));
    if (!await emptyConf.exists()) {
      await emptyConf.writeAsString('');
    }

    final args = <String>[
      'mount',
      ':webdav:',
      '$letter:',
      '--webdav-url=http://127.0.0.1:$port/',
      '--webdav-bearer-token=$bearerToken',
      '--webdav-vendor=other',
      '--temp-dir=${tmpRclone.path}',
      if (useDiskCache) ...<String>[
        '--vfs-cache-mode=full',
        '--vfs-cache-max-size=${cacheSizeGb}G',
        '--vfs-cache-max-age=168h',
        '--vfs-write-back=2s',
        '--vfs-fast-fingerprint',
      ] else
        '--vfs-cache-mode=off',
      '--vfs-read-chunk-size=8M',
      '--vfs-read-chunk-size-limit=64M',
      '--buffer-size=8M',
      '--dir-cache-time=30s',
      '--attr-timeout=5s',
      '--poll-interval=0',
      '--timeout=2h',
      '--contimeout=30s',
      '--low-level-retries=20',
      '--transfers=4',
      '--cache-dir=$cacheDir',
      '--volname=$label',
      '-o',
      'FileSystemName=$label',
      '--log-level=NOTICE',
      '--no-checksum',
      '--config=${emptyConf.path}',
    ];

    log(
      'Mounting with rclone at $letter: (${useDiskCache ? 'disk cache mode' : 'direct upload, zero local disk usage'})',
    );

    final proc = await Process.start(
      rclonePath,
      args,
      environment: <String, String>{
        ...Platform.environment,
        'TMPDIR': tmpRclone.path,
        'TEMP': tmpRclone.path,
        'TMP': tmpRclone.path,
      },
    );
    _rcloneProcess = proc;

    var lastError = '';
    var exited = false;
    final noisePattern = RegExp(
      r"can't change size without --vfs-cache-mode|is recommended for this remote|symlinks not supported|have no hashes in common",
      caseSensitive: false,
    );

    void handleLine(String line) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || noisePattern.hasMatch(trimmed)) return;
      lastError = trimmed;
      log('[rclone] $trimmed');
    }

    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(handleLine);
    proc.stderr
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(handleLine);

    unawaited(
      proc.exitCode.then((code) {
        exited = true;
        log('rclone exited with code $code');
        if (_rcloneProcess == proc) {
          _rcloneProcess = null;
          activeMode = null;
          activeLetter = null;
          onUnexpectedExit?.call(code);
        }
      }),
    );

    for (var i = 0; i < 60; i++) {
      if (exited) {
        throw StateError('rclone failed to mount drive $letter:: $lastError');
      }
      if (await driveExists(letter)) {
        activeMode = 'rclone';
        activeLetter = letter;
        return MountInfo(letter: letter, mode: 'rclone');
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }

    await unmount();
    throw StateError('Timed out waiting for drive $letter: to appear. $lastError');
  }

  Future<MountInfo> _mountNetUse({
    required String letter,
    required int port,
  }) async {
    await Process.run('sc', <String>['start', 'WebClient']);
    final res = await Process.run(
      'net',
      <String>['use', '$letter:', 'http://127.0.0.1:$port/', '/persistent:no'],
    );
    if (res.exitCode != 0) {
      throw StateError(
        'Native Windows mount failed (net use): ${res.stderr.toString().trim()}',
      );
    }
    activeMode = 'netuse';
    activeLetter = letter;
    return MountInfo(letter: letter, mode: 'netuse');
  }

  Future<void> unmount() async {
    final letter = activeLetter;
    if (activeMode == 'netuse' && letter != null) {
      await Process.run('net', <String>['use', '$letter:', '/delete', '/y']);
    }
    final proc = _rcloneProcess;
    _rcloneProcess = null;
    if (proc != null) {
      proc.kill();
      if (Platform.isWindows) {
        await Process.run(
          'taskkill',
          <String>['/PID', proc.pid.toString(), '/T', '/F'],
        );
      }
    }
    activeMode = null;
    activeLetter = null;
  }
}
