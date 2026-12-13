import 'dart:async';

import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/logging/app_logger.dart';
import '../../widgets/theme.dart';

/// R81：源内网页站（type=7，如 Apple Music / Audio Book）保活。
///
/// 背景（用户原话）：「播放歌曲的时候点击左上角返回，就退出了
/// 播放」。审计结论：R80 平台表点网页站是 push 一个 ConfigPage
/// 路由，ConfigPage 每次新建 WebViewController，pop 路由即销毁
/// WebViewWidget/平台视图，网页音频随之停——返回即停播是旧结构
/// 的必然，不是网页本身的问题。
///
/// 设计：单例保活层常驻挂在 MainShell 的 Stack 里（见
/// main_shell.dart），WebViewWidget 从打开起永不离树：
/// - 打开 = 全屏覆盖层呈现（自带顶栏：返回/标题/刷新/停止）；
/// - 点左上角返回 = 只隐藏覆盖层（全尺寸 Opacity 0 +
///   IgnorePointer，元素位置/类型不变，平台视图不重建），
///   网页与音频继续，媒体页（及其余 Tab）底部出现迷你条；
/// - 点迷你条 = 重新呈现同一 WebView（不重载、播放不断）；
/// - 点迷你条/顶栏的停止 = 加载 about:blank 后移除
///   WebViewWidget，真正销毁，这才停播；
/// - 同一站再次点开（同 URL，或同源同 siteKey）复用现有
///   WebView 只重新呈现；打开另一个网页站则停旧开新（单例
///   只保活一个，两个网页同时出声没有意义）。
/// - 切源 = 停并销毁（MainShell 监听 Store.activeSourceId）：
///   旧源服务/动态端口随换源失效，相对 homeUrl 指向旧源，
///   留着只会播一个已不存在的源的页面、迷你条还误导人；
///   切回原源后从平台表重新点开即可。
///
/// 诚实边界：这仍是源自己的网页在 WKWebView 里播放，App
/// 没有把它变成原生播放器——不注入脚本、不接管播放状态，
/// 所以迷你条只显示站名与「保活中」，不编造曲名/进度/播放
/// 中状态。切到 App 后台/锁屏后网页音频能否持续，取决于
/// iOS 系统与该网页自身的音频会话/MediaSession 实现
/// （Info.plist 已有 UIBackgroundModes audio，但 WKWebView
/// 网页音频的后台持续性以系统为准），App 只能保证返回
/// 媒体页、切 Tab 时不销毁 WebView。冷启动不恢复保活页
/// （进程已死，网页状态无从恢复），需重新点开。
class MusicKeepAlive extends ChangeNotifier {
  MusicKeepAlive._();

  static final MusicKeepAlive instance = MusicKeepAlive._();

  WebViewController? _controller;
  String _title = '';
  String _siteKey = '';
  String _sourceId = '';
  String _url = '';
  bool _visible = false;
  bool _loading = false;
  String? _error;

  /// 会话代次：stop/换站后旧 controller 的导航回调按代次丢弃，
  /// 不让已销毁页面的 loaded/error 污染新会话状态。
  int _generation = 0;

  bool get hasSession => _controller != null;
  bool get visible => _visible;
  bool get loading => _loading;
  String? get error => _error;
  String get title => _title;
  String get siteKey => _siteKey;
  String get sourceId => _sourceId;
  int get generation => _generation;
  WebViewController? get controller => _controller;

  void _log(String message) => AppLogger.instance.info(
        message,
        screen: '媒体',
        operation: 'music-keepalive',
      );

  /// 日志用地址形态：只记 host:port/path，不记 query（可能
  /// 带凭据），与 config_page/config_qr_page 同口径。
  static String _logAddr(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return '(unparsed)';
    return '${uri.host}:${uri.port}${uri.path}';
  }

  /// 打开（或复用）保活网页并全屏呈现。
  ///
  /// [siteKey] 平台表路径传站点 key，二维码卡片路径无站点
  /// 身份传空串（此时只按 URL 判同一页）。[sourceId] 为打开
  /// 时的当前源 id，供切源停播判定；为空时不参与切源判定。
  void open({
    required String title,
    required String url,
    required String siteKey,
    required String sourceId,
  }) {
    final samePage = _controller != null &&
        (_url == url ||
            (siteKey.isNotEmpty &&
                _siteKey == siteKey &&
                _sourceId == sourceId));
    if (samePage) {
      // 同一站重开：只重新呈现，绝不重载——重载会打断播放，
      // 正是本轮要修的问题。标题以最新站名为准。
      if (title.isNotEmpty) _title = title;
      // 身份补全：二维码卡先开（siteKey 空）后平台表重开
      // 同一页时补上站点身份，平台表「保活中」标识与切源
      // 判定才对得上；空值不覆盖已有身份。
      if (siteKey.isNotEmpty) _siteKey = siteKey;
      if (sourceId.isNotEmpty) _sourceId = sourceId;
      _visible = true;
      _log('[stage=music-keepalive] resume reused=true '
          'siteKey=$_siteKey addr=${_logAddr(_url)}');
      notifyListeners();
      return;
    }
    final replaced = _controller;
    if (replaced != null) {
      _log('[stage=music-keepalive] stop reason=replace '
          'siteKey=$_siteKey addr=${_logAddr(_url)}');
      // 旧页先 about:blank 掐断音频，再由代次 key 换掉
      // WebViewWidget 销毁旧平台视图，不与新页同时出声。
      unawaited(replaced.loadRequest(Uri.parse('about:blank')));
    }
    final generation = ++_generation;
    _title = title;
    _siteKey = siteKey;
    _sourceId = sourceId;
    _url = url;
    _visible = true;
    _loading = true;
    _error = null;
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.black)
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageFinished: (_) {
            if (generation != _generation) return;
            _log('[stage=music-keepalive] loaded siteKey=$_siteKey '
                'addr=${_logAddr(_url)}');
            _loading = false;
            _error = null;
            notifyListeners();
          },
          onWebResourceError: (error) {
            // 只把主框架失败呈现为错误态，子资源失败不遮整页
            // （与 config_page/html_home_page 同口径）。
            if (error.isForMainFrame != true) return;
            if (generation != _generation) return;
            AppLogger.instance.warn(
              '[stage=music-keepalive] error siteKey=$_siteKey '
              'addr=${_logAddr(_url)} code=${error.errorCode} '
              'type=${error.errorType}',
              screen: '媒体',
              operation: 'music-keepalive',
            );
            _loading = false;
            _error = '页面加载失败（错误码 ${error.errorCode}），请重试';
            notifyListeners();
          },
        ),
      )
      ..loadRequest(Uri.parse(url));
    _controller = controller;
    _log('[stage=music-keepalive] open siteKey=$siteKey '
        'addr=${_logAddr(url)}');
    notifyListeners();
  }

  /// 左上角返回：只隐藏覆盖层，WebView 留在树里继续播，
  /// 迷你条随之出现。绝不在此销毁/重载。
  void hide() {
    if (_controller == null || !_visible) return;
    _visible = false;
    _log('[stage=music-keepalive] back siteKey=$_siteKey '
        'addr=${_logAddr(_url)}');
    notifyListeners();
  }

  /// 迷你条点按：重新呈现同一 WebView（不重载）。
  void show() {
    if (_controller == null || _visible) return;
    _visible = true;
    _log('[stage=music-keepalive] resume reused=true '
        'siteKey=$_siteKey addr=${_logAddr(_url)}');
    notifyListeners();
  }

  /// 刷新当前页（顶栏刷新钮/错误态重试）：同一 controller
  /// reload，页面状态按网页自身刷新语义走。
  void reload() {
    final controller = _controller;
    if (controller == null) return;
    _loading = true;
    _error = null;
    _log('[stage=music-keepalive] reload siteKey=$_siteKey '
        'addr=${_logAddr(_url)}');
    notifyListeners();
    unawaited(controller.reload());
  }

  /// 停止并销毁：先 about:blank 掐断音频，再移除
  /// WebViewWidget（controller 置空后覆盖层不再挂它）。
  /// [reason]：user（迷你条/顶栏停止）/ source-switch（切源，
  /// 见类注释）/ replace 已在 open 内单独记日志不走这里。
  void stop({String reason = 'user'}) {
    final controller = _controller;
    if (controller == null) return;
    _log('[stage=music-keepalive] stop reason=$reason '
        'siteKey=$_siteKey addr=${_logAddr(_url)}');
    _generation++;
    _controller = null;
    _visible = false;
    _loading = false;
    _error = null;
    _title = '';
    _siteKey = '';
    _sourceId = '';
    _url = '';
    unawaited(controller.loadRequest(Uri.parse('about:blank')));
    notifyListeners();
  }
}

/// 保活覆盖层：常驻 MainShell Stack 顶层（Positioned.fill）。
///
/// 结构不变量（保活的关键）：有会话期间 WebViewWidget 永远
/// 在同一位置、同一包装（Padding>IgnorePointer>Opacity）里，
/// 可见/隐藏只改 opacity、ignore 与顶部 padding，元素不
/// 重建、平台视图不销毁；背景层/顶栏/迷你条/加载/错误层
/// 都是它之后的兄弟，条件增删不触碰 WebView 元素。
/// 无会话时整层 IgnorePointer 不挡任何触摸。
class MusicKeepAliveOverlay extends StatelessWidget {
  const MusicKeepAliveOverlay({super.key});

  /// 全屏顶栏高度（MainShell 已 SafeArea 处理状态栏，此处
  /// 只算栏本身）；隐藏时 WebView 顶部 padding 收回 0，
  /// 保持全尺寸（opacity 0），页面不因缩小触发暂停逻辑。
  static const double _headerHeight = 52;

  /// 迷你条距底：MainShell 内容区底部预留 78（胶囊底栏），
  /// 迷你条坐在其上方 8pt，不挡底栏胶囊与搜索钮。
  static const double _miniBottom = 86;

  @override
  Widget build(BuildContext context) {
    final keepAlive = MusicKeepAlive.instance;
    return AnimatedBuilder(
      animation: keepAlive,
      builder: (context, _) {
        final controller = keepAlive.controller;
        if (controller == null) {
          return const IgnorePointer(child: SizedBox.expand());
        }
        final visible = keepAlive.visible;
        return Stack(
          children: [
            // 全屏态不透明黑底（隐藏时透明，不遮媒体页）；
            // 常驻同槽位，只改颜色不增删元素。
            Positioned.fill(
              child: IgnorePointer(
                child: ColoredBox(
                  color: visible ? Colors.black : Colors.transparent,
                ),
              ),
            ),
            // WebView 本体：见类注释结构不变量。key 带代次，
            // 换站/stop 后重开才重建，同会话显隐不重建。
            Positioned.fill(
              child: Padding(
                padding: EdgeInsets.only(top: visible ? _headerHeight : 0),
                child: IgnorePointer(
                  ignoring: !visible,
                  child: Opacity(
                    opacity: visible ? 1 : 0,
                    child: WebViewWidget(
                      key: ValueKey<int>(keepAlive.generation),
                      controller: controller,
                    ),
                  ),
                ),
              ),
            ),
            if (visible) _buildHeader(keepAlive),
            if (visible && keepAlive.loading)
              const Center(child: CircularProgressIndicator()),
            if (visible && keepAlive.error != null)
              _buildError(keepAlive),
            if (!visible) _buildMiniBar(keepAlive),
          ],
        );
      },
    );
  }

  /// 全屏顶栏：左上角返回（只隐藏不停止，见 hide）+ 站名 +
  /// 刷新 + 停止并关闭。与 ConfigPage 的 AppBar 同观感
  /// （黑底白字），414pt 内标题省略不挤按钮。
  Widget _buildHeader(MusicKeepAlive keepAlive) {
    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      height: _headerHeight,
      child: ColoredBox(
        color: Colors.black,
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.arrow_back, color: Colors.white),
              tooltip: '返回（继续播放）',
              onPressed: keepAlive.hide,
            ),
            Expanded(
              child: Text(
                keepAlive.title.isEmpty ? '网页' : keepAlive.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.refresh, color: Colors.white),
              tooltip: '刷新',
              onPressed: keepAlive.reload,
            ),
            IconButton(
              icon: const Icon(Icons.stop_circle_outlined,
                  color: Colors.white),
              tooltip: '停止并关闭',
              onPressed: () => keepAlive.stop(),
            ),
          ],
        ),
      ),
    );
  }

  /// 主框架加载失败态（与 ConfigPage 同口径）：重试走同一
  /// controller reload，返回只隐藏（迷你条仍可回来重试）。
  Widget _buildError(MusicKeepAlive keepAlive) {
    return Positioned.fill(
      top: _headerHeight,
      child: ColoredBox(
        color: Colors.black,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error_outline,
                    size: 48, color: Colors.orange),
                const SizedBox(height: 12),
                const Text('页面不可用',
                    style: TextStyle(color: Colors.white)),
                const SizedBox(height: 8),
                Text(
                  keepAlive.error!,
                  textAlign: TextAlign.center,
                  style:
                      const TextStyle(fontSize: 12, color: Colors.grey),
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: keepAlive.reload,
                  child: const Text('重试'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 迷你播放条：站名原名 + 「网页保活中 · 点按回到页面」
  /// （不编造曲名/进度，见类注释诚实边界）+ 停止钮。
  /// 整条点按回全屏页；停止钮单独命中、停并销毁。
  /// 位置在底栏胶囊上方（_miniBottom），不挡底栏/胶囊。
  Widget _buildMiniBar(MusicKeepAlive keepAlive) {
    return Positioned(
      left: 14,
      right: 14,
      bottom: _miniBottom,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: keepAlive.show,
          child: Container(
            height: 54,
            padding: const EdgeInsets.fromLTRB(14, 0, 6, 0),
            decoration: BoxDecoration(
              color: AppTheme.darkChip.withOpacity(0.96),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                  color: Colors.white.withOpacity(0.14), width: 0.8),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withOpacity(0.35),
                  blurRadius: 16,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: AppTheme.pink,
                    borderRadius: BorderRadius.circular(9),
                  ),
                  child: const Icon(Icons.music_note,
                      color: Colors.white, size: 19),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        keepAlive.title.isEmpty ? '网页' : keepAlive.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        keepAlive.error != null
                            ? '加载失败 · 点按查看'
                            : '网页保活中 · 点按回到页面',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            color: Colors.white60, fontSize: 12),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.stop_circle_outlined,
                      color: Colors.white),
                  tooltip: '停止并关闭',
                  onPressed: () => keepAlive.stop(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
