import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/app_toast.dart';
import '../../core/channels/cat_bridge.dart';
import '../../core/logging/app_logger.dart';
import '../../core/logging/log_reporter.dart';
import '../../widgets/theme.dart';
import '../../widgets/glass_surface.dart';

/// 日志中心（L01/L02）：运行日志 + 引擎 stdout 诊断 + 崩溃快照，
/// 一键复制 / 系统分享导出；敏感值 Dart 侧已脱敏（AppLogger.redact）。
class LogCenterPage extends StatefulWidget {
  const LogCenterPage({super.key});

  @override
  State<LogCenterPage> createState() => _LogCenterPageState();
}

class _LogCenterPageState extends State<LogCenterPage> {
  /// 远程上报开关的内存镜像，初值取 LogReporter 当前状态。
  bool _uploadEnabled = LogReporter.instance.isEnabled;

  /// R93：设备号（远程日志按此查询），start 未完成时
  /// 异步补齐。
  String _deviceId = LogReporter.instance.deviceId;

  @override
  void initState() {
    super.initState();
    if (_deviceId.isEmpty) {
      LogReporter.instance.deviceIdReady().then((id) {
        if (mounted && id.isNotEmpty) {
          setState(() => _deviceId = id);
        }
      });
    }
  }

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
    showAppToast(context, '已复制（敏感值已脱敏）');
  }

  String get _uploadStatusText {
    final r = LogReporter.instance;
    final at = r.lastUploadAt;
    if (at == null) return '上次上报：暂无记录，待发 ${r.pendingCount} 条';
    String two(int v) => v.toString().padLeft(2, '0');
    final time = '${two(at.hour)}:${two(at.minute)}:${two(at.second)}';
    if (r.lastUploadOk) {
      return '上次上报：成功 ${r.lastUploadSent} 条 $time（${r.lastUploadHost}）';
    }
    final why = r.lastUploadError.isNotEmpty
        ? r.lastUploadError
        : 'HTTP ${r.lastUploadStatus ?? '-'}';
    return '上次上报：失败 $why $time（${r.lastUploadHost}），待发 ${r.pendingCount} 条';
  }

  Future<void> _uploadNow() async {
    await LogReporter.instance.flush();
    if (mounted) setState(() {});
  }

  void _onUploadChanged(bool value) {
    LogReporter.instance.setEnabled(value);
    setState(() => _uploadEnabled = value);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: context.pageBg,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('日志'),
        actions: [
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
      body: AmbientPage(topInset: true, child: Column(
        children: <Widget>[
          SwitchListTile(
            title: const Text('远程日志上传'),
            subtitle: const Text('关闭后仅保留本地日志'),
            value: _uploadEnabled,
            onChanged: _onUploadChanged,
          ),
          // R93：设备号显示+一键复制，用户把设备号报
          // 给我即可按号查询远程日志，不用再传日志文件。
          ListTile(
            title: const Text('设备号'),
            subtitle: SelectableText(
              _deviceId.isEmpty ? '生成中…' : _deviceId,
            ),
            trailing: IconButton(
              icon: const Icon(Icons.copy),
              tooltip: '复制设备号',
              onPressed: _deviceId.isEmpty
                  ? null
                  : () {
                      Clipboard.setData(
                          ClipboardData(text: _deviceId));
                      showAppToast(context, '设备号已复制');
                    },
            ),
          ),
          ListTile(
            title: const Text('上报状态'),
            subtitle: Text(_uploadStatusText),
            trailing: TextButton(
              onPressed: _uploadNow,
              child: const Text('立即上报'),
            ),
          ),
          Expanded(
            child: FutureBuilder<String>(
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
                  style: TextStyle(
                      fontSize: 11,
                      fontFamily: 'monospace',
                      color: context.text1),
                );
              },
            ),
          ),
        ],
      )),
    );
  }
}
