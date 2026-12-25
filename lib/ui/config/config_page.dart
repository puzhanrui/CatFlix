import 'dart:async';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/logging/app_logger.dart';
import '../../core/models/site.dart';
import '../../engine/runtime.dart';
import '../../engine/source_probe.dart';
import '../../widgets/theme.dart';
import '../../widgets/glass_surface.dart';

/// 配置页（C01）：配置 UI 完全来自源引擎的 /website 或 /，Flutter 只做
/// 「路径探测 + WebView 加载 + 刷新」，零配置项、零脚本注入（红线 R2/C02）。
/// 端口来自 SourceManager.activePort（动态端口），换源后自动重算。
///
/// R72（回退到 R70 重做；R71 自设计的配置中心页已删，不在树里）：
/// - 打开的是当前源自带的配置页。豆儿源截图实证：标题「配置」，顶部
///   登录/设置/同步/备份 Tab，网盘 Tab 夸克/UC/UT/115/百度/阿里，
///   扫码二维码（READY，点击开始扫码）+ 复制/入库按钮 + 底部
///   「免登录」开关——全是源服务端自己的网页，App 只原样呈现，
///   不画任何配置项、不调任何蜘蛛凭据接口、不设手动粘贴 Cookie 入口。
/// - R70 白页根因：探测两路都不命中时静默回退 /website 再无条件加载，
///   且 WebView 没有 NavigationDelegate，404/失败加载就是一张白页。
///   现探测不到就出失败态（当前源/端口/已试路径及状态 + 重试 +
///   「仍要打开 /website」手动兜底），绝不拿默认路径去撞 WebView。
/// - Cookie 核查结论：网盘登录态不在 App 手里——源页面里的「入库」
///   把凭据发给源服务端，存在源自己的数据目录下，蜘蛛盘搜解析时
///   服务端自己读；App 从不读、不存、不粘贴 Cookie。WebView
///   （iOS WKWebView 默认数据存储）在应用内多个 controller 间共享，
///   页面自身的会话 Cookie 在刷新/重进后仍在——真机复核见 R72 说明。
class ConfigPage extends StatefulWidget {
  const ConfigPage({super.key, this.initialUrl, this.title});

  /// R77：直达地址（配置二维码页的弹幕服务 / Apple Music 卡片
  /// 「在应用里打开」用）。非空时跳过源端口探测，直接 WebView
  /// 加载该地址（本机服务用 127.0.0.1 形态，不依赖 Wi-Fi）；
  /// 为空时走既有流程：heal → detectConfigPath → 源自带配置页。
  final String? initialUrl;

  /// R77：直达模式的标题（如「弹幕服务」「Apple Music」）；
  /// 为空时标题「配置」。
  final String? title;

  /// 源站点清单里的「配置」站：点按应开本页（源自带配置页），
  /// 而不是进空搜索页（搜索池本就按 searchable=0 剔除它们，
  /// 见 MatchCollector.buildSearchPool，进搜索页必空）。
  /// 判定 = 源自己的标记（searchable=0 即配置站，见 Site 注释）
  /// 或名字启发式（「配置 [设置]」「配置中心」等）；只看站点名/
  /// 标记，不动站点数据。
  static bool isConfigSite(Site site) {
    if (!site.isSearchable) return true;
    final name = site.displayName.trim();
    return name == '配置' ||
        name == '配置中心' ||
        name.startsWith('配置 ') ||
        name.startsWith('配置[') ||
        name.startsWith('配置|') ||
        name.startsWith('配置中心');
  }

  @override
  State<ConfigPage> createState() => _ConfigPageState();
}

class _ConfigPageState extends State<ConfigPage> {
  final SourceProbe _probe = SourceProbe();
  WebViewController? _controller;
  String? _path;
  String? _error;
  ConfigPathProbe? _probeResult;
  int _port = 0;
  String _sourceName = '';
  bool _loading = true;
  int _webViewKey = 0;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // R87：WebView 容器底随主题（源网页本身不动）；主题
    // 切换时同步已建 controller，未建时 _openUrl 建时带上。
    final controller = _controller;
    if (controller != null) {
      unawaited(controller.setBackgroundColor(context.pageBg));
    }
  }

  /// stage 链：config-open（拿端口）→ config-probe（探路径）→
  /// config-load/config-loaded（WebView 加载/呈现）→ 用户在源页
  /// 面里填 Cookie（扫码/入库，源服务端自己存）→ 盘搜解析
  /// （源服务端读自己的凭据库）。
  /// 日志只记源名/端口/路径/状态码/错误码，不记 URL 全文、Cookie、
  /// 凭据、响应体。
  Future<void> _start() async {
    // R77 直达模式：地址已由二维码页探测确认，不再探源端口；
    // 日志只记 host:port/path，不记 query（可能带凭据）。
    final direct = widget.initialUrl;
    if (direct != null && direct.isNotEmpty) {
      final uri = Uri.tryParse(direct);
      _sourceName = AppRuntime.instance.store.activeSourceName;
      _port = uri?.port ?? 0;
      AppLogger.instance.info(
        '[stage=config-open] direct title=${widget.title ?? ''} '
        'host=${uri?.host ?? ''} port=$_port path=${uri?.path ?? ''}',
        screen: '配置',
        operation: 'config-page',
      );
      setState(() {
        _loading = true;
        _error = null;
        _probeResult = null;
      });
      _openDirect(direct, uri?.path ?? '/');
      return;
    }
    _port = AppRuntime.instance.manager.activePort;
    _sourceName = AppRuntime.instance.store.activeSourceName;
    AppLogger.instance.info(
      '[stage=config-open] source=$_sourceName port=$_port',
      screen: '配置',
      operation: 'config-page',
    );
    setState(() {
      _loading = true;
      _error = null;
      _path = null;
      _probeResult = null;
      _controller = null;
    });
    if (_port <= 0) {
      setState(() {
        _loading = false;
        _error = '源引擎未就绪，请先添加并切换订阅';
      });
      return;
    }
    // R76：探活前统一自愈——宿主/Worker 已死时先重启重载，
    // 再重读 activePort（端口可能已变）；活着时只是毫秒级
    // /ping。自愈失败仍继续探测，失败态文案照旧呈现。护栏：
    // 仅当 Store 当前源就是 manager 的 JS 源时才自愈，避免
    // PY 源为当前源时重载快照把 Store 翻回旧 JS 源。
    if (AppRuntime.instance.store.activeSourceId ==
        AppRuntime.instance.manager.activeId) {
      await AppRuntime.instance.manager
          .healActiveWorker(reason: 'config-page');
      if (!mounted) return;
      _port = AppRuntime.instance.manager.activePort;
    }
    // 探测 /website → /，取第一个 HTML 配置页；端口来自 /load 返回值。
    final probe = await _probe.detectConfigPath(_port);
    if (!mounted) return;
    AppLogger.instance.info(
      '[stage=config-probe] source=$_sourceName port=$_port '
      'found=${probe.path ?? 'none'} tried=${probe.summary}',
      screen: '配置',
      operation: 'config-page',
    );
    setState(() => _probeResult = probe);
    if (!probe.found) {
      setState(() {
        _loading = false;
        _error = '当前源没有在该端口返回配置页';
      });
      return;
    }
    _openUrl(probe.path!);
  }

  /// R77 直达模式入口：加载完整地址，[pathForLog] 只进日志。
  void _openDirect(String url, String pathForLog) =>
      _openUrl(pathForLog, fullUrl: url);

  /// 建 controller 并加载 http://127.0.0.1:<port><path>；
  /// [fullUrl] 非空时加载该完整地址（R77 直达模式）。
  /// [fallback] 为真时是失败态里用户点的「仍要打开」手动兜底。
  void _openUrl(String path, {bool fallback = false, String? fullUrl}) {
    AppLogger.instance.info(
      '[stage=config-load] source=$_sourceName port=$_port path=$path'
      '${fallback ? ' fallback' : ''}',
      screen: '配置',
      operation: 'config-page',
    );
    // 刷新时新建 controller 并 loadRequest，避免旧页面残留/重复请求。
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      // R87：容器底随主题，加载前/ overscroll 不露黑底；
      // 源配置网页自身的配色不动。
      ..setBackgroundColor(context.pageBg)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (_) {
            if (!mounted) return;
            AppLogger.instance.info(
              '[stage=config-loaded] source=$_sourceName port=$_port path=$path',
              screen: '配置',
              operation: 'config-page',
            );
            setState(() {
              _loading = false;
              _error = null;
            });
          },
          onWebResourceError: (error) {
            // 只把主框架失败呈现为整页错误态；子资源（图片/脚本）
            // 失败不遮整页（与 html_home_page 同款口径）。
            if (error.isForMainFrame != true) return;
            AppLogger.instance.warn(
              '[stage=config-error] source=$_sourceName port=$_port '
              'path=$path code=${error.errorCode} type=${error.errorType}',
              screen: '配置',
              operation: 'config-page',
            );
            if (!mounted) return;
            setState(() {
              _loading = false;
              _error =
                  '${widget.initialUrl != null ? '页面' : '源配置页'}加载失败（错误码 ${error.errorCode}），请重试';
            });
          },
        ),
      )
      ..loadRequest(Uri.parse(fullUrl ?? 'http://127.0.0.1:$_port$path'));
    setState(() {
      _loading = true;
      _error = null;
      _path = path;
      _controller = controller;
      _webViewKey++; // 自增 key 重建 WebView widget。
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: context.pageBg,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: Text(widget.title ?? '配置'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _start,
            tooltip: '刷新',
          ),
        ],
      ),
      body: AmbientPage(topInset: true, child: Stack(
        children: [
          if (_path != null && _controller != null)
            WebViewWidget(
              key: ValueKey(_webViewKey),
              controller: _controller!,
            ),
          if (_loading)
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 12),
                  Text(widget.initialUrl != null ? '正在打开…' : '正在打开源配置页…'),
                ],
              ),
            ),
          if (_error != null)
            Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline,
                        size: 48, color: Colors.orange),
                    const SizedBox(height: 12),
                    const Text('配置页不可用'),
                    const SizedBox(height: 8),
                    Text(
                      _error!,
                      textAlign: TextAlign.center,
                      style:
                          TextStyle(fontSize: 12, color: context.text2),
                    ),
                    if (_probeResult != null) ...[
                      const SizedBox(height: 8),
                      Text(
                        '当前源：${_sourceName.isEmpty ? '未知' : _sourceName}\n'
                        '端口：$_port\n'
                        '已试路径：${_probeResult!.summary}',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                            fontSize: 12, color: context.text2),
                      ),
                    ],
                    const SizedBox(height: 16),
                    FilledButton(onPressed: _start, child: const Text('重试')),
                    if (_probeResult != null && !_probeResult!.found) ...[
                      const SizedBox(height: 8),
                      TextButton(
                        onPressed: () => _openUrl('/website', fallback: true),
                        child: const Text('仍要打开 /website 试试'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
        ],
      )),
    );
  }
}
