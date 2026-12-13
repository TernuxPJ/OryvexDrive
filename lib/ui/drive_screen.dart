import 'package:flutter/material.dart';

import '../core/app_info.dart';
import '../models/app_state.dart';
import '../models/transfer_item.dart';
import '../services/engine_controller.dart';
import '../theme/app_theme.dart';

/// Main dashboard displaying mounted drive status, letter selector, stats, live transfers, and WinFsp status.
class DriveScreen extends StatefulWidget {
  final EngineController controller;

  const DriveScreen({super.key, required this.controller});

  @override
  State<DriveScreen> createState() => _DriveScreenState();
}

class _DriveScreenState extends State<DriveScreen> {
  String? _selectedLetter;
  bool _busy = false;

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? AppTheme.danger : AppTheme.bgElevated,
      ),
    );
  }

  Future<void> _mount(String letter) async {
    setState(() => _busy = true);
    try {
      await widget.controller.mountDrive(letter);
      _showSnack('Drive $letter: mounted successfully.');
    } catch (e) {
      _showSnack(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _unmount() async {
    setState(() => _busy = true);
    try {
      await widget.controller.unmountDrive();
      _showSnack('Drive unmounted.');
    } catch (e) {
      _showSnack(e.toString(), isError: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.controller.state;
    final mounted = state.mounted;

    final letters = <String>{
      if (mounted != null) mounted.letter,
      ...state.freeLetters,
    }.toList()
      ..sort();

    final currentLetter = mounted != null
        ? mounted.letter
        : (letters.contains(_selectedLetter)
            ? _selectedLetter!
            : (letters.contains(state.selectedLetter)
                ? state.selectedLetter
                : (letters.isNotEmpty ? letters.last : 'T')));

    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              _buildHeroDriveCard(state, mounted, letters, currentLetter),
              const SizedBox(height: 18),
              _buildStatsGrid(state, mounted),
              const SizedBox(height: 18),
              _buildTransfersCard(state.activeTransfers),
              if (!state.winfspInstalled) ...<Widget>[
                const SizedBox(height: 18),
                _buildWinFspNotice(),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHeroDriveCard(
    AppState state,
    MountInfo? mounted,
    List<String> letters,
    String currentLetter,
  ) {
    final isMounted = mounted != null;
    return Container(
      padding: const EdgeInsets.all(24),
      decoration: BoxDecoration(
        color: AppTheme.bgSurface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: isMounted
              ? AppTheme.cyanPrimary.withValues(alpha: 0.6)
              : AppTheme.borderSubtle,
          width: isMounted ? 1.4 : 1,
        ),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 68,
            height: 68,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AppTheme.bgElevated,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: AppTheme.borderSubtle),
            ),
            child: Image.asset('assets/icon.png'),
          ),
          const SizedBox(width: 20),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Text(
                      isMounted
                          ? '${AppInfo.appName} (${mounted.letter}:)'
                          : AppInfo.appName,
                      style: const TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                        color: AppTheme.textPrimary,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: (isMounted ? AppTheme.success : AppTheme.textMuted)
                            .withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        isMounted ? 'Mounted' : 'Unmounted',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: isMounted
                              ? AppTheme.success
                              : AppTheme.textSecondary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: AppTheme.cyanPrimary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        state.isBotMode
                            ? 'Bot Mode • 19 MB parts'
                            : 'Default (TDLib)',
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: AppTheme.cyanBright,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  isMounted
                      ? 'Accessible in Windows File Explorer like a local disk.'
                      : 'Ready to mount your private Telegram channel (${state.channelTitle}).',
                  style: const TextStyle(
                    fontSize: 13,
                    color: AppTheme.textSecondary,
                  ),
                ),
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: const LinearProgressIndicator(
                    value: 0.03,
                    minHeight: 6,
                    color: AppTheme.cyanPrimary,
                    backgroundColor: AppTheme.bgElevated,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '${formatBytes(state.stats.bytes)} stored on Telegram  •  Unlimited virtual capacity (1 PB)',
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppTheme.textMuted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 24),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const Text(
                    'Letter',
                    style: TextStyle(fontSize: 12, color: AppTheme.textSecondary),
                  ),
                  const SizedBox(width: 8),
                  DropdownButton<String>(
                    value: currentLetter,
                    dropdownColor: AppTheme.bgElevated,
                    underline: const SizedBox.shrink(),
                    onChanged: isMounted || _busy
                        ? null
                        : (val) {
                            if (val != null) {
                              setState(() => _selectedLetter = val);
                            }
                          },
                    items: letters
                        .map(
                          (l) => DropdownMenuItem<String>(
                            value: l,
                            child: Text(
                              '$l:',
                              style: const TextStyle(
                                fontFamily: AppTheme.monoFont,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        )
                        .toList(),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (!isMounted)
                FilledButton.icon(
                  onPressed: _busy ? null : () => _mount(currentLetter),
                  icon: const Icon(Icons.play_arrow_rounded, size: 18),
                  label: const Text('Mount Drive'),
                )
              else
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    FilledButton.icon(
                      onPressed: widget.controller.openDriveInExplorer,
                      icon: const Icon(Icons.folder_open_rounded, size: 17),
                      label: const Text('Open in Explorer'),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _unmount,
                      icon: const Icon(Icons.eject_rounded, size: 17),
                      label: const Text('Unmount'),
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildStatsGrid(AppState state, MountInfo? mounted) {
    final modeLabel = mounted == null
        ? '--'
        : (mounted.mode == 'rclone' ? 'WinFsp Full' : 'Windows Native');

    return Row(
      children: <Widget>[
        _statCard('Files', state.stats.files.toString(), Icons.insert_drive_file_outlined),
        const SizedBox(width: 12),
        _statCard('Folders', state.stats.dirs.toString(), Icons.folder_outlined),
        const SizedBox(width: 12),
        _statCard('On Telegram', formatBytes(state.stats.bytes), Icons.cloud_done_outlined),
        const SizedBox(width: 12),
        _statCard('Mount Mode', modeLabel, Icons.memory_rounded),
      ],
    );
  }

  Widget _statCard(String label, String value, IconData icon) {
    return Expanded(
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(icon, size: 18, color: AppTheme.cyanBright),
              const SizedBox(height: 10),
              Text(
                value,
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                label,
                style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTransfersCard(List<TransferItem> transfers) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Row(
              children: <Widget>[
                Icon(Icons.swap_vert_rounded, size: 18, color: AppTheme.cyanBright),
                SizedBox(width: 8),
                Text(
                  'Active Transfers',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 14),
            if (transfers.isEmpty)
              const Text(
                'No active transfers right now.',
                style: TextStyle(fontSize: 13, color: AppTheme.textMuted),
              )
            else
              ...transfers.map(
                (t) => Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Row(
                        children: <Widget>[
                          Icon(
                            t.type == 'uploading'
                                ? Icons.upload_rounded
                                : Icons.download_rounded,
                            size: 15,
                            color: AppTheme.cyanBright,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              t.name,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          Text(
                            t.total > 0
                                ? '${formatBytes(t.done)} / ${formatBytes(t.total)}'
                                : formatBytes(t.done),
                            style: const TextStyle(
                              fontFamily: AppTheme.monoFont,
                              fontSize: 12,
                              color: AppTheme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      LinearProgressIndicator(
                        value: t.total > 0 ? t.progress : null,
                        minHeight: 5,
                        color: AppTheme.cyanPrimary,
                        backgroundColor: AppTheme.bgElevated,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildWinFspNotice() {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppTheme.warning.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppTheme.warning.withValues(alpha: 0.4)),
      ),
      child: Row(
        children: <Widget>[
          const Icon(Icons.extension_off_rounded, color: AppTheme.warning, size: 22),
          const SizedBox(width: 14),
          const Expanded(
            child: Text(
              'WinFsp is not installed. Without WinFsp, Windows native WebDAV mode limits files to 50 MB. Install WinFsp for unlimited file sizes and full speed.',
              style: TextStyle(fontSize: 13, color: AppTheme.textPrimary),
            ),
          ),
          const SizedBox(width: 12),
          FilledButton(
            onPressed: _busy
                ? null
                : () async {
                    setState(() => _busy = true);
                    try {
                      final ok = await widget.controller.installWinFsp();
                      _showSnack(
                        ok
                            ? 'WinFsp installed successfully!'
                            : 'WinFsp installer finished. Restart if needed.',
                      );
                    } catch (e) {
                      _showSnack(e.toString(), isError: true);
                    } finally {
                      if (mounted) setState(() => _busy = false);
                    }
                  },
            child: const Text('Install WinFsp'),
          ),
        ],
      ),
    );
  }
}
