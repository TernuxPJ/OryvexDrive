import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/engine_controller.dart';
import '../theme/app_theme.dart';

/// Monospace live log viewer with text filtering and copy-to-clipboard support.
class LogScreen extends StatefulWidget {
  final EngineController controller;

  const LogScreen({super.key, required this.controller});

  @override
  State<LogScreen> createState() => _LogScreenState();
}

class _LogScreenState extends State<LogScreen> {
  final _filterCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();

  @override
  void dispose() {
    _filterCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final query = _filterCtrl.text.trim().toLowerCase();
    final lines = widget.controller.state.logs
        .where((l) => query.isEmpty || l.toLowerCase().contains(query))
        .toList();

    return Padding(
      padding: const EdgeInsets.all(24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1020),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  const Text(
                    'Activity Log',
                    style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
                  ),
                  const Spacer(),
                  SizedBox(
                    width: 260,
                    child: TextField(
                      controller: _filterCtrl,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        hintText: 'Filter logs...',
                        prefixIcon: Icon(Icons.search_rounded, size: 18),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton.icon(
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: lines.join('\n')));
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Logs copied to clipboard.')),
                      );
                    },
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    label: const Text('Copy All'),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: AppTheme.bgSurface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: AppTheme.borderSubtle),
                  ),
                  child: lines.isEmpty
                      ? const Center(
                          child: Text(
                            'No log entries to display.',
                            style: TextStyle(
                              fontFamily: AppTheme.monoFont,
                              fontSize: 12.5,
                              color: AppTheme.textMuted,
                            ),
                          ),
                        )
                      : Scrollbar(
                          controller: _scrollCtrl,
                          thumbVisibility: true,
                          child: ListView.builder(
                            controller: _scrollCtrl,
                            itemCount: lines.length,
                            itemBuilder: (context, idx) {
                              final line = lines[idx];
                              final color = line.contains('[ERROR]')
                                  ? AppTheme.danger
                                  : line.contains('[WARN]')
                                      ? AppTheme.warning
                                      : AppTheme.textSecondary;
                              return Padding(
                                padding: const EdgeInsets.symmetric(vertical: 2),
                                child: SelectableText(
                                  line,
                                  style: TextStyle(
                                    fontFamily: AppTheme.monoFont,
                                    fontSize: 12,
                                    color: color,
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
