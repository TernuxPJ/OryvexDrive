import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Rolling file logger (`oryvexdrive.log`) with live broadcast stream for the UI.
class AppLogger {
  static const int maxInMemoryLines = 400;
  static const int maxFileBytes = 5 * 1024 * 1024; // 5 MB rolling cap

  final String? logFilePath;
  final Queue<String> _lines = Queue<String>();
  final StreamController<String> _controller =
      StreamController<String>.broadcast();

  AppLogger({String? dataDir})
      : logFilePath = dataDir != null ? p.join(dataDir, 'oryvexdrive.log') : null;

  List<String> get lines => List<String>.unmodifiable(_lines);
  Stream<String> get stream => _controller.stream;

  void log(String message, [String level = 'INFO']) {
    final now = DateTime.now();
    final hh = now.hour.toString().padLeft(2, '0');
    final mm = now.minute.toString().padLeft(2, '0');
    final ss = now.second.toString().padLeft(2, '0');
    final formatted = '[$hh:$mm:$ss] [$level] $message';

    _lines.addLast(formatted);
    while (_lines.length > maxInMemoryLines) {
      _lines.removeFirst();
    }

    if (!_controller.isClosed) {
      _controller.add(formatted);
    }

    _appendToFile(formatted);
  }

  void info(String message) => log(message, 'INFO');
  void warn(String message) => log(message, 'WARN');
  void error(String message) => log(message, 'ERROR');

  void _appendToFile(String line) {
    final target = logFilePath;
    if (target == null) return;
    try {
      final file = File(target);
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      if (file.existsSync() && file.lengthSync() > maxFileBytes) {
        final backup = File('$target.1');
        if (backup.existsSync()) backup.deleteSync();
        file.renameSync(backup.path);
      }
      file.writeAsStringSync('$line\n', mode: FileMode.append);
    } catch (_) {
      // Never crash the app because of log I/O failures.
    }
  }

  void clear() {
    _lines.clear();
  }

  void dispose() {
    _controller.close();
  }
}
