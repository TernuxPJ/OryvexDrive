import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/app_info.dart';
import '../models/app_state.dart';
import '../services/engine_controller.dart';
import '../theme/app_theme.dart';

/// Authentication flow supporting 2 connection ways:
/// - Way 1 (Default): TDLib MTProto (`api_id` + `api_hash`, QR / Phone + 2FA, 1.9 GB parts).
/// - Way 2 (Telegram Bot): `@BotFather` token + private channel (no `api_id` needed, 19 MB parts).
class LoginScreen extends StatefulWidget {
  final EngineController controller;

  const LoginScreen({super.key, required this.controller});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _apiIdCtrl = TextEditingController();
  final _apiHashCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  final _codeCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();

  final _botTokenCtrl = TextEditingController();
  final _botChannelCtrl = TextEditingController();
  final _botApiBaseCtrl = TextEditingController();

  bool _useBotWay = false;
  bool _botFieldsInitialized = false;
  bool _usePhoneTab = false;
  bool _editingApiKey = false;
  bool _busy = false;
  bool _qrAutoRequested = false;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _useBotWay = widget.controller.state.isBotMode;
  }

  @override
  void dispose() {
    _apiIdCtrl.dispose();
    _apiHashCtrl.dispose();
    _phoneCtrl.dispose();
    _codeCtrl.dispose();
    _passwordCtrl.dispose();
    _botTokenCtrl.dispose();
    _botChannelCtrl.dispose();
    _botApiBaseCtrl.dispose();
    super.dispose();
  }

  void _syncSavedBotFields(AppState state) {
    if (_botFieldsInitialized) return;
    _botFieldsInitialized = true;
    if (state.botChannelId != null && state.botChannelId!.isNotEmpty) {
      _botChannelCtrl.text = state.botChannelId!;
    }
    if (state.botApiBaseUrl != null && state.botApiBaseUrl!.isNotEmpty) {
      _botApiBaseCtrl.text = state.botApiBaseUrl!;
    }
  }

  void _maybeTriggerQr(AppState state) {
    if (!_useBotWay &&
        state.hasApiKey &&
        !_editingApiKey &&
        !_usePhoneTab &&
        state.status == AuthStatus.disconnected &&
        !_qrAutoRequested &&
        state.tdlibAvailable) {
      _qrAutoRequested = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        widget.controller.startQrLogin().catchError((Object e) {
          if (mounted) {
            setState(() {
              _errorText = e.toString();
              _qrAutoRequested = false;
            });
          }
        });
      });
    }
  }

  Future<void> _runAction(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _errorText = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => _errorText = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.controller.state;
    _syncSavedBotFields(state);
    _maybeTriggerQr(state);

    final showApiForm = !state.hasApiKey || _editingApiKey;

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 660),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const Text(
                'Connect to Telegram',
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Choose how ${AppInfo.appName} connects to your private Telegram storage channel and mounts it as a local Windows drive.',
                style: TextStyle(fontSize: 13.5, color: AppTheme.textSecondary),
              ),
              const SizedBox(height: 20),
              if (state.status != AuthStatus.reconnecting)
                SegmentedButton<bool>(
                  segments: const <ButtonSegment<bool>>[
                    ButtonSegment<bool>(
                      value: false,
                      label: Text('Way 1: Default Account (TDLib)'),
                      icon: Icon(Icons.person_outline_rounded, size: 18),
                    ),
                    ButtonSegment<bool>(
                      value: true,
                      label: Text('Way 2: Telegram Bot (No api_id)'),
                      icon: Icon(Icons.smart_toy_outlined, size: 18),
                    ),
                  ],
                  selected: <bool>{_useBotWay},
                  onSelectionChanged: (sel) {
                    final bot = sel.first;
                    if (bot) {
                      widget.controller.cancelQrLogin();
                    }
                    setState(() {
                      _useBotWay = bot;
                      _errorText = null;
                      if (!bot) _qrAutoRequested = false;
                    });
                  },
                ),
              if (!_useBotWay && !state.tdlibAvailable) ...<Widget>[
                const SizedBox(height: 16),
                _buildNoticeBanner(
                  icon: Icons.warning_amber_rounded,
                  color: AppTheme.warning,
                  text:
                      'TDLib runtime (tdjson.dll) was not found. Place tdjson.dll in vendor/tdlib/ or switch to Way 2 (Telegram Bot), which works without tdjson.dll or api_id.',
                ),
              ],
              if (_errorText != null) ...<Widget>[
                const SizedBox(height: 12),
                _buildNoticeBanner(
                  icon: Icons.error_outline_rounded,
                  color: AppTheme.danger,
                  text: _errorText!,
                ),
              ],
              const SizedBox(height: 20),
              if (state.status == AuthStatus.reconnecting)
                _buildReconnectingCard(state)
              else if (_useBotWay)
                _buildBotModeCard()
              else if (showApiForm)
                _buildApiKeyCard(state)
              else if (state.status == AuthStatus.awaitingCode)
                _buildCodeCard()
              else if (state.status == AuthStatus.awaitingPassword)
                _buildPasswordCard()
              else
                _buildAuthMethodCard(state),
              if (!_useBotWay &&
                  !showApiForm &&
                  state.hasApiKey &&
                  state.status != AuthStatus.reconnecting) ...<Widget>[
                const SizedBox(height: 16),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: () {
                      widget.controller.cancelQrLogin();
                      setState(() {
                        _editingApiKey = true;
                        _qrAutoRequested = false;
                      });
                    },
                    icon: const Icon(Icons.vpn_key_outlined, size: 16),
                    label: Text(
                      'Change Telegram API key (api_id: ${state.apiId ?? ''})',
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNoticeBanner({
    required IconData icon,
    required Color color,
    required String text,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(icon, color: color, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(fontSize: 13, color: AppTheme.textPrimary),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBotModeCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Row(
              children: <Widget>[
                Icon(Icons.smart_toy_rounded,
                    color: AppTheme.cyanBright, size: 20),
                SizedBox(width: 10),
                Text(
                  'Telegram Bot Storage (No my.telegram.org Required)',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 10),
            const Text(
              'Connect directly with a @BotFather token and a private channel — no api_id, no api_hash, and no phone login needed. Large files are automatically split into 19 MB parts and reassembled transparently in Windows Explorer.',
              style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 14),
            _stepRow(
              '1',
              'Message @BotFather on Telegram, run /newbot, and copy your Bot Token.',
            ),
            const SizedBox(height: 8),
            _stepRow(
              '2',
              'Create a Private Channel and add your bot as an Administrator (Post, Delete & Pin permissions).',
            ),
            const SizedBox(height: 8),
            _stepRow(
              '3',
              'Get the Channel ID (e.g. -1001234567890 via @userinfobot or forwarding a post to @JsonDumpBot) and paste it below.',
            ),
            const SizedBox(height: 18),
            TextField(
              controller: _botTokenCtrl,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Bot Token (from @BotFather)',
                hintText: '1234567890:AAHxxxxxxxxxxxxxxxxxxxxxxxxxxxx',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _botChannelCtrl,
              decoration: const InputDecoration(
                labelText: 'Private Channel ID or @username',
                hintText: '-1001234567890',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _botApiBaseCtrl,
              decoration: const InputDecoration(
                labelText: 'Custom Bot API Base URL (Optional — Cloudflare Worker Proxy)',
                hintText: 'https://api.telegram.org (leave blank for default)',
              ),
              onSubmitted: (_) => _connectBot(),
            ),
            const SizedBox(height: 18),
            Row(
              children: <Widget>[
                FilledButton.icon(
                  onPressed: _busy ? null : _connectBot,
                  icon: _busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Colors.white,
                          ),
                        )
                      : const Icon(Icons.bolt_rounded, size: 18),
                  label: Text(_busy ? 'Connecting...' : 'Connect with Bot'),
                ),
                const SizedBox(width: 12),
                TextButton.icon(
                  onPressed: () => launchUrl(Uri.parse('https://t.me/BotFather')),
                  icon: const Icon(Icons.open_in_new_rounded, size: 15),
                  label: const Text('Open @BotFather'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _connectBot() => _runAction(() async {
        await widget.controller.signInWithBot(
          botToken: _botTokenCtrl.text,
          channelId: _botChannelCtrl.text,
          apiBaseUrl: _botApiBaseCtrl.text,
        );
        _botTokenCtrl.clear();
      });

  Widget _buildApiKeyCard(AppState state) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Row(
              children: <Widget>[
                Icon(Icons.key_rounded, color: AppTheme.cyanBright, size: 20),
                SizedBox(width: 10),
                Text(
                  'Telegram API Credentials (Default TDLib)',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
              ],
            ),
            const SizedBox(height: 10),
            const Text(
              'Supports 1.9 GB parts, Chat Sync, and Channel Folders. Register a free Telegram app at my.telegram.org (API development tools) and paste your api_id and api_hash below — or switch to Way 2 (Telegram Bot) above if my.telegram.org is unavailable.',
              style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 12),
            TextButton.icon(
              onPressed: () => launchUrl(Uri.parse('https://my.telegram.org')),
              icon: const Icon(Icons.open_in_new_rounded, size: 15),
              label: const Text('Open my.telegram.org'),
            ),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _apiIdCtrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'api_id',
                      hintText: '1234567',
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: _apiHashCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: 'api_hash',
                      hintText: '32 hexadecimal characters',
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            Row(
              children: <Widget>[
                FilledButton.icon(
                  onPressed: _busy
                      ? null
                      : () => _runAction(() async {
                            await widget.controller.saveApiKey(
                              _apiIdCtrl.text,
                              _apiHashCtrl.text,
                            );
                            _apiIdCtrl.clear();
                            _apiHashCtrl.clear();
                            setState(() {
                              _editingApiKey = false;
                              _qrAutoRequested = false;
                            });
                          }),
                  icon: const Icon(Icons.check_rounded, size: 18),
                  label: const Text('Save and Continue'),
                ),
                if (state.hasApiKey) ...<Widget>[
                  const SizedBox(width: 10),
                  OutlinedButton(
                    onPressed: () => setState(() => _editingApiKey = false),
                    child: const Text('Cancel'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildReconnectingCard(AppState state) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              state.isBotMode
                  ? 'Connecting in Bot Mode...'
                  : 'Signing in to your account...',
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            Text(
              state.offlineRetrying
                  ? 'No internet connection or Telegram did not respond. Retrying automatically...'
                  : (state.isBotMode
                      ? 'Verifying your saved Bot Token and private storage channel.'
                      : 'Using your saved TDLib session. No need to scan again.'),
              style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 18),
            const LinearProgressIndicator(
              color: AppTheme.cyanPrimary,
              backgroundColor: AppTheme.bgElevated,
            ),
            const SizedBox(height: 18),
            OutlinedButton(
              onPressed: () {
                _qrAutoRequested = false;
                widget.controller.cancelReconnect();
              },
              child: const Text('Switch connection method'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAuthMethodCard(AppState state) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        SegmentedButton<bool>(
          segments: const <ButtonSegment<bool>>[
            ButtonSegment<bool>(
              value: false,
              label: Text('QR Code'),
              icon: Icon(Icons.qr_code_2_rounded, size: 18),
            ),
            ButtonSegment<bool>(
              value: true,
              label: Text('Phone Number'),
              icon: Icon(Icons.phone_android_rounded, size: 18),
            ),
          ],
          selected: <bool>{_usePhoneTab},
          onSelectionChanged: (sel) {
            final phone = sel.first;
            setState(() {
              _usePhoneTab = phone;
              _errorText = null;
            });
            if (phone) {
              widget.controller.cancelQrLogin();
            } else {
              _qrAutoRequested = false;
            }
          },
        ),
        const SizedBox(height: 16),
        if (!_usePhoneTab) _buildQrCard(state) else _buildPhoneCard(),
      ],
    );
  }

  Widget _buildQrCard(AppState state) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: <Widget>[
            Container(
              width: 210,
              height: 210,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(14),
              ),
              child: state.qrLink != null
                  ? QrImageView(
                      data: state.qrLink!,
                      version: QrVersions.auto,
                      eyeStyle: const QrEyeStyle(
                        eyeShape: QrEyeShape.square,
                        color: Color(0xFF04121A),
                      ),
                      dataModuleStyle: const QrDataModuleStyle(
                        dataModuleShape: QrDataModuleShape.square,
                        color: Color(0xFF04121A),
                      ),
                    )
                  : const Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          CircularProgressIndicator(
                            color: AppTheme.cyanPrimary,
                            strokeWidth: 2.5,
                          ),
                          SizedBox(height: 12),
                          Text(
                            'Generating QR...',
                            style: TextStyle(
                              fontSize: 12,
                              color: Color(0xFF334155),
                            ),
                          ),
                        ],
                      ),
                    ),
            ),
            const SizedBox(width: 24),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Text(
                    'Quick Sign-In',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 12),
                  _stepRow('1', 'Open Telegram on your phone.'),
                  const SizedBox(height: 8),
                  _stepRow(
                    '2',
                    'Go to Settings -> Devices -> Link Desktop Device.',
                  ),
                  const SizedBox(height: 8),
                  _stepRow('3', 'Point your camera at this QR code.'),
                  const SizedBox(height: 16),
                  OutlinedButton.icon(
                    onPressed: _busy
                        ? null
                        : () {
                            widget.controller.cancelQrLogin();
                            setState(() => _qrAutoRequested = false);
                          },
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('Refresh QR Code'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _stepRow(String num, String text) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Container(
          width: 22,
          height: 22,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppTheme.cyanPrimary.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            num,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w700,
              color: AppTheme.cyanBright,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: const TextStyle(fontSize: 13, color: AppTheme.textSecondary),
          ),
        ),
      ],
    );
  }

  Widget _buildPhoneCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              'Phone Number Sign-In',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _phoneCtrl,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                labelText: 'Telegram phone number (international format)',
                hintText: '+1 555 000 0000',
              ),
              onSubmitted: (_) => _sendPhoneCode(),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _busy ? null : _sendPhoneCode,
              icon: const Icon(Icons.send_rounded, size: 16),
              label: const Text('Send Verification Code'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _sendPhoneCode() => _runAction(
        () => widget.controller.sendPhoneCode(_phoneCtrl.text),
      );

  Widget _buildCodeCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              'Enter Verification Code',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            const Text(
              'Check your Telegram app or SMS for the login code.',
              style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _codeCtrl,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: 'Verification code',
                hintText: '12345',
              ),
              onSubmitted: (_) => _submitCode(),
            ),
            const SizedBox(height: 16),
            Row(
              children: <Widget>[
                FilledButton(
                  onPressed: _busy ? null : _submitCode,
                  child: const Text('Verify & Sign In'),
                ),
                const SizedBox(width: 10),
                OutlinedButton(
                  onPressed: _busy
                      ? null
                      : () {
                          _codeCtrl.clear();
                          widget.controller.cancelQrLogin();
                          setState(() => _usePhoneTab = true);
                        },
                  child: const Text('Back'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _submitCode() => _runAction(
        () => widget.controller.submitVerificationCode(_codeCtrl.text),
      );

  Widget _buildPasswordCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              'Two-Step Verification',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            const Text(
              'Your Telegram account is protected by a cloud password.',
              style: TextStyle(fontSize: 13, color: AppTheme.textSecondary),
            ),
            const SizedBox(height: 14),
            TextField(
              controller: _passwordCtrl,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Telegram cloud password',
              ),
              onSubmitted: (_) => _submitPassword(),
            ),
            const SizedBox(height: 16),
            FilledButton(
              onPressed: _busy ? null : _submitPassword,
              child: const Text('Confirm Password'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _submitPassword() => _runAction(() async {
        final pw = _passwordCtrl.text;
        _passwordCtrl.clear();
        await widget.controller.submitCloudPassword(pw);
      });
}
