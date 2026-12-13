import 'package:flutter/material.dart';

import '../core/app_info.dart';
import '../models/sync_config.dart';
import '../services/engine_controller.dart';
import '../theme/app_theme.dart';

/// Sync dashboard: chat file importer, schedule, Folders = Private Channels, and Multi-PC merge.
class SyncScreen extends StatefulWidget {
  final EngineController controller;

  const SyncScreen({super.key, required this.controller});

  @override
  State<SyncScreen> createState() => _SyncScreenState();
}

class _SyncScreenState extends State<SyncScreen> {
  List<SyncChatItem>? _chats;
  bool _loadingChats = false;
  final _searchCtrl = TextEditingController();
  late bool _autoSync;
  late String _scheduleMode;
  late int _intervalMinutes;
  late TextEditingController _dailyTimeCtrl;

  static const List<int> _intervals = <int>[5, 15, 30, 60, 120, 360, 720, 1440];

  @override
  void initState() {
    super.initState();
    final sy = widget.controller.state.sync;
    _autoSync = sy.autoSync;
    _scheduleMode = sy.scheduleMode;
    _intervalMinutes = _intervals.contains(sy.intervalMinutes)
        ? sy.intervalMinutes
        : 15;
    _dailyTimeCtrl = TextEditingController(text: sy.dailyTime);
    _loadChats();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _dailyTimeCtrl.dispose();
    super.dispose();
  }

  void _toast(String msg, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(msg),
        backgroundColor: error ? AppTheme.danger : AppTheme.bgElevated,
      ),
    );
  }

  Future<void> _loadChats() async {
    setState(() => _loadingChats = true);
    try {
      final list = await widget.controller.fetchSyncableChats();
      if (mounted) setState(() => _chats = list);
    } catch (e) {
      _toast('Could not load chats: $e', error: true);
    } finally {
      if (mounted) setState(() => _loadingChats = false);
    }
  }

  String _formatTimestamp(int? ms) {
    if (ms == null || ms <= 0) return 'Never';
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')} $hh:$mm';
  }

  String _intervalLabel(int minutes) {
    if (minutes < 60) return '$minutes minutes';
    if (minutes == 60) return '1 hour';
    if (minutes == 1440) return 'Once a day';
    return '${minutes ~/ 60} hours';
  }

  @override
  Widget build(BuildContext context) {
    final sy = widget.controller.state.sync;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                'Sync & Channels',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              const Text(
                'Import files from Telegram chats into \\Telegram\\<Chat>\\<Category> without re-uploading, and keep root folders linked two-way to private channels.',
                style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
              ),
              const SizedBox(height: 20),
              _buildSyncScheduleCard(sy),
              const SizedBox(height: 16),
              _buildChannelFoldersCard(sy.channelFolders),
              const SizedBox(height: 16),
              _buildChatsPickerCard(),
              const SizedBox(height: 16),
              _buildMultiPcCard(),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSyncScheduleCard(SyncStatusSnapshot sy) {
    final statusText = sy.running
        ? (sy.progress != null
            ? 'Syncing "${sy.progress!.chatTitle}" — ${sy.progress!.scanned} scanned, ${sy.progress!.imported} new'
            : 'Syncing...')
        : (sy.lastSyncMs != null
            ? 'Last sync: ${_formatTimestamp(sy.lastSyncMs)}  •  ${sy.selectedChatsCount} chat(s) selected'
            : '${sy.selectedChatsCount} chat(s) selected. Click Sync Now to import files.');

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Row(
              children: <Widget>[
                Icon(Icons.sync_rounded, color: AppTheme.cyanBright, size: 19),
                SizedBox(width: 8),
                Text(
                  'Chat File Importer & Schedule',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              '${AppInfo.appName}\\Telegram\\<Chat Name>\\Photos | Videos | Music | Documents | Programs | Archives | Other',
              style: TextStyle(
                fontFamily: AppTheme.monoFont,
                fontSize: 12,
                color: AppTheme.cyanBright,
              ),
            ),
            const SizedBox(height: 10),
            Text(
              statusText,
              style: const TextStyle(fontSize: 13, color: AppTheme.textPrimary),
            ),
            if (sy.running) ...<Widget>[
              const SizedBox(height: 10),
              const LinearProgressIndicator(
                color: AppTheme.cyanPrimary,
                backgroundColor: AppTheme.bgElevated,
              ),
            ],
            const SizedBox(height: 14),
            FilledButton.icon(
              onPressed: sy.running
                  ? null
                  : () async {
                      if (_chats != null) {
                        widget.controller.saveSyncSettings(chats: _chats);
                      }
                      try {
                        final count = await widget.controller.runSyncNow();
                        _toast('Sync complete: $count new file(s) imported.');
                      } catch (e) {
                        _toast('Sync failed: $e', error: true);
                      }
                    },
              icon: const Icon(Icons.sync_rounded, size: 17),
              label: const Text('Sync Now'),
            ),
            const SizedBox(height: 18),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text(
                'Sync automatically in the background',
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                sy.autoSync && sy.nextSyncMs != null
                    ? 'Next scheduled sync: ${_formatTimestamp(sy.nextSyncMs)}'
                    : 'Automatic sync is disabled.',
                style: const TextStyle(fontSize: 12, color: AppTheme.textMuted),
              ),
              value: _autoSync,
              onChanged: (v) {
                setState(() => _autoSync = v);
                widget.controller.saveSyncSettings(autoSync: v);
              },
            ),
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Expanded(
                  child: DropdownButtonFormField<String>(
                    value: _scheduleMode,
                    decoration: const InputDecoration(labelText: 'Mode'),
                    dropdownColor: AppTheme.bgElevated,
                    items: const <DropdownMenuItem<String>>[
                      DropdownMenuItem(value: 'interval', child: Text('Every interval')),
                      DropdownMenuItem(value: 'daily', child: Text('Daily at a specific time')),
                    ],
                    onChanged: (v) {
                      if (v != null) setState(() => _scheduleMode = v);
                    },
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _scheduleMode == 'interval'
                      ? DropdownButtonFormField<int>(
                          value: _intervalMinutes,
                          decoration: const InputDecoration(labelText: 'Interval'),
                          dropdownColor: AppTheme.bgElevated,
                          items: _intervals
                              .map(
                                (m) => DropdownMenuItem<int>(
                                  value: m,
                                  child: Text(_intervalLabel(m)),
                                ),
                              )
                              .toList(),
                          onChanged: (v) {
                            if (v != null) setState(() => _intervalMinutes = v);
                          },
                        )
                      : TextField(
                          controller: _dailyTimeCtrl,
                          decoration: const InputDecoration(
                            labelText: 'Daily Time (HH:mm)',
                            hintText: '03:00',
                          ),
                        ),
                ),
                const SizedBox(width: 12),
                OutlinedButton(
                  onPressed: () {
                    widget.controller.saveSyncSettings(
                      autoSync: _autoSync,
                      scheduleMode: _scheduleMode,
                      intervalMinutes: _intervalMinutes,
                      dailyTime: _dailyTimeCtrl.text.trim(),
                    );
                    _toast('Sync schedule saved.');
                  },
                  child: const Text('Save Schedule'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildChannelFoldersCard(List<ChannelFolderInfo> folders) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Row(
              children: <Widget>[
                Icon(Icons.folder_special_outlined, color: AppTheme.cyanBright, size: 19),
                SizedBox(width: 8),
                Text(
                  'Folders = Private Channels',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'Every root folder you create outside \\Telegram becomes a private Telegram channel. Deleting a folder locally keeps the channel intact on Telegram so you can restore it anytime.',
              style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 14),
            if (folders.isEmpty)
              const Text(
                'No linked channel folders yet. Create a folder in the drive or a private channel on Telegram.',
                style: TextStyle(fontSize: 13, color: AppTheme.textMuted),
              )
            else
              ...folders.map(
                (f) => Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: AppTheme.bgElevated,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppTheme.borderSubtle),
                  ),
                  child: Row(
                    children: <Widget>[
                      const Icon(Icons.folder_outlined, size: 18, color: AppTheme.cyanPrimary),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              f.path.substring(1),
                              style: const TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              f.deletedOnTelegram
                                  ? 'Channel deleted on Telegram'
                                  : f.removedFromDrive
                                      ? 'Removed from drive (channel still on Telegram)'
                                      : '${f.fileCount} file(s)  •  Two-way synced',
                              style: const TextStyle(
                                fontSize: 11.5,
                                color: AppTheme.textMuted,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (f.removedFromDrive && !f.deletedOnTelegram)
                        OutlinedButton(
                          onPressed: () {
                            widget.controller.reactivateChannelFolder(f.key);
                            _toast('Folder "${f.title}" restored to the drive.');
                          },
                          child: const Text('Bring Back'),
                        ),
                      if (f.removedFromDrive || f.deletedOnTelegram) ...<Widget>[
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed: () {
                            widget.controller.forgetChannelFolder(f.key);
                            _toast('Removed "${f.title}" from list.');
                          },
                          child: const Text('Forget'),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildChatsPickerCard() {
    final query = _searchCtrl.text.trim().toLowerCase();
    final visible = (_chats ?? const <SyncChatItem>[])
        .where((c) => query.isEmpty || c.title.toLowerCase().contains(query))
        .toList();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                const Icon(Icons.forum_outlined, color: AppTheme.cyanBright, size: 19),
                const SizedBox(width: 8),
                const Text(
                  'Chats to Sync',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
                const Spacer(),
                IconButton(
                  tooltip: 'Refresh chats',
                  onPressed: _loadingChats ? null : _loadChats,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _searchCtrl,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      hintText: 'Filter chats...',
                      prefixIcon: Icon(Icons.search_rounded, size: 18),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                OutlinedButton(
                  onPressed: _chats == null
                      ? null
                      : () {
                          setState(() {
                            for (final c in _chats!) {
                              c.enabled = c.kind == 'saved' || c.isCreator;
                            }
                          });
                        },
                  child: const Text('Only Mine'),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: _chats == null
                      ? null
                      : () {
                          setState(() {
                            for (final c in _chats!) {
                              c.enabled = false;
                            }
                          });
                        },
                  child: const Text('Uncheck All'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (_loadingChats)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 16),
                child: Center(
                  child: CircularProgressIndicator(color: AppTheme.cyanPrimary),
                ),
              )
            else if (visible.isEmpty)
              const Text(
                'No chats matched your filter.',
                style: TextStyle(fontSize: 13, color: AppTheme.textMuted),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: visible.length,
                  itemBuilder: (context, idx) {
                    final c = visible[idx];
                    return CheckboxListTile(
                      dense: true,
                      value: c.enabled,
                      onChanged: (v) => setState(() => c.enabled = v ?? false),
                      title: Text(c.title, style: const TextStyle(fontSize: 13)),
                      subtitle: Text(
                        '${c.kind.toUpperCase()}${c.alreadySynced ? '  •  Synced' : ''}',
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppTheme.textMuted,
                        ),
                      ),
                    );
                  },
                ),
              ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _chats == null
                  ? null
                  : () {
                      widget.controller.saveSyncSettings(chats: _chats);
                      _toast('Chat selection saved.');
                    },
              child: const Text('Save Selection'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMultiPcCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          children: <Widget>[
            const Icon(Icons.devices_rounded, color: AppTheme.cyanBright, size: 22),
            const SizedBox(width: 14),
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    'Multi-PC 3-Way Index Merge',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                  SizedBox(height: 4),
                  Text(
                    'Sign in with the same Telegram account on another PC. Changes automatically merge via 3-way reconciliation with 30-day deletion tombstones.',
                    style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton.icon(
              onPressed: () async {
                try {
                  final updated = await widget.controller.checkRemoteChanges();
                  _toast(
                    updated
                        ? 'Remote changes from another PC were applied.'
                        : 'Your index is already up to date.',
                  );
                } catch (e) {
                  _toast('Failed to check remote changes: $e', error: true);
                }
              },
              icon: const Icon(Icons.cloud_sync_outlined, size: 17),
              label: const Text('Check Now'),
            ),
          ],
        ),
      ),
    );
  }
}
