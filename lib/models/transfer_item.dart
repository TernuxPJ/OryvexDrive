/// Represents an active upload or download transfer shown in the Drive dashboard.
class TransferItem {
  final String id;
  final String type; // 'uploading' | 'downloading'
  final String name;
  int done;
  final int total;
  final int startedAtMs;
  int lastNotifiedMs;

  TransferItem({
    required this.id,
    required this.type,
    required this.name,
    this.done = 0,
    required this.total,
    required this.startedAtMs,
    this.lastNotifiedMs = 0,
  });

  double get progress =>
      total > 0 ? (done / total).clamp(0.0, 1.0) : 0.0;
}
