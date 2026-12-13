import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/app_state.dart';
import '../models/drive_node.dart';
import 'index_store_service.dart';

/// Low-priority background Windows thumbnail & icon preloader.
///
/// Runs in an isolated PowerShell helper process invoking `IShellItemImageFactory`
/// so Windows populates its persistent `thumbcache`/`iconcache` without blocking
/// the main OryvexDrive WebDAV process.
class ThumbnailPreloader {
  static final RegExp supportedExtensions = RegExp(
    r'\.(jpe?g|png|gif|webp|bmp|heic|tiff?|mp4|mkv|mov|avi|wmv|webm|m4v|3gp|mp3|m4a|flac|wma|pdf|docx|xlsx|pptx|exe|epub|psd|svg)$',
    caseSensitive: false,
  );

  static const int _batchSize = 40;
  static const Duration _stallTimeout = Duration(minutes: 3);
  static const int _cacheValidityMs = 30 * 24 * 3600 * 1000;

  static const String _workerScript = r'''
param([string]$ListPath)
$ErrorActionPreference = 'Continue'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class OryvexThumbWorker {
  [StructLayout(LayoutKind.Sequential)] public struct SIZE { public int cx; public int cy; }
  [ComImport, Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
  interface IShellItemImageFactory { [PreserveSig] int GetImage(SIZE size, int flags, out IntPtr phbm); }
  [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
  static extern void SHCreateItemFromParsingName(string path, IntPtr pbc, [MarshalAs(UnmanagedType.LPStruct)] Guid riid, [MarshalAs(UnmanagedType.Interface)] out object ppv);
  [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr h);
  static int Fetch(IShellItemImageFactory f, int size, int flags) {
    IntPtr h; SIZE s = new SIZE(); s.cx = size; s.cy = size;
    int hr = f.GetImage(s, flags, out h);
    if (hr == 0 && h != IntPtr.Zero) DeleteObject(h);
    return hr;
  }
  public static int Generate(string p) {
    object o = null;
    try {
      SHCreateItemFromParsingName(p, IntPtr.Zero, new Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"), out o);
      IShellItemImageFactory f = (IShellItemImageFactory)o;
      if (Fetch(f, 256, 0x18) == 0 && Fetch(f, 96, 0x18) == 0) return 1;
      int hr = Fetch(f, 256, 0);
      Fetch(f, 96, 0);
      Fetch(f, 32, 0);
      return hr == 0 ? 2 : hr;
    } catch (Exception e) { return Marshal.GetHRForException(e); }
    finally { if (o != null) Marshal.ReleaseComObject(o); }
  }
}
"@
$files = [IO.File]::ReadAllLines($ListPath, [Text.Encoding]::UTF8)
for ($i = 0; $i -lt $files.Length; $i++) {
  [Console]::Out.WriteLine("A $i")
  [Console]::Out.Flush()
  $r = [OryvexThumbWorker]::Generate($files[$i])
  [Console]::Out.WriteLine("R $i $r")
  [Console]::Out.Flush()
}
[Console]::Out.WriteLine("DONE")
''';

  final String dataDir;
  final IndexStoreService index;
  final String? Function() getMountedLetter;
  final void Function(String msg) log;
  final void Function() onChange;

  final Map<String, int> _completed = <String, int>{};
  List<String> _priorityPaths = <String>[];
  bool _active = false;
  Process? _workerProcess;
  String? currentPath;
  int _doneCount = 0;
  int _totalCount = 0;

  Timer? _startTimer;
  Timer? _periodicTimer;
  Timer? _nextBatchTimer;

  ThumbnailPreloader({
    required this.dataDir,
    required this.index,
    required this.getMountedLetter,
    required this.log,
    required this.onChange,
  }) {
    _loadCompleted();
  }

  String get _stateFilePath => p.join(dataDir, 'thumbnails.json');
  String _nodeKey(DriveNode n) => '${n.path}|${n.mtime}|${n.size}';

  void _loadCompleted() {
    try {
      final file = File(_stateFilePath);
      if (!file.existsSync()) return;
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      for (final entry in decoded.entries) {
        final ts = (entry.value as num?)?.toInt() ?? 0;
        if (now - ts < _cacheValidityMs) {
          _completed[entry.key.toString()] = ts;
        }
      }
    } catch (_) {}
  }

  void _saveCompleted() {
    try {
      final file = File(_stateFilePath);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(jsonEncode(_completed));
    } catch (_) {}
  }

  void start({Duration initialDelay = const Duration(seconds: 45)}) {
    if (_active || !Platform.isWindows) return;
    _active = true;
    _startTimer?.cancel();
    _startTimer = Timer(initialDelay, () => unawaited(_runCycle()));
    _periodicTimer?.cancel();
    _periodicTimer = Timer.periodic(
      const Duration(minutes: 10),
      (_) => unawaited(_runCycle()),
    );
  }

  void stop() {
    _active = false;
    _startTimer?.cancel();
    _periodicTimer?.cancel();
    _nextBatchTimer?.cancel();
    _killWorker();
    _saveCompleted();
    onChange();
  }

  void _killWorker() {
    final proc = _workerProcess;
    _workerProcess = null;
    if (proc != null) {
      proc.kill();
      if (Platform.isWindows) {
        unawaited(
          Process.run('taskkill', <String>['/PID', proc.pid.toString(), '/T', '/F']),
        );
      }
    }
  }

  /// Prioritizes files in the folder the user just opened in Windows File Explorer.
  void prioritize(List<DriveNode> files) {
    if (!_active) return;
    final fresh = files
        .where(
          (n) =>
              n.isFile &&
              supportedExtensions.hasMatch(n.path) &&
              !_completed.containsKey(_nodeKey(n)),
        )
        .map((n) => n.path)
        .toList();
    if (fresh.isEmpty) return;

    final freshSet = fresh.toSet();
    _priorityPaths = <String>[
      ...fresh,
      ..._priorityPaths.where((path) => !freshSet.contains(path)),
    ].take(500).toList();

    if (_workerProcess == null) {
      _startTimer?.cancel();
      _startTimer = Timer(const Duration(seconds: 3), () => unawaited(_runCycle()));
    }
  }

  List<DriveNode> _selectBatch() {
    final allSupported = index.allNodes
        .where(
          (n) =>
              n.isFile &&
              n.size > 0 &&
              supportedExtensions.hasMatch(n.path),
        )
        .toList();
    final pending = allSupported
        .where((n) => !_completed.containsKey(_nodeKey(n)))
        .toList();

    _doneCount = allSupported.length - pending.length;
    _totalCount = allSupported.length;

    final byPath = <String, DriveNode>{for (final n in pending) n.path: n};
    final batch = <DriveNode>[];

    for (final path in _priorityPaths) {
      final node = byPath.remove(path);
      if (node != null) {
        batch.add(node);
        if (batch.length >= _batchSize) break;
      }
    }
    _priorityPaths =
        _priorityPaths.where((path) => byPath.containsKey(path)).toList();

    if (batch.length < _batchSize) {
      final remaining = byPath.values.toList()
        ..sort((a, b) => b.mtime.compareTo(a.mtime));
      batch.addAll(remaining.take(_batchSize - batch.length));
    }
    return batch;
  }

  Future<void> _runCycle() async {
    if (!_active || _workerProcess != null || !Platform.isWindows) return;
    final letter = getMountedLetter();
    if (letter == null) return;

    final batch = _selectBatch();
    onChange();
    if (batch.isEmpty) return;

    final scriptFile = File(p.join(dataDir, 'thumbnail_worker.ps1'));
    final listFile = File(p.join(dataDir, 'thumbnail_batch.txt'));
    try {
      await scriptFile.writeAsString(_workerScript, encoding: ascii);
      final lines = batch
          .map((n) => '$letter:${n.path.replaceAll('/', '\\')}')
          .join('\r\n');
      await listFile.writeAsString(lines, encoding: utf8);
    } catch (e) {
      log('Thumbnails: failed to prepare worker batch: $e');
      return;
    }

    final psExe = p.join(
      Platform.environment['SystemRoot'] ?? r'C:\Windows',
      'System32',
      'WindowsPowerShell',
      'v1.0',
      'powershell.exe',
    );

    final proc = await Process.start(psExe, <String>[
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-File',
      scriptFile.path,
      '-ListPath',
      listFile.path,
    ]);
    _workerProcess = proc;

    var lastActivity = DateTime.now();
    var currentIdx = -1;

    void markDone(int idx) {
      if (idx >= 0 && idx < batch.length) {
        _completed[_nodeKey(batch[idx])] =
            DateTime.now().millisecondsSinceEpoch;
        _doneCount++;
      }
    }

    proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      lastActivity = DateTime.now();
      final activeMatch = RegExp(r'^A (\d+)').firstMatch(line);
      if (activeMatch != null) {
        currentIdx = int.parse(activeMatch.group(1)!);
        currentPath =
            currentIdx < batch.length ? batch[currentIdx].path : null;
        return;
      }
      final resultMatch = RegExp(r'^R (\d+)').firstMatch(line);
      if (resultMatch != null) {
        markDone(int.parse(resultMatch.group(1)!));
        onChange();
      }
    });

    final watchdog = Timer.periodic(const Duration(seconds: 10), (t) {
      if (DateTime.now().difference(lastActivity) <= _stallTimeout) return;
      t.cancel();
      final idx = currentIdx < 0 ? 0 : currentIdx;
      log(
        'Thumbnails: skipping slow file ${idx < batch.length ? batch[idx].path : '?'}',
      );
      markDone(idx);
      _killWorker();
    });

    await proc.exitCode;
    watchdog.cancel();
    if (_workerProcess == proc) _workerProcess = null;
    currentPath = null;
    _saveCompleted();
    onChange();

    if (_active && getMountedLetter() != null) {
      _nextBatchTimer?.cancel();
      _nextBatchTimer = Timer(
        const Duration(milliseconds: 1500),
        () => unawaited(_runCycle()),
      );
    }
  }

  ThumbnailPreloadInfo info({required bool enabled}) => ThumbnailPreloadInfo(
        enabled: enabled,
        active: _active,
        running: _workerProcess != null,
        done: _doneCount,
        total: _totalCount,
        currentPath: currentPath,
      );
}
