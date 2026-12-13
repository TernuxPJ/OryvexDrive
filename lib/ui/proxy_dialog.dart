import 'dart:async';

import 'package:flutter/material.dart';

import '../models/proxy_config.dart';
import '../services/engine_controller.dart';
import '../theme/app_theme.dart';

/// Opens the Telegram-style Proxy Settings dialog (Disable / System / Custom + Auto-switch).
Future<void> showProxySettingsDialog(
  BuildContext context,
  EngineController controller,
) {
  return showDialog<void>(
    context: context,
    builder: (_) => ProxySettingsDialog(controller: controller),
  );
}

/// Telegram-inspired Proxy Settings dialog supporting SOCKS5, SOCKS4, and HTTP.
class ProxySettingsDialog extends StatefulWidget {
  final EngineController controller;

  const ProxySettingsDialog({super.key, required this.controller});

  @override
  State<ProxySettingsDialog> createState() => _ProxySettingsDialogState();
}

class _ProxySettingsDialogState extends State<ProxySettingsDialog> {
  @override
  void initState() {
    super.initState();
    unawaited(widget.controller.refreshSystemProxy());
    unawaited(widget.controller.checkAllProxies());
  }

  Future<void> _openEditor([ProxyEntry? existing]) async {
    final result = await showDialog<ProxyEntry>(
      context: context,
      builder: (_) => EditProxyDialog(existing: existing),
    );
    if (result != null) {
      await widget.controller.saveCustomProxy(result);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final state = widget.controller.state;
        final settings = state.proxySettings;
        final sysProxy = state.detectedSystemProxy;

        return Dialog(
          backgroundColor: AppTheme.bgSurface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: AppTheme.borderSubtle),
          ),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 440, maxHeight: 620),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                // Title bar
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 18, 12, 8),
                  child: Row(
                    children: <Widget>[
                      const Expanded(
                        child: Text(
                          'Proxy settings',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                            color: AppTheme.textPrimary,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Re-check proxies',
                        onPressed: () {
                          unawaited(widget.controller.refreshSystemProxy());
                          unawaited(widget.controller.checkAllProxies());
                        },
                        icon: const Icon(
                          Icons.refresh_rounded,
                          size: 20,
                          color: AppTheme.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),

                // Mode radios + auto-switch
                _modeTile(
                  label: 'Disable proxy',
                  selected: settings.mode == ProxyMode.disabled,
                  onTap: () => widget.controller.setProxyMode(ProxyMode.disabled),
                ),
                _modeTile(
                  label: 'Use system proxy settings',
                  subtitle: sysProxy != null
                      ? 'Detected: ${sysProxy.typeLabel} ${sysProxy.endpoint}'
                      : 'No Windows system proxy detected',
                  selected: settings.mode == ProxyMode.system,
                  onTap: () => widget.controller.setProxyMode(ProxyMode.system),
                ),
                _modeTile(
                  label: 'Use custom proxy',
                  selected: settings.mode == ProxyMode.custom,
                  onTap: () => widget.controller.setProxyMode(ProxyMode.custom),
                ),
                InkWell(
                  onTap: () =>
                      widget.controller.setProxyAutoSwitch(!settings.autoSwitch),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 4,
                    ),
                    child: Row(
                      children: <Widget>[
                        Checkbox(
                          value: settings.autoSwitch,
                          activeColor: AppTheme.cyanPrimary,
                          onChanged: (v) =>
                              widget.controller.setProxyAutoSwitch(v ?? false),
                        ),
                        const SizedBox(width: 4),
                        const Text(
                          'Auto-switch proxies',
                          style: TextStyle(
                            fontSize: 13.5,
                            color: AppTheme.textPrimary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

                // Info strip (matching Telegram)
                Container(
                  margin: const EdgeInsets.only(top: 6),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 22,
                    vertical: 12,
                  ),
                  color: AppTheme.bgBase.withValues(alpha: 0.6),
                  child: const Text(
                    'Proxy servers may be helpful in accessing Telegram if there is no connection in a specific region. Supports SOCKS5, SOCKS4, and HTTP.',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppTheme.textSecondary,
                      height: 1.4,
                    ),
                  ),
                ),

                // Saved proxy list
                Flexible(
                  child: settings.proxies.isEmpty
                      ? const Padding(
                          padding: EdgeInsets.all(24),
                          child: Text(
                            'No custom proxies added yet. Click "Add proxy" to add a SOCKS5, SOCKS4, or HTTP proxy.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: AppTheme.textMuted,
                            ),
                          ),
                        )
                      : ListView.builder(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          itemCount: settings.proxies.length,
                          itemBuilder: (context, index) {
                            final proxy = settings.proxies[index];
                            final isSelected = settings.mode == ProxyMode.custom &&
                                settings.activeCustomProxy?.id == proxy.id;
                            final status = state.proxyStatuses[proxy.id] ??
                                const ProxyCheckStatus();
                            return _buildProxyRow(proxy, isSelected, status);
                          },
                        ),
                ),

                // Footer actions
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: <Widget>[
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Close'),
                      ),
                      const SizedBox(width: 8),
                      TextButton(
                        onPressed: () => _openEditor(),
                        child: const Text(
                          'Add proxy',
                          style: TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _modeTile({
    required String label,
    String? subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 9),
        child: Row(
          children: <Widget>[
            _radioDot(selected),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    label,
                    style: const TextStyle(
                      fontSize: 14,
                      color: AppTheme.textPrimary,
                    ),
                  ),
                  if (subtitle != null) ...<Widget>[
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppTheme.textMuted,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProxyRow(
    ProxyEntry proxy,
    bool selected,
    ProxyCheckStatus status,
  ) {
    Widget statusWidget;
    switch (status.state) {
      case ProxyCheckState.checking:
        statusWidget = const Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 11,
              height: 11,
              child: CircularProgressIndicator(
                strokeWidth: 1.8,
                color: AppTheme.textMuted,
              ),
            ),
            SizedBox(width: 6),
            Text(
              'checking...',
              style: TextStyle(fontSize: 12, color: AppTheme.textMuted),
            ),
          ],
        );
      case ProxyCheckState.online:
        statusWidget = Text(
          status.pingMs != null ? 'online • ${status.pingMs} ms' : 'online',
          style: const TextStyle(fontSize: 12, color: AppTheme.success),
        );
      case ProxyCheckState.offline:
        statusWidget = const Text(
          'unavailable',
          style: TextStyle(fontSize: 12, color: AppTheme.danger),
        );
      case ProxyCheckState.idle:
        statusWidget = const Text(
          'not checked',
          style: TextStyle(fontSize: 12, color: AppTheme.textMuted),
        );
    }

    return InkWell(
      onTap: () => widget.controller.selectCustomProxy(proxy.id),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 10, 8, 10),
        child: Row(
          children: <Widget>[
            _radioDot(selected),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  RichText(
                    overflow: TextOverflow.ellipsis,
                    text: TextSpan(
                      children: <InlineSpan>[
                        TextSpan(
                          text: '${proxy.typeLabel}  ',
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: AppTheme.textPrimary,
                          ),
                        ),
                        TextSpan(
                          text: proxy.endpoint,
                          style: const TextStyle(
                            fontFamily: AppTheme.monoFont,
                            fontSize: 13,
                            color: AppTheme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 3),
                  statusWidget,
                ],
              ),
            ),
            PopupMenuButton<String>(
              icon: const Icon(
                Icons.more_vert_rounded,
                size: 18,
                color: AppTheme.textSecondary,
              ),
              color: AppTheme.bgElevated,
              onSelected: (action) {
                if (action == 'edit') {
                  unawaited(_openEditor(proxy));
                } else if (action == 'check') {
                  unawaited(widget.controller.checkSingleProxy(proxy));
                } else if (action == 'delete') {
                  unawaited(widget.controller.deleteCustomProxy(proxy.id));
                }
              },
              itemBuilder: (_) => const <PopupMenuEntry<String>>[
                PopupMenuItem<String>(value: 'check', child: Text('Check now')),
                PopupMenuItem<String>(value: 'edit', child: Text('Edit')),
                PopupMenuItem<String>(value: 'delete', child: Text('Delete')),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _radioDot(bool selected) {
    return Container(
      width: 20,
      height: 20,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(
          color: selected ? AppTheme.cyanBright : AppTheme.textMuted,
          width: 2,
        ),
      ),
      alignment: Alignment.center,
      child: selected
          ? Container(
              width: 10,
              height: 10,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: AppTheme.cyanBright,
              ),
            )
          : null,
    );
  }
}

/// Telegram-style Add / Edit Proxy dialog with ONLY SOCKS5, SOCKS4, and HTTP.
class EditProxyDialog extends StatefulWidget {
  final ProxyEntry? existing;

  const EditProxyDialog({super.key, this.existing});

  @override
  State<EditProxyDialog> createState() => _EditProxyDialogState();
}

class _EditProxyDialogState extends State<EditProxyDialog> {
  late ProxyType _type;
  late TextEditingController _hostCtrl;
  late TextEditingController _portCtrl;
  late TextEditingController _userCtrl;
  late TextEditingController _passCtrl;
  String? _error;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _type = e?.type ?? ProxyType.socks5;
    _hostCtrl = TextEditingController(text: e?.host ?? '');
    _portCtrl = TextEditingController(text: e != null ? e.port.toString() : '');
    _userCtrl = TextEditingController(text: e?.username ?? '');
    _passCtrl = TextEditingController(text: e?.password ?? '');
  }

  @override
  void dispose() {
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  void _save() {
    final host = _hostCtrl.text.trim();
    final port = int.tryParse(_portCtrl.text.trim());
    if (host.isEmpty) {
      setState(() => _error = 'Enter a valid hostname or IP address.');
      return;
    }
    if (port == null || port < 1 || port > 65535) {
      setState(() => _error = 'Enter a valid port number (1-65535).');
      return;
    }
    final id = widget.existing?.id ??
        'p_${DateTime.now().microsecondsSinceEpoch}';
    Navigator.of(context).pop(
      ProxyEntry(
        id: id,
        type: _type,
        host: host,
        port: port,
        username: _userCtrl.text.trim(),
        password: _passCtrl.text,
      ),
    );
  }

  Widget _typeOption(ProxyType value, String label) {
    final selected = _type == value;
    return InkWell(
      onTap: () => setState(() => _type = value),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
        child: Row(
          children: <Widget>[
            Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? AppTheme.cyanBright : AppTheme.textMuted,
                  width: 2,
                ),
              ),
              alignment: Alignment.center,
              child: selected
                  ? Container(
                      width: 10,
                      height: 10,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppTheme.cyanBright,
                      ),
                    )
                  : null,
            ),
            const SizedBox(width: 14),
            Text(
              label,
              style: const TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: AppTheme.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: AppTheme.bgSurface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: AppTheme.borderSubtle),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                widget.existing != null ? 'Edit proxy' : 'Add proxy',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textPrimary,
                ),
              ),
              const SizedBox(height: 12),
              _typeOption(ProxyType.socks5, 'SOCKS5'),
              _typeOption(ProxyType.socks4, 'SOCKS4'),
              _typeOption(ProxyType.http, 'HTTP'),
              const SizedBox(height: 16),
              const Text(
                'Socket address',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: <Widget>[
                  Expanded(
                    flex: 3,
                    child: TextField(
                      controller: _hostCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Hostname',
                        hintText: '127.0.0.1',
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 1,
                    child: TextField(
                      controller: _portCtrl,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                        labelText: 'Port',
                        hintText: '10808',
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              const Text(
                'Credentials (optional)',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _userCtrl,
                decoration: const InputDecoration(labelText: 'Username'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _passCtrl,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'Password'),
                onSubmitted: (_) => _save(),
              ),
              if (_error != null) ...<Widget>[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: const TextStyle(fontSize: 12.5, color: AppTheme.danger),
                ),
              ],
              const SizedBox(height: 18),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 8),
                  TextButton(
                    onPressed: _save,
                    child: const Text(
                      'Save',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
