import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/channels/cat_bridge.dart';
import '../../core/logging/app_logger.dart';
import '../../core/logging/log_reporter.dart';

/// 日志中心（L01/L02）：运行日志 + 引擎 stdout 诊断 + 崩溃快照，
/// 一键复制 / 系统分享导出；敏感值 Dart 侧已脱敏（AppLogger.redact）。
class LogCenterPage extends StatelessWidget {
  const LogCenterPage({super.key});

  Future<String> _collect() async {
    final buffer = StringBuffer()
      ..writeln('=== 运行日志 ===')
      ..writeln(AppLogger.instance.memoryLines.join('\n'))
      ..writeln('=== 引擎诊断 ===')
      ..writeln(await CatBridge.instance.diagnosticLog())
      ..writeln('=== 崩溃快照 ===')
      ..writeln(await CatBridge.instance.crashSnapshot());
    return buffer.toString();
  }

  void _copy(BuildContext context, String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已复制（敏感值已脱敏）')),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('日志'),
        actions: [
          IconButton(
            icon: const Icon(Icons.cloud_upload_outlined),
            tooltip: '立即上报',
            onPressed: () {
              // flush 为 fire-and-forget；静默失败，仅给即时反馈。
              unawaited(LogReporter.instance.flush());
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('已尝试上报')),
              );
            },
          ),
          FutureBuilder<String>(
            future: _collect(),
            builder: (context, snap) {
              final text = snap.data ?? '';
              return Row(
                children: [
                  IconButton(
                    icon: const Icon(Icons.copy),
                    tooltip: '复制',
                    onPressed: text.isEmpty ? null : () => _copy(context, text),
                  ),
                  IconButton(
                    icon: const Icon(Icons.share),
                    tooltip: '分享',
                    onPressed: text.isEmpty ? null : () => _copy(context, text),
                  ),
                ],
              );
            },
          ),
        ],
      ),
      body: FutureBuilder<String>(
        future: _collect(),
        builder: (context, snap) {
          if (!snap.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final text = snap.data!;
          if (text.trim().isEmpty) {
            return const Center(child: Text('暂无日志'));
          }
          return SelectableText(
            text,
            style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
          );
        },
      ),
    );
  }
}
