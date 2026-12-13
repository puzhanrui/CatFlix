import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../core/logging/app_logger.dart';
import '../../data/subscription_manager.dart';
import '../../widgets/theme.dart';
import 'subscription_page.dart' show AddSheetShell;

/// R57：添加 HTML 网页 sheet（对齐 biecuile 资源添加视频：
/// 底部 sheet「添加 HTML 网页」+ 圆形 ×，一个网址输入框，
/// 说明文案，粉色大按钮「添加网址」，下方暗红按钮
/// 「导入 .html 文件」）。
///
/// 返回新添加的条目（取消/走本地导入返回 null；本地导入
/// 经 [onImportLocal] 回资源页走既有单选导入链，sheet
/// 先关闭再回调，与添加列表同口径）。
Future<SubscriptionEntry?> showAddHtmlSourceSheet(
  BuildContext context, {
  required SubscriptionManager manager,
  required VoidCallback onImportLocal,
}) {
  return showModalBottomSheet<SubscriptionEntry>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) =>
        _AddHtmlSourceSheet(manager: manager, onImportLocal: onImportLocal),
  );
}

class _AddHtmlSourceSheet extends StatefulWidget {
  const _AddHtmlSourceSheet({
    required this.manager,
    required this.onImportLocal,
  });

  final SubscriptionManager manager;
  final VoidCallback onImportLocal;

  @override
  State<_AddHtmlSourceSheet> createState() => _AddHtmlSourceSheetState();
}

class _AddHtmlSourceSheetState extends State<_AddHtmlSourceSheet> {
  final TextEditingController _address = TextEditingController();
  bool _adding = false;
  String? _error;

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  /// 网址规范化：去首尾空白与包裹引号；无 scheme 且像域名
  /// 时补 https://（与 TVBox 地址添加同口径）。只接受
  /// http/https 且 host 非空。返回 (地址, 错误) 二选一。
  (String?, String?) _normalize(String raw) {
    var text = raw.trim();
    if (text.isEmpty) return (null, '请输入网页地址');
    if ((text.startsWith('"') && text.endsWith('"')) ||
        (text.startsWith('<') && text.endsWith('>'))) {
      text = text.substring(1, text.length - 1).trim();
    }
    if (RegExp(r'\s').hasMatch(text)) {
      return (null, '地址里有空格，请检查后重试');
    }
    if (!text.contains('://')) {
      if (!text.contains('.')) {
        return (null, '地址格式不对，应为 http(s):// 开头的完整网页地址');
      }
      text = 'https://$text';
    }
    final uri = Uri.tryParse(text);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return (null, '地址格式不对，应为 http(s):// 开头的完整网页地址');
    }
    return (text, null);
  }

  String _addressKey(String address) {
    var a = address.trim();
    while (a.length > 1 && a.endsWith('/')) {
      a = a.substring(0, a.length - 1);
    }
    return a;
  }

  /// 尝试拉网页 <title> 作源名（限时、限量读取，失败回退
  /// host，不阻塞添加；日志只记 host）。
  Future<String> _deriveName(String url) async {
    final uri = Uri.parse(url);
    final fallback = uri.host;
    final client = http.Client();
    try {
      final streamed = await client
          .send(http.Request('GET', uri))
          .timeout(const Duration(seconds: 6));
      if (streamed.statusCode >= 400) return fallback;
      final bytes = <int>[];
      await for (final chunk in streamed.stream
          .timeout(const Duration(seconds: 6))) {
        bytes.addAll(chunk);
        if (bytes.length >= 262144) break;
      }
      final html = utf8.decode(bytes, allowMalformed: true);
      final match = RegExp(r'<title[^>]*>([^<]*)</title>',
              caseSensitive: false)
          .firstMatch(html);
      var title = match?.group(1)?.trim() ?? '';
      title = title
          .replaceAll('&amp;', '&')
          .replaceAll('&lt;', '<')
          .replaceAll('&gt;', '>')
          .replaceAll('&quot;', '"')
          .replaceAll('&#39;', "'")
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (title.isEmpty) return fallback;
      return title.length > 40 ? title.substring(0, 40) : title;
    } catch (e) {
      // 只记异常类型：http 异常文本含完整 URL（可能带签名）。
      AppLogger.instance.warn(
        'HTML 网页标题拉取失败[stage=html-title] host=${uri.host} '
        '${e.runtimeType}',
        screen: '订阅',
        operation: 'addHtml',
      );
      return fallback;
    } finally {
      client.close();
    }
  }

  Future<void> _submit() async {
    if (_adding) return;
    final (url, err) = _normalize(_address.text);
    if (url == null) {
      setState(() => _error = err);
      return;
    }
    SubscriptionEntry? existing;
    for (final e in widget.manager.entries) {
      if (_addressKey(e.address) == _addressKey(url)) existing = e;
    }
    if (existing != null) {
      // 同址已有非 HTML 条目（如先按 JSON 配置添加的无后缀
      // 网页）：用户明确经 HTML 入口添加，升级其显式类型，
      // 不逼用户删了重加；已是 HTML 才报重复。
      if (!existing.isLocal && !existing.isHtml) {
        widget.manager.setEntryKind(existing.id, SubscriptionKind.html);
        AppLogger.instance.info(
          'HTML 网页源同址升级[stage=html-add] name=${existing.name} '
          'host=${Uri.parse(url).host}',
          screen: '订阅',
          operation: 'addHtml',
        );
        Navigator.of(context).pop(existing);
        return;
      }
      setState(
          () => _error = '该地址已存在（「${existing!.name}」），不用重复添加');
      return;
    }
    setState(() {
      _adding = true;
      _error = null;
    });
    final name = await _deriveName(url);
    if (!mounted) return;
    final ok = widget.manager.addEntry(
      name: name,
      address: url,
      // R57：显式 kind=html——普通网页 URL 靠它与 JSON
      // 配置地址区分（classify 不猜无后缀 URL）。
      kind: SubscriptionKind.html,
    );
    if (!mounted) return;
    setState(() => _adding = false);
    if (!ok) {
      setState(() => _error = '该地址已存在，不用重复添加');
      return;
    }
    AppLogger.instance.info(
      'HTML 网页源已添加[stage=html-add] name=$name '
      'host=${Uri.parse(url).host}',
      screen: '订阅',
      operation: 'addHtml',
    );
    final added =
        widget.manager.entries.where((e) => e.address == url).toList();
    Navigator.of(context).pop(added.isEmpty ? null : added.first);
  }

  @override
  Widget build(BuildContext context) {
    return AddSheetShell(
      title: '添加 HTML 网页',
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _address,
              keyboardType: TextInputType.url,
              autocorrect: false,
              enableSuggestions: false,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => unawaited(_submit()),
              decoration: InputDecoration(
                // 帧 f030：输入框无前缀图标，纯占位文案。
                hintText: 'https://... 网页地址',
                filled: true,
                fillColor: context.isDark
                    ? const Color(0xE62A2A33)
                    : const Color(0xFFE8E8EE),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: const TextStyle(color: Color(0xFFFF6B6B), fontSize: 13),
              ),
            ],
            const SizedBox(height: 12),
            Text(
              '网页会整页显示在首页，并注入和 OK 影视 / FongMi 一样的 '
              'window.fm 接口（网页里的“交给原生播放”会用本应用播放）。'
              '页面里写好了取分类、详情函数的网页源会保存到本机。',
              style: TextStyle(color: context.text2, fontSize: 13, height: 1.5),
            ),
            const SizedBox(height: 16),
            SizedBox(
              height: 50,
              child: FilledButton(
                onPressed: _adding ? null : () => unawaited(_submit()),
                style: FilledButton.styleFrom(
                  backgroundColor: AppTheme.pink,
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                child: _adding
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          valueColor:
                              AlwaysStoppedAnimation<Color>(Colors.white),
                        ),
                      )
                    : const Text('添加网址',
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold)),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              height: 50,
              child: FilledButton(
                onPressed: _adding
                    ? null
                    : () {
                        Navigator.pop(context);
                        widget.onImportLocal();
                      },
                style: FilledButton.styleFrom(
                  // 帧 f030 同款：暗酒红底 + 粉红字（非白字）；
                  // R87 浅色改粉色淡底，深色保持原值。
                  backgroundColor: context.isDark
                      ? const Color(0xFF3D0F1B)
                      : AppTheme.pink.withValues(alpha: 0.12),
                  foregroundColor: const Color(0xFFFF4D6D),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                ),
                child: const Text('导入 .html 文件',
                    style:
                        TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
