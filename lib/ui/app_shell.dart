import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../core/app_info.dart';
import '../models/app_state.dart';
import '../models/proxy_config.dart';
import '../services/engine_controller.dart';
import '../theme/app_theme.dart';
import 'drive_screen.dart';
import 'log_screen.dart';
import 'login_screen.dart';
import 'options_screen.dart';
import 'proxy_dialog.dart';
import 'sync_screen.dart';

enum NavTab { drive, sync, options, log }

/// Top-level application frame with navigation bar, update banner, user badge, and Oryvex footer.
class AppShell extends StatefulWidget {
  final EngineController controller;

  const AppShell({super.key, required this.controller});

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  NavTab _currentTab = NavTab.drive;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final state = widget.controller.state;
        final loggedIn = state.isLoggedIn;

        return Scaffold(
          backgroundColor: AppTheme.bgBase,
          body: Column(
            children: <Widget>[
              _buildHeader(state, loggedIn),
              if (state.availableUpdate != null)
                _buildUpdateBanner(state.availableUpdate!),
              Expanded(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 220),
                  switchInCurve: Curves.easeOutCubic,
                  switchOutCurve: Curves.easeInCubic,
                  child: !loggedIn
                      ? LoginScreen(
                          key: const ValueKey('login'),
                          controller: widget.controller,
                        )
                      : _buildTabContent(_currentTab),
                ),
              ),
              _buildFooter(),
            ],
          ),
        );
      },
    );
  }

  Widget _buildHeader(AppState state, bool loggedIn) {
    return Container(
      height: 64,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      decoration: const BoxDecoration(
        color: AppTheme.bgSurface,
        border: Border(bottom: BorderSide(color: AppTheme.borderSubtle)),
      ),
      child: Row(
        children: <Widget>[
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: Image.asset('assets/icon.png', width: 32, height: 32),
          ),
          const SizedBox(width: 12),
          const Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                AppInfo.appName,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: AppTheme.textPrimary,
                ),
              ),
              Text(
                'Telegram Cloud Drive',
                style: TextStyle(fontSize: 11, color: AppTheme.textSecondary),
              ),
            ],
          ),
          const SizedBox(width: 32),
          if (loggedIn)
            Row(
              children: <Widget>[
                _navButton(NavTab.drive, Icons.storage_rounded, 'Drive'),
                const SizedBox(width: 6),
                _navButton(NavTab.sync, Icons.sync_rounded, 'Sync'),
                const SizedBox(width: 6),
                _navButton(NavTab.options, Icons.tune_rounded, 'Options'),
                const SizedBox(width: 6),
                _navButton(NavTab.log, Icons.terminal_rounded, 'Log'),
              ],
            ),
          const Spacer(),
          _buildProxyButton(state),
          if (state.user != null) const SizedBox(width: 10),
          if (state.user != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: AppTheme.bgElevated,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppTheme.borderSubtle),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: state.mounted != null
                          ? AppTheme.success
                          : AppTheme.cyanPrimary,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    state.user!.displayName,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.textPrimary,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }


  Widget _buildProxyButton(AppState state) {
    final active = state.activeProxy;
    final mode = state.proxySettings.mode;
    final label = mode == ProxyMode.disabled
        ? 'Proxy: Off'
        : (active != null
            ? 'Proxy: ${active.typeLabel}'
            : (mode == ProxyMode.system ? 'Proxy: System' : 'Proxy: Custom'));
    final isOn = mode != ProxyMode.disabled && active != null;

    return Tooltip(
      message: active != null
          ? 'Active proxy: ${active.typeLabel} ${active.endpoint}'
          : 'Configure SOCKS5, SOCKS4, or HTTP proxy',
      child: InkWell(
        onTap: () => showProxySettingsDialog(context, widget.controller),
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: isOn
                ? AppTheme.cyanPrimary.withValues(alpha: 0.14)
                : AppTheme.bgElevated,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: isOn
                  ? AppTheme.cyanPrimary.withValues(alpha: 0.5)
                  : AppTheme.borderSubtle,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                isOn ? Icons.shield_rounded : Icons.shield_outlined,
                size: 15,
                color: isOn ? AppTheme.cyanBright : AppTheme.textSecondary,
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: isOn ? AppTheme.textPrimary : AppTheme.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _navButton(NavTab tab, IconData icon, String label) {
    final active = _currentTab == tab;
    return InkWell(
      onTap: () => setState(() => _currentTab = tab),
      borderRadius: BorderRadius.circular(8),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: active
              ? AppTheme.cyanPrimary.withValues(alpha: 0.14)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: active
                ? AppTheme.cyanPrimary.withValues(alpha: 0.45)
                : Colors.transparent,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              icon,
              size: 16,
              color: active ? AppTheme.cyanBright : AppTheme.textSecondary,
            ),
            const SizedBox(width: 7),
            Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: active ? FontWeight.w700 : FontWeight.w500,
                color: active ? AppTheme.textPrimary : AppTheme.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUpdateBanner(UpdateBannerInfo update) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
      decoration: BoxDecoration(
        color: AppTheme.cyanPrimary.withValues(alpha: 0.12),
        border: const Border(
          bottom: BorderSide(color: AppTheme.borderAccent, width: 0.6),
        ),
      ),
      child: Row(
        children: <Widget>[
          const Icon(
            Icons.system_update_alt_rounded,
            size: 18,
            color: AppTheme.cyanBright,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'Version ${update.version} is available (installed: v${update.currentVersion}).',
              style: const TextStyle(fontSize: 13, color: AppTheme.textPrimary),
            ),
          ),
          FilledButton(
            onPressed: () => launchUrl(Uri.parse(update.url)),
            child: const Text('Download'),
          ),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: () => widget.controller.skipUpdateVersion(update.version),
            child: const Text('Skip'),
          ),
        ],
      ),
    );
  }

  Widget _buildTabContent(NavTab tab) {
    switch (tab) {
      case NavTab.drive:
        return DriveScreen(
          key: const ValueKey('drive'),
          controller: widget.controller,
        );
      case NavTab.sync:
        return SyncScreen(
          key: const ValueKey('sync'),
          controller: widget.controller,
        );
      case NavTab.options:
        return OptionsScreen(
          key: const ValueKey('options'),
          controller: widget.controller,
        );
      case NavTab.log:
        return LogScreen(
          key: const ValueKey('log'),
          controller: widget.controller,
        );
    }
  }

  Widget _buildFooter() {
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      decoration: const BoxDecoration(
        color: AppTheme.bgSurface,
        border: Border(top: BorderSide(color: AppTheme.borderSubtle)),
      ),
      child: const Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: <Widget>[
          Text(
            '${AppInfo.appName} by ${AppInfo.brandName}',
            style: TextStyle(fontSize: 11, color: AppTheme.textMuted),
          ),
          Text(
            'v${AppInfo.version}',
            style: TextStyle(
              fontFamily: AppTheme.monoFont,
              fontSize: 11,
              color: AppTheme.textMuted,
            ),
          ),
        ],
      ),
    );
  }
}
