import 'dart:async';

/// Cooperative pause / resume / cancel controller for an active transfer.
class TransferControl {
  bool _paused = false;
  bool _cancelled = false;
  Completer<void>? _resumeCompleter;
  final List<void Function()> _onCancelCallbacks = <void Function()>[];

  bool get isPaused => _paused;
  bool get isCancelled => _cancelled;

  void pause() {
    if (_cancelled || _paused) return;
    _paused = true;
    _resumeCompleter ??= Completer<void>();
  }

  void resume() {
    if (!_paused) return;
    _paused = false;
    final c = _resumeCompleter;
    _resumeCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _paused = false;
    final c = _resumeCompleter;
    _resumeCompleter = null;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
    for (final cb in List<void Function()>.from(_onCancelCallbacks)) {
      try {
        cb();
      } catch (_) {}
    }
    _onCancelCallbacks.clear();
  }

  void onCancel(void Function() callback) {
    if (_cancelled) {
      callback();
    } else {
      _onCancelCallbacks.add(callback);
    }
  }

  /// Suspends execution while paused and throws [TransferCancelledException] if cancelled.
  Future<void> checkpoint() async {
    if (_cancelled) throw const TransferCancelledException();
    final waiter = _resumeCompleter;
    if (_paused && waiter != null) {
      await waiter.future;
    }
    if (_cancelled) throw const TransferCancelledException();
  }
}

/// Thrown when the user cancels an active upload or download transfer.
class TransferCancelledException implements Exception {
  const TransferCancelledException();

  @override
  String toString() => 'Transfer cancelled by user.';
}

/// Represents an active upload or download transfer shown in the Drive dashboard.
class TransferItem {
  final String id;
  final String type; // 'uploading' | 'downloading'
  final String name;
  int done;
  final int total;
  final int startedAtMs;
  int lastNotifiedMs;
  bool paused;
  bool cancelled;
  double speedBytesPerSec;
  String? statusLabel;
  final bool canControl;

  TransferItem({
    required this.id,
    required this.type,
    required this.name,
    this.done = 0,
    required this.total,
    required this.startedAtMs,
    this.lastNotifiedMs = 0,
    this.paused = false,
    this.cancelled = false,
    this.speedBytesPerSec = 0,
    this.statusLabel,
    this.canControl = true,
  });

  double get progress =>
      total > 0 ? (done / total).clamp(0.0, 1.0) : 0.0;
}
