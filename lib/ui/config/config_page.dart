import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../engine/runtime.dart';
import '../../engine/source_probe.dart';

/// 配置页（C01）：配置 UI 完全来自源引擎的 /website 或 /，Flutter 只做
/// 「路径探测 + WebView 加载 + 刷新」，零配置项、零脚本注入（红线 R2/C02）。
/// 端口来自 SourceManager.activePort（动态端口），换源后自动重算。
class ConfigPage extends StatefulWidget {
  const ConfigPage({super.key});

  @override
  State<ConfigPage> createState() => _ConfigPageState();
}

class _ConfigPageState extends State<ConfigPage> {
  final SourceProbe _probe = SourceProbe();
  WebViewController? _controller;
  String? _url;
  String? _error;
  bool _loading = true;
  int _webViewKey = 0;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    setState(() {
      _loading = true;
      _error = null;
      _url = null;
    });
    final port = AppRuntime.instance.manager.activePort;
    if (port <= 0) {
      setState(() {
        _loading = false;
        _error = '源引擎未就绪，请先添加并切换订阅';
      });
      return;
    }
    // 探测 /website → /，取第一个 HTML 配置页；端口来自 /load 返回值。
    final path = await _probe.detectConfigPath(port);
    if (!mounted) return;
    final url = 'http://127.0.0.1:$port$path';
    // 刷新时新建 controller 并 loadRequest，避免旧页面残留/重复请求。
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..loadRequest(Uri.parse(url));
    setState(() {
      _url = url;
      _controller = controller;
      _loading = false;
      _webViewKey++; // 自增 key 重建 WebView widget。
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('配置'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _start,
            tooltip: '刷新',
          ),
        ],
      ),
      body: Stack(
        children: [
          if (_url != null && _controller != null)
            WebViewWidget(
              key: ValueKey(_webViewKey),
              controller: _controller!,
            ),
          if (_loading)
            const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text('正在启动源引擎…'),
                ],
              ),
            ),
          if (_error != null)
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.error_outline, size: 48, color: Colors.orange),
                  const SizedBox(height: 12),
                  Text('配置页不可用'),
                  const SizedBox(height: 4),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 32),
                    child: Text(_error!, textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 12, color: Colors.grey)),
                  ),
                  const SizedBox(height: 16),
                  FilledButton(onPressed: _start, child: const Text('重试')),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
