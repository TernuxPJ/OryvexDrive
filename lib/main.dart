import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'core/app_info.dart';
import 'services/engine_controller.dart';
import 'theme/app_theme.dart';
import 'ui/app_shell.dart';

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();

  final startMinimized = args.contains('--minimized');
  final controller = EngineController();
  await controller.initialize();

  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    const windowOptions = WindowOptions(
      size: Size(1120, 760),
      minimumSize: Size(880, 620),
      center: true,
      backgroundColor: AppTheme.bgBase,
      title: AppInfo.appName,
      titleBarStyle: TitleBarStyle.normal,
    );
    await windowManager.waitUntilReadyToShow(windowOptions, () async {
      await windowManager.setPreventClose(true);
      if (!startMinimized) {
        await windowManager.show();
        await windowManager.focus();
      }
    });
  }

  runApp(OryvexDriveApp(controller: controller));
}

class OryvexDriveApp extends StatefulWidget {
  final EngineController controller;

  const OryvexDriveApp({super.key, required this.controller});

  @override
  State<OryvexDriveApp> createState() => _OryvexDriveAppState();
}

class _OryvexDriveAppState extends State<OryvexDriveApp>
    with WindowListener, TrayListener {
  @override
  void initState() {
    super.initState();
    if (Platform.isWindows) {
      windowManager.addListener(this);
      trayManager.addListener(this);
      unawaited(_setupTray());
    }
    widget.controller.addListener(_refreshTrayMenu);
  }

  Future<void> _setupTray() async {
    try {
      await trayManager.setIcon('assets/app_icon.ico');
      await trayManager.setToolTip('${AppInfo.appName} by ${AppInfo.brandName}');
      await _refreshTrayMenu();
    } catch (_) {}
  }

  Future<void> _refreshTrayMenu() async {
    if (!Platform.isWindows) return;
    final state = widget.controller.state;
    final mounted = state.mounted;
    try {
      final hasDriveAction = state.isLoggedIn || mounted != null;
      await trayManager.setContextMenu(
        Menu(
          items: <MenuItem>[
            MenuItem(
              key: 'show',
              label: 'Open ${AppInfo.appName}',
            ),
            if (mounted != null)
              MenuItem(
                key: 'explorer',
                label: 'Open Drive (${mounted.letter}:) in Explorer',
              ),
            if (hasDriveAction) ...<MenuItem>[
              MenuItem.separator(),
              if (state.isLoggedIn && mounted == null)
                MenuItem(key: 'mount', label: 'Mount Drive'),
              if (mounted != null)
                MenuItem(key: 'unmount', label: 'Unmount Drive'),
            ],
            MenuItem.separator(),
            MenuItem(key: 'quit', label: 'Quit ${AppInfo.appName}'),
          ],
        ),
      );
    } catch (_) {}
  }

  @override
  void onWindowClose() {
    // Minimize to system tray without unmounting the drive.
    unawaited(windowManager.hide());
  }

  @override
  void onTrayIconMouseDown() {
    unawaited(_showMainWindow());
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show':
        unawaited(_showMainWindow());
      case 'explorer':
        unawaited(widget.controller.openDriveInExplorer());
      case 'mount':
        unawaited(widget.controller.mountDrive());
      case 'unmount':
        unawaited(widget.controller.unmountDrive());
      case 'quit':
        unawaited(_quitCleanly());
    }
  }

  Future<void> _showMainWindow() async {
    await windowManager.show();
    await windowManager.focus();
  }

  Future<void> _quitCleanly() async {
    await widget.controller.shutdown();
    if (Platform.isWindows) {
      await trayManager.destroy();
      await windowManager.setPreventClose(false);
      await windowManager.close();
    }
    exit(0);
  }

  @override
  void dispose() {
    widget.controller.removeListener(_refreshTrayMenu);
    if (Platform.isWindows) {
      windowManager.removeListener(this);
      trayManager.removeListener(this);
    }
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: AppInfo.appName,
      debugShowCheckedModeBanner: false,
      theme: AppTheme.buildDarkTheme(),
      home: AppShell(controller: widget.controller),
    );
  }
}
