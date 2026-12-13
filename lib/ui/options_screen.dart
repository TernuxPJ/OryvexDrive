import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../models/app_state.dart';
import '../models/proxy_config.dart';
import '../services/engine_controller.dart';
import '../theme/app_theme.dart';
import 'proxy_dialog.dart';

/// Application settings: startup, upload mode, caches, thumbnails, AES-256 vault, API key, and account.
class OptionsScreen extends StatefulWidget {
  final EngineController controller;

  const OptionsScreen({super.key, required this.controller});

  @override
  State<OptionsScreen> createState() => _OptionsScreenState();
}

class _OptionsScreenState extends State<OptionsScreen> {
  late bool _autoMount;
  late bool _autoStart;
  late String _uploadMode;
  late TextEditingController _cacheSizeCtrl;
  late int _previewCacheMb;
  late bool _preloadThumbnails;
  String? _pendingCacheDir;

  final _encPass1Ctrl = TextEditingController();
  final _encPass2Ctrl = TextEditingController();
  final _encUnlockCtrl = TextEditingController();
  final _encCurCtrl = TextEditingController();
  final _encNew1Ctrl = TextEditingController();
  final _encNew2Ctrl = TextEditingController();
  final _apiIdCtrl = TextEditingController();
  final _apiHashCtrl = TextEditingController();

  static const List<int> _previewPresetsMb = <int>[
    0,
    256,
    512,
    1024,
    2048,
    5120,
    10240,
  ];

  @override
  void initState() {
    super.initState();
    final s = widget.controller.state;
    _autoMount = s.autoMount;
    _autoStart = s.autoStart;
    _uploadMode = s.uploadMode;
    _cacheSizeCtrl = TextEditingController(text: s.cacheSizeGb.toString());
    _previewCacheMb = _previewPresetsMb.contains(s.previewCacheMb)
        ? s.previewCacheMb
        : 1024;
    _preloadThumbnails = s.thumbnails.enabled;
  }

  @override
  void dispose() {
    _cacheSizeCtrl.dispose();
    _encPass1Ctrl.dispose();
    _encPass2Ctrl.dispose();
    _encUnlockCtrl.dispose();
    _encCurCtrl.dispose();
    _encNew1Ctrl.dispose();
    _encNew2Ctrl.dispose();
    _apiIdCtrl.dispose();
    _apiHashCtrl.dispose();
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

  String _previewLabel(int mb) {
    if (mb == 0) return 'Off (nothing stored)';
    if (mb < 1024) return '$mb MB';
    return '${mb ~/ 1024} GB';
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.controller.state;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                'Options',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 18),
              _buildGeneralAndCacheCard(state),
              const SizedBox(height: 16),
              _buildProxyCard(state),
              const SizedBox(height: 16),
              _buildEncryptionCard(state.encryption),
              const SizedBox(height: 16),
              _buildApiKeyCard(state),
              const SizedBox(height: 16),
              _buildAccountCard(state),
            ],
          ),
        ),
      ),
    );
  }


  Widget _buildProxyCard(AppState state) {
    final mode = state.proxySettings.mode;
    final active = state.activeProxy;
    final statusText = mode == ProxyMode.disabled
        ? 'Disabled (direct connection)'
        : (active != null
            ? '${active.typeLabel} ${active.endpoint} (${mode == ProxyMode.system ? 'System' : 'Custom'})'
            : (mode == ProxyMode.system
                ? 'System proxy enabled (none detected in Windows settings)'
                : 'Custom proxy mode (no proxy configured)'));

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Row(
          children: <Widget>[
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: AppTheme.cyanPrimary.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(
                Icons.shield_rounded,
                color: AppTheme.cyanBright,
                size: 20,
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Text(
                    'Proxy Settings (SOCKS5 / SOCKS4 / HTTP)',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    statusText,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: AppTheme.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            FilledButton.tonalIcon(
              onPressed: () =>
                  showProxySettingsDialog(context, widget.controller),
              icon: const Icon(Icons.tune_rounded, size: 16),
              label: const Text('Configure Proxy'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGeneralAndCacheCard(AppState state) {
    final prev = state.previewCache;
    final thumbs = state.thumbnails;

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              'Startup & Mount Behavior',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Mount drive automatically on sign-in'),
              value: _autoMount,
              onChanged: (v) => setState(() => _autoMount = v),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Launch at Windows startup (minimized to tray)'),
              value: _autoStart,
              onChanged: (v) => setState(() => _autoStart = v),
            ),
            const SizedBox(height: 12),
            const Text(
              'Upload Mode',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            RadioListTile<String>(
              contentPadding: EdgeInsets.zero,
              value: 'direct',
              groupValue: _uploadMode,
              onChanged: (v) => setState(() => _uploadMode = v ?? 'direct'),
              title: const Text('Direct Upload (Recommended)'),
              subtitle: const Text(
                'Streams files directly to Telegram with zero local disk cache on C:.',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
            ),
            RadioListTile<String>(
              contentPadding: EdgeInsets.zero,
              value: 'cache',
              groupValue: _uploadMode,
              onChanged: (v) => setState(() => _uploadMode = v ?? 'cache'),
              title: const Text('Disk Cache Mode'),
              subtitle: const Text(
                'Completes Explorer copies rapidly and uploads in the background; supports in-place Office editing.',
                style: TextStyle(fontSize: 12, color: AppTheme.textSecondary),
              ),
            ),
            if (_uploadMode == 'cache') ...<Widget>[
              const SizedBox(height: 8),
              SizedBox(
                width: 240,
                child: TextField(
                  controller: _cacheSizeCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Max Upload Cache Size (GB)',
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),
            const Text(
              'Read-Preview Cache & Thumbnails',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                SizedBox(
                  width: 240,
                  child: DropdownButtonFormField<int>(
                    value: _previewCacheMb,
                    decoration: const InputDecoration(labelText: 'Read Cache Cap'),
                    dropdownColor: AppTheme.bgElevated,
                    items: _previewPresetsMb
                        .map(
                          (mb) => DropdownMenuItem<int>(
                            value: mb,
                            child: Text(_previewLabel(mb)),
                          ),
                        )
                        .toList(),
                    onChanged: (v) {
                      if (v != null) setState(() => _previewCacheMb = v);
                    },
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Text(
                    prev != null
                        ? 'Currently using ${formatBytes(prev.bytes)} of ${formatBytes(prev.limitBytes)} (${prev.files} cached previews).'
                        : 'Read cache is turned off.',
                    style: const TextStyle(fontSize: 12, color: AppTheme.textSecondary),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Cache directory: ${_pendingCacheDir == null ? state.cacheDir : (_pendingCacheDir!.isEmpty ? 'Default folder (save to apply)' : _pendingCacheDir!)}',
                    style: const TextStyle(
                      fontFamily: AppTheme.monoFont,
                      fontSize: 11.5,
                      color: AppTheme.textSecondary,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () async {
                    final dir = await FilePicker.platform.getDirectoryPath();
                    if (dir != null) setState(() => _pendingCacheDir = dir);
                  },
                  child: const Text('Choose Folder'),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () => setState(() => _pendingCacheDir = ''),
                  child: const Text('Use Default'),
                ),
              ],
            ),
            const SizedBox(height: 10),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Preload Windows icons and thumbnails in background'),
              subtitle: Text(
                thumbs.total > 0
                    ? '${thumbs.done} of ${thumbs.total} ready${thumbs.running ? ' (running)' : ''}'
                    : 'Warms up Windows thumbcache for photos, videos, PDFs, and executables.',
                style: const TextStyle(fontSize: 12, color: AppTheme.textMuted),
              ),
              value: _preloadThumbnails,
              onChanged: (v) => setState(() => _preloadThumbnails = v),
            ),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                FilledButton.icon(
                  onPressed: () async {
                    try {
                      final remounted = await widget.controller.saveOptions(
                        autoMount: _autoMount,
                        autoStart: _autoStart,
                        uploadMode: _uploadMode,
                        cacheSizeGb: int.tryParse(_cacheSizeCtrl.text) ?? 10,
                        previewCacheMb: _previewCacheMb,
                        preloadThumbnails: _preloadThumbnails,
                        customCacheDir: _pendingCacheDir,
                      );
                      setState(() => _pendingCacheDir = null);
                      _toast(
                        remounted
                            ? 'Options saved and drive remounted.'
                            : 'Options saved.',
                      );
                    } catch (e) {
                      _toast('Failed to save options: $e', error: true);
                    }
                  },
                  icon: const Icon(Icons.save_outlined, size: 17),
                  label: const Text('Save Options'),
                ),
                const SizedBox(width: 10),
                OutlinedButton(
                  onPressed: () async {
                    await widget.controller.clearPreviewCache();
                    _toast('Read-preview cache cleared.');
                  },
                  child: const Text('Clear Read Cache'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEncryptionCard(EncryptionStatus enc) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Row(
              children: <Widget>[
                Icon(Icons.lock_outline_rounded, color: AppTheme.cyanBright, size: 19),
                SizedBox(width: 8),
                Text(
                  'Client-Side File Encryption (AES-256-CTR)',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'Optional zero-knowledge encryption. Files are encrypted locally with AES-256-CTR before upload and wrapped with a Scrypt + AES-256-GCM key vault. If you lose your password, encrypted files cannot be recovered.',
              style: TextStyle(fontSize: 12.5, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 14),
            if (!enc.vaultExists) ...<Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      controller: _encPass1Ctrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: 'Create Vault Password (min 6 chars)',
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      controller: _encPass2Ctrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: 'Repeat Password',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () async {
                  if (_encPass1Ctrl.text.length < 6) {
                    return _toast('Password must be at least 6 characters.', error: true);
                  }
                  if (_encPass1Ctrl.text != _encPass2Ctrl.text) {
                    return _toast('Passwords do not match.', error: true);
                  }
                  try {
                    await widget.controller.enableEncryption(_encPass1Ctrl.text);
                    _encPass1Ctrl.clear();
                    _encPass2Ctrl.clear();
                    _toast('AES-256 encryption enabled.');
                  } catch (e) {
                    _toast(e.toString(), error: true);
                  }
                },
                child: const Text('Enable Encryption'),
              ),
            ] else if (enc.needsPassword) ...<Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      controller: _encUnlockCtrl,
                      obscureText: true,
                      decoration: const InputDecoration(
                        labelText: 'Enter Vault Password to Unlock on This PC',
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: () {
                      try {
                        widget.controller
                            .unlockEncryptionVault(_encUnlockCtrl.text);
                        _encUnlockCtrl.clear();
                        _toast('Encryption vault unlocked.');
                      } catch (e) {
                        _toast(e.toString(), error: true);
                      }
                    },
                    child: const Text('Unlock Vault'),
                  ),
                ],
              ),
            ] else ...<Widget>[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Encrypt newly uploaded files'),
                subtitle: const Text(
                  'Existing encrypted files remain readable even if turned off.',
                  style: TextStyle(fontSize: 12, color: AppTheme.textMuted),
                ),
                value: enc.enabledForNewUploads,
                onChanged: (v) async {
                  if (v) {
                    await widget.controller.enableEncryption('');
                  } else {
                    widget.controller.disableEncryptionForNewUploads();
                  }
                },
              ),
              ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: const Text(
                  'Change Vault Password',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
                children: <Widget>[
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _encCurCtrl,
                          obscureText: true,
                          decoration: const InputDecoration(labelText: 'Current Password'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _encNew1Ctrl,
                          obscureText: true,
                          decoration: const InputDecoration(labelText: 'New Password'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: TextField(
                          controller: _encNew2Ctrl,
                          obscureText: true,
                          decoration: const InputDecoration(labelText: 'Repeat New'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton(
                      onPressed: () {
                        if (_encNew1Ctrl.text != _encNew2Ctrl.text) {
                          return _toast('New passwords do not match.', error: true);
                        }
                        try {
                          widget.controller.changeEncryptionPassword(
                            _encCurCtrl.text,
                            _encNew1Ctrl.text,
                          );
                          _encCurCtrl.clear();
                          _encNew1Ctrl.clear();
                          _encNew2Ctrl.clear();
                          _toast('Vault password updated.');
                        } catch (e) {
                          _toast(e.toString(), error: true);
                        }
                      },
                      child: const Text('Update Password'),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildApiKeyCard(AppState state) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Row(
              children: <Widget>[
                Icon(Icons.vpn_key_outlined, color: AppTheme.cyanBright, size: 19),
                SizedBox(width: 8),
                Text(
                  'Telegram API Key',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              state.hasApiKey
                  ? 'Active api_id: ${state.apiId} (api_hash protected with Windows DPAPI).'
                  : 'No API key configured.',
              style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 12),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _apiIdCtrl,
                    decoration: const InputDecoration(labelText: 'New api_id'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: _apiHashCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'New api_hash'),
                  ),
                ),
                const SizedBox(width: 12),
                OutlinedButton(
                  onPressed: () async {
                    try {
                      await widget.controller.saveApiKey(
                        _apiIdCtrl.text,
                        _apiHashCtrl.text,
                      );
                      _apiIdCtrl.clear();
                      _apiHashCtrl.clear();
                      _toast('Telegram API key updated.');
                    } catch (e) {
                      _toast(e.toString(), error: true);
                    }
                  },
                  child: const Text('Update Key'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAccountCard(AppState state) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              'Account & Data',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 6),
            Text(
              'Primary storage channel: ${state.channelTitle}  •  Data directory: ${state.dataDir}',
              style: const TextStyle(fontSize: 12.5, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: <Widget>[
                OutlinedButton.icon(
                  onPressed: () async {
                    try {
                      await widget.controller.backupIndexNow();
                      _toast('Index backed up and pinned to Telegram.');
                    } catch (e) {
                      _toast('Backup failed: $e', error: true);
                    }
                  },
                  icon: const Icon(Icons.backup_outlined, size: 17),
                  label: const Text('Backup Index Now'),
                ),
                OutlinedButton.icon(
                  onPressed: widget.controller.openDataFolder,
                  icon: const Icon(Icons.folder_open_rounded, size: 17),
                  label: const Text('Open Data Folder'),
                ),
                OutlinedButton.icon(
                  onPressed: () async {
                    final hasUpdate =
                        await widget.controller.checkForUpdates(force: true);
                    if (!hasUpdate) {
                      _toast('You are running the latest version.');
                    }
                  },
                  icon: const Icon(Icons.system_update_alt_rounded, size: 17),
                  label: const Text('Check for Updates'),
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppTheme.danger,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: () async {
                    await widget.controller.signOut();
                    _toast('Signed out.');
                  },
                  icon: const Icon(Icons.logout_rounded, size: 17),
                  label: const Text('Sign Out'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
