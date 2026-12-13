import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../api/douban_service.dart';
import '../../core/app_toast.dart';
import '../../core/channels/cat_bridge.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/play_result.dart';
import '../../core/models/video_item.dart';
import '../../data/local_source_store.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import '../../player/play_url_guard.dart';
import '../../player/player_session.dart';
import '../../widgets/theme.dart';
import '../detail/video_detail_page.dart';
import '../player/player_page.dart';
import '../player/push_play_sheet.dart';
import '../search/search_page.dart';
import 'source_switch_sheet.dart';

/// R57：HTML 网页源的媒体页整页显示（对齐 biecuile「HTML
/// 网页」：网页整页显示在首页，注入与 OK 影视 / FongMi 一样
/// 的 window.fm 接口，页面里的「交给原生播放」用本应用
/// 播放器）。
///
/// 桥注入时序（诚实边界，R58 复核）：webview_flutter
/// 4.13 没有 document-start 用户脚本入口（无
/// WKUserScript / injectionTime 通道；原生
/// CatConfigWebViewPlugin 只是 canOpen 空壳），无法做到
/// atDocumentStart。最早可行注入是 onPageStarted（导航
/// 已提交、页面脚本可能已部分执行），onPageFinished 再
/// 注入一次（已装则只重发 fmsdk 就绪事件）。兜底：桥
/// 装好后会重放页面预先排队的 window.__fmEarlyCalls
/// （[[method, args], ...] 约定）；页面若在自身脚本最
/// 早期同步读 window.fm 仍可能读不到，应监听 fmsdk
/// 事件或在用户交互时调用——这是 WebHome 系网页源的
/// 通行写法。JS 通道 CatFlixFm 本身由插件在文档创建时
/// 注册，fm 一旦定义即可用，无额外就绪等待。
///
/// 保活：MainShell 在当前源为 HTML 时以 Offstage 保持媒体
/// 页挂载，切 tab 回来不重载网页（见 main_shell.dart）。
class HtmlHomePage extends StatefulWidget {
  const HtmlHomePage({super.key, required this.entry, required this.store});

  final SubscriptionEntry entry;
  final Store store;

  @override
  State<HtmlHomePage> createState() => _HtmlHomePageState();
}

class _HtmlHomePageState extends State<HtmlHomePage> {
  WebViewController? _controller;
  bool _loading = true;
  int _progress = 0;
  String? _error;
  String _currentUrl = '';
  bool _canGoBack = false;
  bool _canGoForward = false;

  /// fm.cache 的本机镜像（按源隔离，SharedPreferences
  /// 'html.fm.cache.<entryId>' 一份 JSON）。注入时把镜像
  /// 嵌进桥脚本，页面侧 cache.get 可同步读；set/remove
  /// 更新镜像并回 Dart 落盘。
  Map<String, dynamic> _fmCache = <String, dynamic>{};

  String get _cacheKey => 'html.fm.cache.${widget.entry.id}';

  /// R58 日志降噪：fm.req 同 host 高频调用合并计数。
  /// 每 host 一个 5 秒窗口：窗口首条立即记一行，其余只
  /// 计数，窗口结束（或页面销毁）时若总数 >1 再记一行
  /// 汇总。失败行（超时/网络/HTTP>=400）不走采样，恒记。
  final Map<String, int> _fmReqWindowCounts = <String, int>{};
  final Map<String, Timer> _fmReqWindowTimers = <String, Timer>{};

  /// R60 日志降噪：fm.res 同 host+结果 5 秒合并计数
  /// （R59 一页 106 条「无本地网关」+ 130 条 window.fm
  /// 调用行刷屏）。首条记结果（proxied/回退 reason），
  /// 窗口结束总数 >1 记一行汇总；window.fm 通用调用行
  /// 对 res 不再逐条记，与本行合并为一条。
  final Map<String, int> _fmResWindowCounts = <String, int>{};
  final Map<String, Timer> _fmResWindowTimers = <String, Timer>{};

  void _noteFmRes(String host, String outcome) {
    final key = '$host|$outcome';
    final count = (_fmResWindowCounts[key] ?? 0) + 1;
    _fmResWindowCounts[key] = count;
    if (count > 1) return;
    AppLogger.instance.info(
      'fm.res[stage=html-fm-res] host=$host outcome=$outcome'
      '（同 host 同结果 5 秒内后续合并计数）',
      screen: '媒体',
      operation: 'htmlSource',
    );
    _fmResWindowTimers[key] = Timer(const Duration(seconds: 5), () {
      _fmResWindowTimers.remove(key);
      final total = _fmResWindowCounts.remove(key) ?? 1;
      if (total > 1) {
        AppLogger.instance.info(
          'fm.res 高频合并[stage=html-fm-res] host=$host outcome=$outcome '
          'window=5s count=$total（首条已记，其余 ${total - 1} 条合并）',
          screen: '媒体',
          operation: 'htmlSource',
        );
      }
    });
  }

  @override
  void dispose() {
    for (final timer in _fmReqWindowTimers.values) {
      timer.cancel();
    }
    _fmReqWindowTimers.clear();
    for (final entry in _fmReqWindowCounts.entries) {
      if (entry.value > 1) {
        AppLogger.instance.info(
          'fm.req 高频合并[stage=html-fm-req] host=${entry.key} '
          'window=5s count=${entry.value}（首条已记，其余合并；页面销毁时汇总）',
          screen: '媒体',
          operation: 'htmlSource',
        );
      }
    }
    _fmReqWindowCounts.clear();
    for (final timer in _fmResWindowTimers.values) {
      timer.cancel();
    }
    _fmResWindowTimers.clear();
    for (final entry in _fmResWindowCounts.entries) {
      if (entry.value > 1) {
        AppLogger.instance.info(
          'fm.res 高频合并[stage=html-fm-res] key=${entry.key} '
          'window=5s count=${entry.value}（首条已记，其余合并；页面销毁时汇总）',
          screen: '媒体',
          operation: 'htmlSource',
        );
      }
    }
    _fmResWindowCounts.clear();
    super.dispose();
  }

  /// 记录一次 fm.req 调用（采样）：首条记行，后续计数。
  void _noteFmReqCall(String host) {
    final count = (_fmReqWindowCounts[host] ?? 0) + 1;
    _fmReqWindowCounts[host] = count;
    if (count > 1) return;
    AppLogger.instance.info(
      'window.fm 调用[stage=html-fm] method=req host=$host'
      '（同 host 5 秒内后续调用合并计数，失败行不采样）',
      screen: '媒体',
      operation: 'htmlSource',
    );
    _fmReqWindowTimers[host] = Timer(const Duration(seconds: 5), () {
      _fmReqWindowTimers.remove(host);
      final total = _fmReqWindowCounts.remove(host) ?? 1;
      if (total > 1) {
        AppLogger.instance.info(
          'fm.req 高频合并[stage=html-fm-req] host=$host '
          'window=5s count=$total（首条已记，其余 ${total - 1} 条合并）',
          screen: '媒体',
          operation: 'htmlSource',
        );
      }
    });
  }

  @override
  void initState() {
    super.initState();
    unawaited(_init());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // R87：WebView 容器底随主题（网页本身不动）；主题
    // 切换时同步已建 controller，未建时 _init 建时带上。
    final controller = _controller;
    if (controller != null) {
      unawaited(controller.setBackgroundColor(context.pageBg));
    }
  }

  Future<void> _init() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cacheKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          _fmCache = decoded.cast<String, dynamic>();
        }
      }
    } catch (_) {
      _fmCache = <String, dynamic>{};
    }
    if (!mounted) return;
    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      // R87：容器底随主题，加载前/overscroll 不露黑底。
      ..setBackgroundColor(context.pageBg)
      ..addJavaScriptChannel(
        'CatFlixFm',
        onMessageReceived: (message) => unawaited(_onFmMessage(message.message)),
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onProgress: (progress) {
            if (mounted) setState(() => _progress = progress);
          },
          onPageStarted: (url) {
            if (!mounted) return;
            setState(() {
              _loading = true;
              _error = null;
              _currentUrl = url;
            });
            unawaited(_injectBridge());
          },
          onPageFinished: (url) {
            if (!mounted) return;
            setState(() {
              _loading = false;
              _progress = 100;
              _currentUrl = url;
            });
            // 第二次注入：页面脚本此时都已注册监听，重发
            // fmsdk 就绪事件给等事件的页面。
            unawaited(_injectBridge());
            unawaited(_refreshNavState());
          },
          onUrlChange: (change) {
            final url = change.url;
            if (url != null && mounted) {
              setState(() => _currentUrl = url);
            }
            unawaited(_refreshNavState());
          },
          onWebResourceError: (error) {
            // 只把主框架失败呈现为整页错误态；子资源（图片/
            // 脚本）失败不遮整页。
            if (error.isForMainFrame != true) return;
            AppLogger.instance.warn(
              'HTML 网页加载失败[stage=html-load] '
              'host=${Uri.tryParse(_currentUrl)?.host ?? ''} '
              'code=${error.errorCode} ${error.description}',
              screen: '媒体',
              operation: 'htmlSource',
            );
            if (!mounted) return;
            setState(() {
              _loading = false;
              _error = '网页加载失败（${error.description}）';
            });
          },
          onNavigationRequest: (request) {
            final uri = Uri.tryParse(request.url);
            final scheme = uri?.scheme.toLowerCase() ?? '';
            const allowed = <String>{
              'http',
              'https',
              'file',
              'about',
              'data',
              'blob',
            };
            if (allowed.contains(scheme)) {
              return NavigationDecision.navigate;
            }
            // R59：push:// 网盘分享链接不拦截了事，转统一
            // 网盘解析（候选站 detail→play），解析不了弹诚实
            // 提示+复制，见 push_play_sheet.dart。
            if (scheme == 'push') {
              unawaited(PushPlaySheet.show(context,
                  store: widget.store, url: request.url));
              return NavigationDecision.prevent;
            }
            // 外部 App scheme（intent://、weixin:// 等）不放行
            // 也不假装打开，明示拦截；日志只记 scheme+host。
            AppLogger.instance.warn(
              'HTML 网页外部链接已拦截[stage=html-nav] '
              'scheme=$scheme host=${uri?.host ?? ''}',
              screen: '媒体',
              operation: 'htmlSource',
            );
            if (mounted) {
              showAppToast(context, '已拦截外部链接（$scheme://），未打开其他应用',
                  isError: true);
            }
            return NavigationDecision.prevent;
          },
        ),
      );
    setState(() => _controller = controller);
    await _loadEntry(controller);
  }

  /// 加载入口：本地 .html 读 localsources 主副本（loadFile，
  /// 相对资源按主副本目录解析）；远程加载条目地址。
  Future<void> _loadEntry(WebViewController controller) async {
    final entry = widget.entry;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    if (entry.isLocal) {
      final abs = await LocalSourceStore.entryFileAbs(entry);
      if (abs == null || !await File(abs).exists()) {
        AppLogger.instance.error(
          'HTML 本地源文件不存在[stage=html-local] entry=${entry.name}',
          screen: '媒体',
          operation: 'htmlSource',
        );
        if (!mounted) return;
        setState(() {
          _loading = false;
          _error = '本地 HTML 文件不存在（可能已被清理），请删除该源后重新导入';
        });
        return;
      }
      _currentUrl = Uri.file(abs).toString();
      await controller.loadFile(abs);
      return;
    }
    final uri = Uri.tryParse(entry.address.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'HTML 网页地址无效，应为 http(s):// 开头的完整地址';
      });
      return;
    }
    _currentUrl = uri.toString();
    AppLogger.instance.info(
      'HTML 网页源加载[stage=html-load] name=${entry.name} host=${uri.host}',
      screen: '媒体',
      operation: 'htmlSource',
    );
    await controller.loadRequest(uri);
  }

  Future<void> _refreshNavState() async {
    final controller = _controller;
    if (controller == null) return;
    try {
      final back = await controller.canGoBack();
      final forward = await controller.canGoForward();
      if (!mounted) return;
      setState(() {
        _canGoBack = back;
        _canGoForward = forward;
      });
    } catch (_) {}
  }

  // ---------- window.fm 桥 ----------

  Future<void> _injectBridge() async {
    final controller = _controller;
    if (controller == null) return;
    final script = _bridgeScript.replaceFirstMapped(
      '__CATFLIX_FM_CACHE__',
      (_) => jsonEncode(_fmCache),
    );
    try {
      await controller.runJavaScript(script);
    } catch (e) {
      AppLogger.instance.warn(
        'window.fm 注入失败[stage=html-bridge] '
        'host=${Uri.tryParse(_currentUrl)?.host ?? ''} ${e.runtimeType}',
        screen: '媒体',
        operation: 'htmlSource',
      );
    }
  }

  /// 桥脚本：与 WebHome/FongMi 系 window.fm 兼容的子集，
  /// 签名宽容（位置参数或对象参数都原样转发 Dart 解析）。
  /// fm.req/fm.res 返回 Promise；fm.cache.get 同步读镜像。
  ///
  /// R58：req 的 JS 侧兜底超时按 Dart 侧实际预算计算
  ///（页面 timeout 归一化：<=120 视为秒；单次尝试下限
  /// 15s、上限 60s；超时/网络错误可能重试一次），JS
  /// 兜底 = 单次预算×2+10s，避免 Dart 还在重试、JS 已
  /// 先以 timeout  resolve 把盘搜结果吞掉。装桥后重放
  /// window.__fmEarlyCalls 早期调用队列（兜底约定）。
  static const String _bridgeScript = r'''
(function () {
  if (window.__catflixFmInstalled) {
    try {
      window.dispatchEvent(new CustomEvent('fmsdk', { detail: window.fmsdk }));
      document.dispatchEvent(new CustomEvent('fmsdk', { detail: window.fmsdk }));
    } catch (e) {}
    return;
  }
  window.__catflixFmInstalled = true;
  var pending = {};
  var seq = 0;
  var cacheMirror = __CATFLIX_FM_CACHE__;
  function send(method, args, id) {
    try {
      CatFlixFm.postMessage(JSON.stringify({ method: method, args: args || [], id: id || null }));
    } catch (e) {}
  }
  function callTimeoutMs(options) {
    var t = options ? Number(options.timeout) : NaN;
    var attempt;
    if (!isFinite(t) || t <= 0) {
      attempt = 20000;
    } else {
      if (t <= 120) t = t * 1000;
      attempt = Math.max(25000, Math.min(60000, t));
    }
    return attempt * 2 + 10000;
  }
  function call(method, args, options) {
    return new Promise(function (resolve) {
      var id = 'fm' + (++seq) + '_' + Date.now();
      pending[id] = resolve;
      send(method, args, id);
      setTimeout(function () {
        if (pending[id]) {
          delete pending[id];
          resolve({ ok: false, status: 0, statusCode: 0, code: 0, headers: {}, header: {}, body: '', data: '', text: '', content: '', responseText: '', json: null, result: '', statusText: '', error: 'timeout' });
        }
      }, callTimeoutMs(options));
    });
  }
  window.__catflixFmResolve = function (id, json) {
    var resolve = pending[id];
    if (!resolve) return;
    delete pending[id];
    try { resolve(JSON.parse(json)); } catch (e) { resolve({ ok: false, error: String(e) }); }
  };
  function normUrlOptions(url, options) {
    if (url && typeof url === 'object') {
      var merged = {};
      for (var k in url) merged[k] = url[k];
      if (options && typeof options === 'object') {
        for (var k2 in options) merged[k2] = options[k2];
      }
      return [merged.url || '', merged];
    }
    return [url, options || {}];
  }
  var fm = {
    version: '1.0',
    platform: 'ios',
    play: function () { send('play', Array.prototype.slice.call(arguments)); return Promise.resolve(true); },
    search: function () { send('search', Array.prototype.slice.call(arguments)); return Promise.resolve(true); },
    vod: function () { send('vod', Array.prototype.slice.call(arguments)); return Promise.resolve(true); },
    req: function (url, options) {
      var pair = normUrlOptions(url, options);
      return call('req', pair, pair[1]);
    },
    res: function (url, options) {
      var pair = normUrlOptions(url, options);
      return call('res', pair, pair[1]).then(function (r) {
        return (r && r.url) ? r.url : pair[0];
      });
    },
    toast: function (msg) {
      if (msg && typeof msg === 'object') {
        msg = msg.msg || msg.message || msg.text || '';
      }
      send('toast', [String(msg == null ? '' : msg)]);
    },
    cache: {
      get: function (key) { return cacheMirror[key]; },
      set: function (key, value) {
        cacheMirror[key] = value;
        send('cacheSet', [key, value]);
        return Promise.resolve(true);
      },
      remove: function (key) {
        delete cacheMirror[key];
        send('cacheRemove', [key]);
        return Promise.resolve(true);
      },
      clear: function () {
        cacheMirror = {};
        send('cacheClear', []);
        return Promise.resolve(true);
      }
    }
  };
  // R62 页面取证补齐：vvee 页用 fm.pan.play({diskType,
  // url,password,title}) 播盘搜结果，转发既有 play 通道
  // （Dart 侧按网盘链接走 push 解析）；fm.pan.check 无
  // 后端故不提供，页面 canCheckPanLinks 自行判 false。
  // fm.ui/config/site/history 给诚实空值，避免页面
  // TypeError 中断初始化（driveCheck=false、key=''）。
  fm.pan = {
    play: function () { send('play', Array.prototype.slice.call(arguments)); return Promise.resolve(true); }
  };
  fm.ui = {
    getViewport: function () { return Promise.resolve({ chromeMode: '' }); },
    setChrome: function () { return Promise.resolve(true); }
  };
  fm.config = function () { return Promise.resolve({ driveCheck: false }); };
  fm.site = function () { return Promise.resolve({ key: '' }); };
  fm.history = function () { return Promise.resolve([]); };
  fm.cache.delete = fm.cache.remove;
  fm.getCache = fm.cache.get;
  fm.setCache = fm.cache.set;
  fm.removeCache = fm.cache.remove;
  window.fm = fm;
  window.fmsdk = { version: '1.0', platform: 'ios', ready: true };
  try {
    var early = window.__fmEarlyCalls;
    if (early && early.length) {
      window.__fmEarlyCalls = [];
      for (var i = 0; i < early.length; i++) {
        var item = early[i];
        if (item && typeof fm[item[0]] === 'function') {
          fm[item[0]].apply(null, item[1] || []);
        }
      }
    }
  } catch (e) {}
  try {
    window.dispatchEvent(new CustomEvent('fmsdk', { detail: window.fmsdk }));
    document.dispatchEvent(new CustomEvent('fmsdk', { detail: window.fmsdk }));
  } catch (e) {}
})();
''';

  Future<void> _onFmMessage(String raw) async {
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final map = decoded.cast<String, dynamic>();
    final method = (map['method'] ?? '').toString();
    final id = map['id']?.toString();
    final args = map['args'] is List ? map['args'] as List : const <dynamic>[];
    // 日志只记方法 + host，绝不记完整 URL/参数（可能带
    // 签名）。R58：req 高频调用按目标 host 采样合并
    //（nostr 等轮询曾刷屏），其余方法逐条记。
    if (method == 'req') {
      _noteFmReqCall(_fmReqHost(args));
    } else if (method == 'res') {
      // R60：res 不记通用调用行，由 _fmRes 的采样结果行
      // （host+outcome，5 秒合并）承载，避免双行刷屏。
    } else {
      AppLogger.instance.info(
        'window.fm 调用[stage=html-fm] method=$method '
        'host=${Uri.tryParse(_currentUrl)?.host ?? ''}',
        screen: '媒体',
        operation: 'htmlSource',
      );
    }
    switch (method) {
      case 'play':
        _fmPlay(args);
        break;
      case 'search':
        _fmSearch(args);
        break;
      case 'vod':
        _fmVod(args);
        break;
      case 'toast':
        var msg = '';
        if (args.isNotEmpty) {
          final first = args.first;
          if (first is Map) {
            final map = first.cast<String, dynamic>();
            msg = (map['msg'] ?? map['message'] ?? map['text'] ?? '')
                .toString();
          } else {
            msg = first.toString();
          }
        }
        if (mounted && msg.isNotEmpty) showAppToast(context, msg);
        break;
      case 'req':
        final result = await _fmReq(args);
        await _resolveFm(id, result);
        break;
      case 'res':
        await _resolveFm(id, await _fmRes(args));
        break;
      case 'cacheSet':
        if (args.length >= 2) {
          _fmCache[args[0].toString()] = args[1];
          await _persistFmCache();
        }
        break;
      case 'cacheRemove':
        if (args.isNotEmpty) {
          _fmCache.remove(args[0].toString());
          await _persistFmCache();
        }
        break;
      case 'cacheClear':
        _fmCache = <String, dynamic>{};
        await _persistFmCache();
        break;
      default:
        AppLogger.instance.warn(
          'window.fm 未知方法[stage=html-fm] method=$method',
          screen: '媒体',
          operation: 'htmlSource',
        );
    }
  }

  Future<void> _resolveFm(String? id, Map<String, dynamic> result) async {
    final controller = _controller;
    if (controller == null || id == null || id.isEmpty) return;
    try {
      await controller.runJavaScript(
        'window.__catflixFmResolve && '
        'window.__catflixFmResolve(${jsonEncode(id)}, ${jsonEncode(jsonEncode(result))});',
      );
    } catch (_) {}
  }

  Future<void> _persistFmCache() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey, jsonEncode(_fmCache));
    } catch (_) {}
  }

  /// 宽容解析 fm.play：(url, title?, options?) 或单对象
  /// {url, title, headers, pic, wallPic}；options 亦可含
  /// title/headers/pic/wallPic。
  /// R65：vvee 页 fm.pan.play({diskType, url, password,
  /// title})——password 是独立字段（见桥内 fm.pan 注释），
  /// 此前 absorbOptions 不读，白白丢了提取码；现读出并经
  /// _playUrl → PushPlaySheet.show → 各站 detail 透传。
  /// 只记 hasPwd（是否带提取码），绝不记提取码本身。
  /// 若某页把提取码拼在 URL 里，不在此拆 URL（原样透传）。
  void _fmPlay(List<dynamic> args) {
    var url = '';
    var title = '';
    var headers = <String, String>{};
    var hasPic = false;
    var password = '';
    var diskType = '';
    void absorbOptions(Object? raw) {
      if (raw is! Map) return;
      final map = raw.cast<String, dynamic>();
      if (url.isEmpty) url = (map['url'] ?? '').toString().trim();
      if (title.isEmpty) {
        title = (map['title'] ?? map['name'] ?? '').toString().trim();
      }
      headers = {...headers, ..._headersFrom(map['headers'] ?? map['header'])};
      if ((map['pic'] ?? '').toString().isNotEmpty ||
          (map['wallPic'] ?? '').toString().isNotEmpty) {
        hasPic = true;
      }
      if (password.isEmpty) {
        password =
            (map['password'] ?? map['pwd'] ?? '').toString().trim();
      }
      if (diskType.isEmpty) {
        diskType =
            (map['diskType'] ?? map['disk_type'] ?? '').toString().trim();
      }
    }

    if (args.isNotEmpty) {
      final first = args[0];
      if (first is Map) {
        absorbOptions(first);
      } else {
        url = first.toString().trim();
      }
    }
    if (args.length >= 2) {
      final second = args[1];
      if (second is Map) {
        absorbOptions(second);
      } else if (title.isEmpty) {
        title = second.toString().trim();
      }
    }
    if (args.length >= 3) absorbOptions(args[2]);
    AppLogger.instance.info(
      'fm.play[stage=html-fm-play] host=${Uri.tryParse(url)?.host ?? ''} '
      'headers=${headers.keys.join(',')} hasPic=$hasPic '
      'hasPwd=${password.isNotEmpty} diskType=$diskType',
      screen: '媒体',
      operation: 'htmlSource',
    );
    _playUrl(url, title, headers, password: password);
  }

  void _fmSearch(List<dynamic> args) {
    var keyword = '';
    if (args.isNotEmpty) {
      final first = args[0];
      if (first is Map) {
        final map = first.cast<String, dynamic>();
        keyword =
            (map['keyword'] ?? map['title'] ?? map['name'] ?? '').toString();
      } else {
        keyword = first.toString();
      }
    }
    keyword = keyword.trim();
    if (keyword.isEmpty) {
      if (mounted) showAppToast(context, 'fm.search 关键词为空', isError: true);
      return;
    }
    _openSearch(keyword);
  }

  /// fm.vod(siteKey, vodId, title, pic)：CatFlix 无「按
  /// siteKey+vodId 直达详情」的网页源语义（站点清单属于
  /// 当前猫源，与网页源无关），降级为按标题搜索并明示，
  /// 不假装直达。
  void _fmVod(List<dynamic> args) {
    var title = '';
    if (args.isNotEmpty && args[0] is Map) {
      final map = (args[0] as Map).cast<String, dynamic>();
      title = (map['title'] ?? map['name'] ?? map['vodId'] ?? '').toString();
    } else if (args.length >= 3) {
      title = args[2].toString();
    } else if (args.length >= 2) {
      title = args[1].toString();
    }
    title = title.trim();
    AppLogger.instance.warn(
      'fm.vod 降级为搜索[stage=html-fm-vod]（无站点直达语义）',
      screen: '媒体',
      operation: 'htmlSource',
    );
    if (title.isEmpty) {
      if (mounted) {
        showAppToast(context, 'fm.vod 缺少标题，无法打开', isError: true);
      }
      return;
    }
    if (mounted) showAppToast(context, '已按标题搜索「$title」');
    _openSearch(title);
  }

  void _openSearch(String keyword) {
    if (!mounted) return;
    // HTML 源无站点清单（换源时已清空），搜索池为空；明示
    // 而不打开一个必然无结果的搜索页假装可搜。
    if (widget.store.sites.isEmpty) {
      showAppToast(context, '当前是 HTML 网页源，没有可搜索的站点清单',
          isError: true);
      return;
    }
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (searchCtx) => SearchPage(
        store: widget.store,
        initialKeyword: keyword,
        onTapItem: (VideoItem item) {
          Navigator.of(searchCtx).push(MaterialPageRoute<void>(
            builder: (_) =>
                VideoDetailPage(store: widget.store, target: item),
          ));
        },
      ),
    ));
  }

  /// fm.req 目标 host（采样日志用）：位置参数或对象参数
  /// 两种形态都认；解析不出回退当前页 host。
  String _fmReqHost(List<dynamic> args) {
    if (args.isNotEmpty) {
      final first = args[0];
      final url = first is Map
          ? (first.cast<String, dynamic>()['url'] ?? '').toString()
          : first.toString();
      final host = Uri.tryParse(url.trim())?.host ?? '';
      if (host.isNotEmpty) return host;
    }
    return Uri.tryParse(_currentUrl)?.host ?? '';
  }

  /// R58 fm.req 超时归一化。
  ///
  /// R57 真机证据：api.tmdb.org / so.252035.xyz（盘搜）
  /// 约 1 秒即 TimeoutException。代码审计：默认超时本是
  /// 20s，但页面传 timeout 时 `clamp(1000, 60000)` 把
  /// 下限压到 1s——页面传了短 timeout（或以秒为单位的
  /// 小数值被当毫秒）即被原样执行，慢接口必超时。
  /// 归一化：未传/无效 → 20s；<=120 视为秒（×1000）；
  /// 其余视为毫秒；最终钳制 [15s, 60s]，页面值只在
  /// 该区间内被尊重，短于 15s 一律抬到 15s。
  /// R70：R61 的盘搜 25s floor 已删——页面显式 timeout
  /// 18s 时 floor 强行拉到 25s，反而多等 7s 才报超时
  /// （2026-12-11 日志：requestedTimeout=18 timeoutMs=25000
  /// 两次 25s 超时）；页面值在 [15s, 60s] 内即按页面值执行，
  /// 超时后立即给页面可读失败，不等满 floor。JS 侧兜底
  /// callTimeoutMs 的 floor（25s→fallback 60s）不用动：
  /// 它只决定 JS 兜底 resolve 时刻，恒晚于 Dart 单次预算。
  static int _normalizeFmTimeoutMs(Object? raw) {
    if (raw is num && raw > 0) {
      final ms = raw <= 120 ? raw.toDouble() * 1000 : raw.toDouble();
      return ms.round().clamp(15000, 60000).toInt();
    }
    return 20000;
  }

  /// 超时/网络错误重试一次的 host（R57 盘搜与 TMDB 实证
  /// 超时）；其余 host 仅 GET/HEAD（幂等）重试。收到
  /// HTTP 响应（4xx/5xx）一律不重试。
  static const Set<String> _fmReqRetryHosts = <String>{
    'api.tmdb.org',
    'so.252035.xyz',
  };

  static bool _hasHeader(Map<String, String> headers, String name) {
    final lower = name.toLowerCase();
    return headers.keys.any((k) => k.toLowerCase() == lower);
  }

  /// R59 盘搜诊断：盘搜类接口（so.252035.xyz 等）成功也逐条
  /// 记状态码/耗时/响应字节数/JSON 顶层 keys（不记内容），
  /// 定位「请求成功但页面显示 0 条」是接口空回、字段形态
  /// 不符还是页面解析问题。其余 host 成功日志按 host 5 秒
  /// 采样一条（status+bytes），失败/慢成功恒记（既有）。
  static bool _isPanSearchHost(String host) {
    final h = host.toLowerCase();
    // R60 补 woggpan/wogg 类（R59 真机盘搜后端
    // woggpan.888484.xyz / woggpan.xxooo.cf 未被覆盖，
    // html-fm-req-pan 零行、403 只进了通用失败行）。
    return h == 'so.252035.xyz' ||
        h.startsWith('so.') ||
        h.contains('pansou') ||
        h.contains('pansearch') ||
        h.contains('woggpan') ||
        h.startsWith('wogg.');
  }

  final Map<String, DateTime> _fmReqSuccessLogAt = <String, DateTime>{};

  /// R60 慢成功采样：同 host 5 秒内只记首条，被省略的
  /// 条数在下一条慢成功行里以 suppressed= 汇总（R59
  /// s.chigua.media 慢成功 48 行逐条刷屏）。
  final Map<String, DateTime> _fmReqSlowLogAt = <String, DateTime>{};
  final Map<String, int> _fmReqSlowSuppressed = <String, int>{};

  /// JSON 顶层形态摘要（只 keys/长度，不记值）：Map 列前
  /// 12 个 key；List 记长度；其余记 non-json/empty。
  static String _jsonShape(String body) {
    final trimmed = body.trim();
    if (trimmed.isEmpty) return 'empty';
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final keys = decoded.keys.map((k) => k.toString()).take(12).join(',');
        return 'keys=[$keys]';
      }
      if (decoded is List) return 'listLen=${decoded.length}';
      return 'json=${decoded.runtimeType}';
    } catch (_) {
      return 'non-json';
    }
  }

  /// fm.req(url, options)：Dart 侧 http 请求（只 http/https），
  /// 返回 {ok,status,statusCode,headers,header,body,data,
  /// url,error}（别名字段兼容不同页面预期）。options 宽容：
  /// method/headers|header/body|data/timeout；url 亦可为
  /// 对象 {url, ...options}。重定向跟随（最多 5 跳）。
  /// 页面未给的头按浏览器 fetch 语义补：User-Agent（iPhone
  /// Safari 串）、Referer（当前页）、POST 的 Origin、
  /// Accept。页面给的 UA/Referer/Cookie 等原样透传。
  /// WebView 会话 Cookie 不自动携带（插件无 cookie 读取
  /// 通道，且跨域自动带 cookie 有泄露风险）；页面需带
  /// cookie 时应在 headers 里显式传 Cookie。
  Future<Map<String, dynamic>> _fmReq(List<dynamic> args) async {
    Map<String, dynamic> fail(String error, {int elapsedMs = 0}) =>
        <String, dynamic>{
          'ok': false,
          'status': 0,
          'statusCode': 0,
          'code': 0,
          'headers': <String, String>{},
          'header': <String, String>{},
          'body': '',
          'data': '',
          'text': '',
          'content': '',
          'responseText': '',
          'json': null,
          'result': '',
          'statusText': '',
          'url': '',
          'error': error,
          'elapsedMs': elapsedMs,
        };
    if (args.isEmpty) return fail('missing url');
    var url = '';
    var options = <String, dynamic>{};
    final first = args[0];
    if (first is Map) {
      options = first.cast<String, dynamic>();
      url = (options['url'] ?? '').toString().trim();
    } else {
      url = first.toString().trim();
    }
    if (args.length >= 2 && args[1] is Map) {
      options = <String, dynamic>{
        ...options,
        ...(args[1] as Map).cast<String, dynamic>(),
      };
      if (url.isEmpty) url = (options['url'] ?? '').toString().trim();
    }
    var uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return fail('only http/https allowed');
    }
    final method =
        (options['method'] ?? 'GET').toString().trim().toUpperCase();
    // R62 页面取证（vvee 单文件页 panFetch）：传
    // responseType:'json' 时页面 return res.body 后直接
    // 读 body.data.merged_by_type，预期 body 为已解析
    // 对象；传 'text' 时页面自行 JSON.parse(body)。
    // 此前桥忽略 responseType、body 恒回字符串，
    // body.data 恒 undefined → 盘搜恒 0 条（真机实证：
    // 200/apiCode=0/dataKeys=2 仍显示暂无资源）。
    final responseType =
        (options['responseType'] ?? '').toString().trim().toLowerCase();
    final headers = _headersFrom(options['headers'] ?? options['header']);
    // R59 别名兼容：params/query 对象合并进 query（部分页面
    // 如此传盘搜关键词）；json 对象作为 JSON body。
    final extraQuery = options['params'] ?? options['query'];
    if (extraQuery is Map && extraQuery.isNotEmpty) {
      uri = uri.replace(queryParameters: <String, String>{
        ...uri.queryParameters,
        for (final e in extraQuery.entries)
          e.key.toString(): e.value?.toString() ?? '',
      });
    }
    // R61 请求体形态：body/data/json/form 四键分开认。
    // FongMi 系页面常见传法：body=JSON 字符串、data=表单
    // 对象、form=表单对象、json=JSON 对象。R60 把 data
    // 对象一律 jsonEncode+application/json，盘搜后端按
    // 表单解析即 400/空回（真机 400 bytes~253 实证）。
    // 规则：form/data 对象且页面未给 Content-Type →
    // application/x-www-form-urlencoded 编码；json/body
    // 对象 → JSON；字符串 body 未给 Content-Type 时按
    // 形态推断（{/[/ 开头→JSON，k=v& 形态→表单），
    // 避免 http 包 body setter 默认 text/plain 把 JSON/
    // 表单体打成服务端不认的形态。
    final bodyKey = options.containsKey('body')
        ? 'body'
        : options.containsKey('data')
            ? 'data'
            : options.containsKey('form')
                ? 'form'
                : options.containsKey('json')
                    ? 'json'
                    : '';
    final rawBody = bodyKey.isEmpty ? null : options[bodyKey];
    String? body;
    var bodyKind = 'none';
    if (rawBody != null) {
      if ((method == 'GET' || method == 'HEAD') && rawBody is Map) {
        // GET 的 data 对象按 query 参数合并（部分 fm 实现
        // 如此传参），不拼 body。
        final query = <String, String>{
          ...uri.queryParameters,
          for (final e in rawBody.entries)
            e.key.toString(): e.value?.toString() ?? '',
        };
        uri = uri.replace(queryParameters: query);
        bodyKind = 'query-map';
      } else if (rawBody is Map || rawBody is List) {
        String? ct;
        for (final e in headers.entries) {
          if (e.key.toLowerCase() == 'content-type') {
            ct = e.value.toLowerCase();
            break;
          }
        }
        final formLike = bodyKey == 'form' ||
            bodyKey == 'data' ||
            (ct != null && ct.contains('x-www-form-urlencoded'));
        if (formLike && rawBody is Map) {
          body = rawBody.entries
              .map((e) =>
                  '${Uri.encodeQueryComponent(e.key.toString())}='
                  '${Uri.encodeQueryComponent(e.value?.toString() ?? '')}')
              .join('&');
          bodyKind = 'form-map';
          if (!_hasHeader(headers, 'content-type')) {
            headers['Content-Type'] =
                'application/x-www-form-urlencoded; charset=utf-8';
          }
        } else {
          body = jsonEncode(rawBody);
          bodyKind = 'json-object';
          if (!_hasHeader(headers, 'content-type')) {
            headers['Content-Type'] = 'application/json; charset=utf-8';
          }
        }
      } else {
        body = rawBody.toString();
        bodyKind = 'string';
        if (!_hasHeader(headers, 'content-type')) {
          final t = body.trimLeft();
          if (t.startsWith('{') || t.startsWith('[')) {
            headers['Content-Type'] = 'application/json; charset=utf-8';
            bodyKind = 'string-json';
          } else if (RegExp(r'^[^=&\s]+=[^&]*(&[^=&\s]+=[^&]*)*$')
              .hasMatch(body.trim())) {
            headers['Content-Type'] =
                'application/x-www-form-urlencoded; charset=utf-8';
            bodyKind = 'string-form';
          }
        }
      }
    }
    final bodyBytesLen = body == null ? 0 : utf8.encode(body).length;
    final ctPresent = _hasHeader(headers, 'content-type');
    // 浏览器 fetch 语义补头（页面显式给的优先，不覆盖）。
    if (!_hasHeader(headers, 'user-agent')) {
      headers['User-Agent'] = DoubanService.userAgent;
    }
    final pageUri = Uri.tryParse(_currentUrl);
    if (pageUri != null &&
        (pageUri.scheme == 'http' || pageUri.scheme == 'https')) {
      if (!_hasHeader(headers, 'referer')) {
        headers['Referer'] = _currentUrl;
      }
      if (method != 'GET' &&
          method != 'HEAD' &&
          !_hasHeader(headers, 'origin')) {
        headers['Origin'] = '${pageUri.scheme}://${pageUri.host}'
            '${pageUri.hasPort ? ':${pageUri.port}' : ''}';
      }
    }
    if (!_hasHeader(headers, 'accept')) {
      headers['Accept'] = '*/*';
    }
    final rawTimeout = options['timeout'];
    // R70：页面显式 timeout 在 [15s, 60s] 内按页面值执行
    // （18s 即 18s）；R61 的盘搜 25s floor 已删（见
    // _normalizeFmTimeoutMs 注释：18s 被拉到 25s 多等 7s）。
    // 其余 host 归一化不变（只改 pan 这一路的 floor，不动
    // 其他 host 的超时语义）。
    final timeoutMs = _normalizeFmTimeoutMs(rawTimeout);
    final retryable = _fmReqRetryHosts.contains(uri.host) ||
        method == 'GET' ||
        method == 'HEAD';
    final maxAttempts = retryable ? 2 : 1;
    // R60 盘搜传输：盘搜类 GET/HEAD 先经本地网关转发
    // （原生 URLSession + trust-all），再由 Dart http 读
    // 127.0.0.1 响应。R59 证据：woggpan 类 Dart 直连
    // 403（5128B）/HandshakeException，而网站直搜与
    // 其他 APP（原生网络栈）正常——假设 Dart TLS/指纹
    // 被盘搜后端/CDN 拒，换原生栈验证；日志 transport=
    // 点名实际通道。网关拿不到则直连；代理通道异常时
    // 下一次尝试切回直连（见 catch）。非盘搜 host 不
    // 改道（s.chigua.media 等直连已证成功，只慢）。
    // 代价：响应头只剩代理透传子集（Content-Type 等），
    // 盘搜 JSON 不依赖 Set-Cookie 等头，可接受并明示。
    var requestUri = uri;
    var transport = 'direct';
    if (_isPanSearchHost(uri.host) &&
        (method == 'GET' || method == 'HEAD')) {
      try {
        final prepared = await CatBridge.instance
            .proxyResource(uri.toString(), headers)
            .timeout(const Duration(seconds: 3));
        final proxyUri = Uri.tryParse(prepared.url);
        if (prepared.proxied && proxyUri != null) {
          requestUri = proxyUri;
          transport = 'proxy';
        }
      } catch (_) {
        // 网关不可用：保持直连，失败行 transport=direct 点名。
      }
    }
    final totalWatch = Stopwatch()..start();
    Object? lastError;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      final attemptWatch = Stopwatch()..start();
      final client = http.Client();
      try {
        final request = http.Request(method, requestUri)
          ..headers.addAll(headers)
          ..followRedirects = true
          ..maxRedirects = 5;
        if (body != null && method != 'GET' && method != 'HEAD') {
          // R61：用 bodyBytes 直发，避免 http 包 body
          // setter 在无 Content-Type 时写入 text/plain。
          request.bodyBytes = utf8.encode(body);
        }
        // 单 deadline 覆盖建连+响应头+body 全程（R57 是
        // 两段各一个 timeout，总时长可达 2 倍且语义含糊）。
        final resp = await (() async {
          final streamed = await client.send(request);
          return http.Response.fromStream(streamed);
        })()
            .timeout(Duration(milliseconds: timeoutMs));
        attemptWatch.stop();
        // R61：响应恒按 UTF-8 解码。http 包 resp.body 在
        // Content-Type 无 charset 时按 latin1 解码，盘搜
        // JSON 里的中文标题全变乱码，页面按片名过滤/
        // 匹配后渲染 0 条（数据 200 回来却显示暂无资源
        // 的头号嫌疑）。解码失败才回退 resp.body。
        String text;
        try {
          text = utf8.decode(resp.bodyBytes);
        } catch (_) {
          text = utf8.decode(resp.bodyBytes, allowMalformed: true);
        }
        var truncated = false;
        const maxBodyChars = 2000000;
        if (text.length > maxBodyChars) {
          text = text.substring(0, maxBodyChars);
          truncated = true;
        }
        final respBytes = resp.bodyBytes.length;
        // R59/R60 响应形态：body 恒为原始字符串（不双重
        // 编码；_resolveFm 对整个结果 jsonEncode 一次、
        // JS JSON.parse 一次，body 字段即原文）。parsedJson
        // 为解析后对象供 r.json/r.result 读取。日志 shape=
        // 只记形态（keys/长度/类型），不记内容。
        Object? parsedJson;
        try {
          final decoded = jsonDecode(text);
          if (decoded is Map || decoded is List) parsedJson = decoded;
        } catch (_) {}
        final shape = parsedJson is Map
            ? 'json-map ${_jsonShape(text)}'
            : parsedJson is List
                ? 'json-list len=${parsedJson.length}'
                : text.trim().isEmpty
                    ? 'empty'
                    : 'text';
        final isPan = _isPanSearchHost(uri.host);
        final reqStage = isPan ? 'html-fm-req-pan' : 'html-fm-req';
        // R61 盘搜诊断加深：记接口 code 值与 data 形态
        // （数组长度/对象键数/字符串长度，不记内容），
        // 区分「接口真空回」与「有数据页面没渲染」。
        var panDiag = '';
        if (isPan && parsedJson is Map) {
          final data = parsedJson['data'];
          final dataDesc = data is List
              ? 'dataList=${data.length}'
              : data is Map
                  ? 'dataKeys=${data.length}'
                  : data is String
                      ? 'dataStrLen=${data.length}'
                      : 'dataType=${data.runtimeType}';
          panDiag = ' apiCode=${parsedJson['code']} $dataDesc respType=$responseType'
              ' bodyKind=$bodyKind reqBodyBytes=$bodyBytesLen'
              ' ctPresent=$ctPresent';
        } else if (isPan) {
          panDiag = ' bodyKind=$bodyKind reqBodyBytes=$bodyBytesLen'
              ' ctPresent=$ctPresent';
        }
        if (resp.statusCode >= 400) {
          // 失败行不采样：状态码+耗时+字节+形态+通道，
          // 页面拿到 body 自行处理，4xx/5xx 不重试。
          // R60：盘搜 host 失败也走 html-fm-req-pan stage
          // （R59 woggpan 403 只进通用行，盘搜链断点难认）。
          AppLogger.instance.warn(
            'fm.req HTTP 失败[stage=$reqStage] host=${uri.host} '
            'method=$method status=${resp.statusCode} '
            'elapsedMs=${attemptWatch.elapsedMilliseconds} bytes=$respBytes '
            'shape=$shape transport=$transport$panDiag '
            'timeoutMs=$timeoutMs attempt=$attempt/$maxAttempts',
            screen: '媒体',
            operation: 'htmlSource',
          );
        } else if (isPan) {
          // R59：盘搜成功逐条诊断（0 条定位用，只记形态）。
          AppLogger.instance.info(
            'fm.req 盘搜响应[stage=html-fm-req-pan] host=${uri.host} '
            'method=$method status=${resp.statusCode} '
            'elapsedMs=${attemptWatch.elapsedMilliseconds} bytes=$respBytes '
            'shape=$shape transport=$transport$panDiag '
            'attempt=$attempt/$maxAttempts',
            screen: '媒体',
            operation: 'htmlSource',
          );
        } else if (attemptWatch.elapsedMilliseconds >= 5000) {
          // R60 慢成功采样：同 host 5 秒首条记行，其余计数
          // 并在下一条以 suppressed= 汇总（字段形态摘要
          // shape= 随采样行记，不逐条刷）。
          final now = DateTime.now();
          final last = _fmReqSlowLogAt[uri.host];
          if (last == null || now.difference(last).inSeconds >= 5) {
            _fmReqSlowLogAt[uri.host] = now;
            final suppressed = _fmReqSlowSuppressed.remove(uri.host) ?? 0;
            AppLogger.instance.info(
              'fm.req 慢成功[stage=html-fm-req] host=${uri.host} '
              'method=$method status=${resp.statusCode} '
              'elapsedMs=${attemptWatch.elapsedMilliseconds} bytes=$respBytes '
              'shape=$shape suppressed=$suppressed '
              'timeoutMs=$timeoutMs attempt=$attempt/$maxAttempts'
              '（同 host 5 秒内后续慢成功采样合并）',
              screen: '媒体',
              operation: 'htmlSource',
            );
          } else {
            _fmReqSlowSuppressed[uri.host] =
                (_fmReqSlowSuppressed[uri.host] ?? 0) + 1;
          }
        } else {
          // R59：普通成功按 host 5 秒采样一条 status+bytes。
          final now = DateTime.now();
          final last = _fmReqSuccessLogAt[uri.host];
          if (last == null || now.difference(last).inSeconds >= 5) {
            _fmReqSuccessLogAt[uri.host] = now;
            AppLogger.instance.info(
              'fm.req 成功[stage=html-fm-req] host=${uri.host} '
              'method=$method status=${resp.statusCode} '
              'elapsedMs=${attemptWatch.elapsedMilliseconds} bytes=$respBytes '
              'shape=$shape fields=ok,status,statusCode,code,headers,header,'
              'body,data,text,content,responseText,json,result,statusText,url'
              '（同 host 5 秒内后续成功采样省略）',
              screen: '媒体',
              operation: 'htmlSource',
            );
          }
        }
        // R59/R60 响应别名补齐（不破坏既有字段）：body/
        // data/text/content/responseText 同为原始字符串；
        // json/result 为解析后对象（result 解析不了回退
        // 原文，兼容读 r.result.list 的页面）；status/
        // statusCode/code 同值；statusText 为原因短语；
        // headers 补首字母大写键名副本（http 包键名全
        // 小写，读 headers['Content-Type'] 的页面取不到）。
        final headersOut = <String, String>{...resp.headers};
        resp.headers.forEach((k, v) {
          final titled = k
              .split('-')
              .map((p) => p.isEmpty
                  ? p
                  : '${p[0].toUpperCase()}${p.substring(1).toLowerCase()}')
              .join('-');
          headersOut.putIfAbsent(titled, () => v);
        });
        // R62：responseType=json 且解析成功时 body/data
        // 回解析对象（页面预期）；其余情况 body 恒原文
        // 字符串。text/content/responseText 恒原文，
        // json/result 恒解析对象，别名兼容不破坏。
        final bodyOut =
            (responseType == 'json' && parsedJson != null)
                ? parsedJson
                : text;
        return <String, dynamic>{
          'ok': resp.statusCode >= 200 && resp.statusCode < 300,
          'status': resp.statusCode,
          'statusCode': resp.statusCode,
          'code': resp.statusCode,
          'headers': headersOut,
          'header': headersOut,
          'body': bodyOut,
          'data': bodyOut,
          'text': text,
          'content': text,
          'responseText': text,
          'json': parsedJson,
          'result': parsedJson ?? text,
          'statusText': resp.reasonPhrase ?? '',
          'url': uri.toString(),
          'error': '',
          'elapsedMs': totalWatch.elapsedMilliseconds,
          if (truncated) 'truncated': true,
        };
      } catch (e) {
        attemptWatch.stop();
        lastError = e;
        final isTimeout = e is TimeoutException;
        final isNetwork = e is SocketException ||
            e is http.ClientException ||
            e is HandshakeException;
        // R61：盘搜 POST 超时不重试（单次预算内必有结论，
        // 避免 36s+ 转圈判空）；网络错误仍重试一次。R70：
        // 单次预算即页面 timeout（18s 即 18s，floor 已删）。
        final willRetry = attempt < maxAttempts &&
            (isNetwork ||
                (isTimeout &&
                    !(_isPanSearchHost(uri.host) &&
                        method != 'GET' &&
                        method != 'HEAD')));
        // 只记 host+状态+耗时+异常类型：http 异常文本含
        // 完整 URL（可能带签名），绝不记。R60：盘搜失败
        // 走 html-fm-req-pan stage 并记 transport；代理
        // 通道异常且将重试时切回直连，避免网关故障把
        // 本可直连的盘搜也拖死。
        AppLogger.instance.warn(
          'fm.req 失败[stage=${_isPanSearchHost(uri.host) ? 'html-fm-req-pan' : 'html-fm-req'}] '
          'host=${uri.host} '
          'method=$method error=${e.runtimeType} '
          'elapsedMs=${attemptWatch.elapsedMilliseconds} '
          'transport=$transport '
          'timeoutMs=$timeoutMs requestedTimeout=${rawTimeout ?? 'none'} '
          'attempt=$attempt/$maxAttempts${willRetry ? ' 将重试一次' : ''}',
          screen: '媒体',
          operation: 'htmlSource',
        );
        if (willRetry && transport == 'proxy') {
          requestUri = uri;
          transport = 'direct-after-proxy-fail';
        }
        if (!willRetry) break;
      } finally {
        client.close();
      }
    }
    return fail('request failed: ${lastError?.runtimeType ?? 'unknown'}',
        elapsedMs: totalWatch.elapsedMilliseconds);
  }

  /// fm.res(url, options)：R60 本地网关做实。复用播放链
  /// CatHLSProxyServer（审计结论：本就能承载任意 URL +
  /// token 映射 headers、Range/重定向/Content-Type 透传、
  /// trust-all），经 CatBridge.proxyResource 拿到
  /// http://127.0.0.1:<随机端口>/__proxy__?u=<全编码>&t=<token>
  /// 返回页面，WebView 以 img/fetch 加载时原生带 headers
  /// 转发上游并回 CORS 头。headers 不进 URL（token 映射，
  /// 防 URL 过长/特殊字符/日志泄露签名与 Cookie）。
  /// 无 headers 也代理：iOS 15.3 旧根证书 + 跨源 fetch
  /// 都靠网关。非 http(s)（data:/blob: 等）原样返回；
  /// 相对 URL 先按当前页解析。网关未就绪/通道失败/超时
  /// 回退原样 URL 并以采样行点名 reason，不假装已代理。
  /// 生命周期：代理是进程级单例（播放链共用），随首次
  /// prepare/proxyResource 启动、进程内复用，不随 HTML
  /// 页销毁（页面已拿到的代理 URL 在切 tab 后仍可用）。
  Future<Map<String, dynamic>> _fmRes(List<dynamic> args) async {
    var url = '';
    var options = <String, dynamic>{};
    if (args.isNotEmpty) {
      final first = args[0];
      if (first is Map) {
        options = first.cast<String, dynamic>();
        url = (options['url'] ?? '').toString().trim();
      } else {
        url = first.toString().trim();
      }
    }
    if (args.length >= 2 && args[1] is Map) {
      options = <String, dynamic>{
        ...options,
        ...(args[1] as Map).cast<String, dynamic>(),
      };
      if (url.isEmpty) url = (options['url'] ?? '').toString().trim();
    }
    final headers = _headersFrom(options['headers'] ?? options['header']);
    var uri = Uri.tryParse(url);
    if (uri != null && uri.host.isEmpty && !url.contains(':')) {
      // 相对路径：按当前页地址解析后再代理。
      final base = Uri.tryParse(_currentUrl);
      if (base != null && base.host.isNotEmpty) {
        uri = base.resolve(url);
        url = uri.toString();
      }
    }
    final host = uri?.host ?? '';
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        host.isEmpty) {
      _noteFmRes(host.isEmpty ? '-' : host, 'passthrough-nonhttp');
      return <String, dynamic>{
        'ok': url.isNotEmpty,
        'url': url,
        'error': '',
        'proxied': false,
      };
    }
    try {
      final prepared = await CatBridge.instance
          .proxyResource(url, headers)
          .timeout(const Duration(seconds: 3));
      if (prepared.proxied) {
        _noteFmRes(host, 'proxied headers=${headers.length}');
        return <String, dynamic>{
          'ok': true,
          'url': prepared.url,
          'error': '',
          'proxied': true,
        };
      }
      _noteFmRes(host, 'fallback-direct reason=${prepared.reason}');
    } catch (e) {
      _noteFmRes(host, 'fallback-direct reason=${e.runtimeType}');
    }
    return <String, dynamic>{
      'ok': url.isNotEmpty,
      'url': url,
      'error': '',
      'proxied': false,
    };
  }

  Map<String, String> _headersFrom(Object? raw) {
    final headers = <String, String>{};
    if (raw is Map) {
      raw.forEach((key, value) {
        if (value == null) return;
        final k = key.toString().trim();
        final v = value.toString().trim();
        // 丢弃逐跳头与含换行的值，防请求头注入。
        if (k.isEmpty ||
            v.contains('\n') ||
            v.contains('\r') ||
            k.toLowerCase() == 'host' ||
            k.toLowerCase() == 'content-length') {
          return;
        }
        headers[k] = v;
      });
    } else if (raw is String && raw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return _headersFrom(decoded);
      } catch (_) {}
    } else if (raw is List) {
      // R59：headers 也可能是 ["K: V", …] 或
      // [{name, value}, …] 形态。
      for (final item in raw) {
        if (item is Map) {
          final m = item.cast<String, dynamic>();
          headers.addAll(_headersFrom(<String, dynamic>{
            (m['name'] ?? m['key'] ?? '').toString():
                m['value'] ?? m['val'] ?? '',
          }));
        } else if (item is String && item.contains(':')) {
          final idx = item.indexOf(':');
          headers.addAll(_headersFrom(<String, dynamic>{
            item.substring(0, idx): item.substring(idx + 1),
          }));
        }
      }
    }
    return headers;
  }

  // ---------- 播放 ----------

  static const List<String> _mediaSuffixes = <String>[
    '.m3u8',
    '.mp4',
    '.mkv',
    '.mov',
    '.flv',
    '.ts',
    '.avi',
    '.webm',
    '.mp3',
    '.m4a',
    '.aac',
  ];

  bool _isMediaUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    if (uri.scheme != 'http' &&
        uri.scheme != 'https' &&
        uri.scheme != 'rtmp' &&
        uri.scheme != 'rtsp') {
      return false;
    }
    final path = uri.path.toLowerCase();
    if (_mediaSuffixes.any(path.endsWith)) return true;
    // 签名直链常把真实后缀埋在 query（如 ?file=x.m3u8&sign=…）。
    final query = uri.query.toLowerCase();
    return _mediaSuffixes.any(query.contains);
  }

  void _playUrl(String url, String title, Map<String, String> headers,
      {String password = ''}) {
    final trimmed = url.trim();
    // fm.play 是页面明确「交给原生播放」的信号：签名直链常
    // 无媒体后缀（路径即 token），不能按后缀拒绝；只按
    // scheme/host 白名单校验（play_url_guard）。嗅探候选仍
    // 按后缀过滤（_isMediaUrl）。
    // R59：push:// 网盘分享链接（R58 玩偶源实证三次被拒）
    // 转统一网盘解析，不再拒绝。
    final check = checkPlayUrl(trimmed);
    if (check.isPush) {
      // R64：裸网盘分享链接也进此分支（checkPlayUrl 判 push）；
      // 只记网盘类型 + host，绝不记完整分享链接。
      final pan = classifyPan(trimmed);
      AppLogger.instance.info(
        'fm.play 网盘分享链接转解析[stage=html-fm-play-pan] '
        'pan=${pan.type} host=${check.host}',
        screen: '媒体',
        operation: 'htmlSource',
      );
      unawaited(PushPlaySheet.show(context,
          store: widget.store,
          url: trimmed,
          title: title,
          headers: headers,
          password: password));
      return;
    }
    if (!check.ok) {
      AppLogger.instance.warn(
        'fm.play 非媒体链接已拒绝[stage=html-fm-play] '
        'scheme=${check.scheme} host=${check.host}',
        screen: '媒体',
        operation: 'htmlSource',
      );
      if (mounted) {
        showAppToast(context, check.reason, isError: true);
      }
      return;
    }
    final playTitle = title.trim().isEmpty
        ? (widget.store.activeSourceName.isNotEmpty
            ? widget.store.activeSourceName
            : widget.entry.name)
        : title.trim();
    final session = PlayerSession.instance;
    session.start(
      line: PlayResult(url: trimmed, headers: headers, flag: 'HTML'),
      sessionKey: 'html::${widget.entry.id}::$playTitle',
      store: widget.store,
      title: playTitle,
    );
    session.beginFullscreen();
    if (!mounted) return;
    Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => PlayerPage.session(session),
    ));
  }

  // ---------- 嗅探 ----------

  /// 扫当前页 DOM（video/source/a[href]）+ 已加载资源
  /// （performance entries）+ 页面文本里的媒体直链，去重后
  /// 列表点播。页面内 <video> 点击不拦截（不做假拦截），
  /// 嗅探是用户主动触发的工具。
  Future<void> _sniff() async {
    final controller = _controller;
    if (controller == null) return;
    Object? result;
    try {
      result = await controller.runJavaScriptReturningResult(_sniffScript);
    } catch (e) {
      if (mounted) {
        showAppToast(context, '嗅探失败（${e.runtimeType}）', isError: true);
      }
      return;
    }
    final candidates = <({String url, String label})>[];
    final seen = <String>{};
    try {
      final decoded = jsonDecode(result.toString());
      if (decoded is List) {
        for (final item in decoded) {
          if (item is! Map) continue;
          final url = (item['url'] ?? '').toString().trim();
          if (url.isEmpty || seen.contains(url) || !_isMediaUrl(url)) {
            continue;
          }
          seen.add(url);
          var label = (item['label'] ?? '').toString().trim();
          if (label.isEmpty) {
            final uri = Uri.tryParse(url);
            label = uri == null
                ? url
                : '${uri.host}${uri.pathSegments.isEmpty ? '' : '/${uri.pathSegments.last}'}';
          }
          candidates.add((url: url, label: label));
          if (candidates.length >= 100) break;
        }
      }
    } catch (_) {}
    AppLogger.instance.info(
      'HTML 嗅探[stage=html-sniff] '
      'host=${Uri.tryParse(_currentUrl)?.host ?? ''} '
      'found=${candidates.length}',
      screen: '媒体',
      operation: 'htmlSource',
    );
    if (!mounted) return;
    if (candidates.isEmpty) {
      showAppToast(context, '当前页面没有嗅探到媒体链接');
      return;
    }
    final pageUrl = _currentUrl;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Container(
        constraints:
            BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.7),
        decoration: BoxDecoration(
          color: ctx.surface,
          borderRadius:
              const BorderRadius.vertical(top: Radius.circular(20)),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '嗅探到 ${candidates.length} 条媒体链接',
                        style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                            color: ctx.text1),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      color: ctx.text2,
                      tooltip: '关闭',
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 12),
                  itemCount: candidates.length,
                  separatorBuilder: (_, __) => Divider(
                    height: 1,
                    thickness: 1,
                    color: ctx.text1.withValues(alpha: 0.06),
                    indent: 56,
                  ),
                  itemBuilder: (_, i) {
                    final candidate = candidates[i];
                    return ListTile(
                      leading: const Icon(Icons.play_circle_outline,
                          color: AppTheme.pink),
                      title: Text(candidate.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: ctx.text1)),
                      subtitle: Text(
                        Uri.tryParse(candidate.url)?.host ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: ctx.text2),
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        _playUrl(
                          candidate.url,
                          candidate.label,
                          <String, String>{
                            if (pageUrl.startsWith('http'))
                              'Referer': pageUrl,
                            'User-Agent': DoubanService.userAgent,
                          },
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static const String _sniffScript = r'''
(function () {
  var out = [];
  var seen = {};
  function add(url, label) {
    if (!url) return;
    try { url = new URL(url, location.href).href; } catch (e) { return; }
    if (seen[url]) return;
    seen[url] = true;
    out.push({ url: url, label: (label || '').toString().trim().slice(0, 80) });
  }
  document.querySelectorAll('video').forEach(function (v) {
    add(v.currentSrc || v.src, v.title || document.title);
  });
  document.querySelectorAll('source').forEach(function (s) { add(s.src, document.title); });
  document.querySelectorAll('a[href]').forEach(function (a) {
    add(a.href, a.textContent || '');
  });
  try {
    performance.getEntriesByType('resource').forEach(function (e) { add(e.name, ''); });
  } catch (e) {}
  try {
    var html = document.documentElement.innerHTML
      .replace(/\\\//g, '/')
      .replace(/&amp;/g, '&');
    var re = /https?:\/\/[^\s"'<>\\]+?\.(?:m3u8|mp4|mov|mkv|flv|ts|avi|webm)(?:\?[^\s"'<>\\]*)?/gi;
    var m;
    while ((m = re.exec(html)) !== null && out.length < 200) {
      add(m[0], document.title);
    }
  } catch (e) {}
  return JSON.stringify(out);
})()
''';

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final name = widget.store.activeSourceName.isNotEmpty
        ? widget.store.activeSourceName
        : widget.entry.name;
    final host = Uri.tryParse(_currentUrl)?.host ?? '';
    return Scaffold(
      backgroundColor: context.pageBg,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _toolbar(name, host),
          if (_loading && _progress < 100)
            LinearProgressIndicator(
              value: _progress <= 0 ? null : _progress / 100,
              minHeight: 2,
              color: AppTheme.pink,
              backgroundColor: context.text1.withValues(alpha: 0.08),
            ),
          Expanded(
            child: Stack(
              children: [
                if (controller != null)
                  Positioned.fill(child: WebViewWidget(controller: controller)),
                if (controller == null)
                  const Center(child: CircularProgressIndicator()),
                if (_error != null)
                  Positioned.fill(
                    child: Container(
                      color: context.pageBg,
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 32),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.language,
                                  size: 44, color: Color(0xFF14B8A6)),
                              const SizedBox(height: 12),
                              Text(
                                _error!,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                    color: context.text2, fontSize: 14),
                              ),
                              const SizedBox(height: 16),
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  FilledButton(
                                    onPressed: () {
                                      final c = _controller;
                                      if (c != null) unawaited(_loadEntry(c));
                                    },
                                    style: FilledButton.styleFrom(
                                      backgroundColor: AppTheme.pink,
                                      foregroundColor: Colors.white,
                                    ),
                                    child: const Text('重试'),
                                  ),
                                  const SizedBox(width: 12),
                                  OutlinedButton(
                                    onPressed: () => unawaited(
                                        showSourceSwitchSheet(
                                            context, widget.store)),
                                    child: const Text('切换资源'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 最小工具条：后退/前进/刷新/回源首页 + 源名/host +
  /// 嗅探 + 切换资源（能切回普通源）。414pt 宽下图标钮
  /// 36pt 紧凑排布，源名省略号收缩。
  Widget _toolbar(String name, String host) {
    final controller = _controller;
    return Container(
      color: context.pageBg,
      padding: const EdgeInsets.fromLTRB(4, 6, 8, 6),
      child: Row(
        children: [
          _toolButton(
            icon: Icons.arrow_back_ios_new,
            tooltip: '后退',
            enabled: _canGoBack,
            onTap: () => unawaited(controller?.goBack() ?? Future<void>.value()),
          ),
          _toolButton(
            icon: Icons.arrow_forward_ios,
            tooltip: '前进',
            enabled: _canGoForward,
            onTap: () =>
                unawaited(controller?.goForward() ?? Future<void>.value()),
          ),
          _toolButton(
            icon: Icons.refresh,
            tooltip: '刷新',
            enabled: controller != null,
            onTap: () {
              if (_error != null && controller != null) {
                unawaited(_loadEntry(controller));
              } else {
                unawaited(controller?.reload() ?? Future<void>.value());
              }
            },
          ),
          _toolButton(
            icon: Icons.home_outlined,
            tooltip: '回源首页',
            enabled: controller != null,
            onTap: () {
              if (controller != null) unawaited(_loadEntry(controller));
            },
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: context.text1,
                      fontSize: 15,
                      fontWeight: FontWeight.bold),
                ),
                if (host.isNotEmpty)
                  Text(
                    host,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(color: context.text2, fontSize: 11),
                  ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          GestureDetector(
            onTap: controller == null ? null : () => unawaited(_sniff()),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: const Color(0xFF14B8A6),
                borderRadius: BorderRadius.circular(16),
              ),
              child: const Text(
                '嗅探',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.bold),
              ),
            ),
          ),
          _toolButton(
            icon: Icons.swap_horiz,
            tooltip: '切换资源',
            enabled: true,
            onTap: () =>
                unawaited(showSourceSwitchSheet(context, widget.store)),
          ),
        ],
      ),
    );
  }

  Widget _toolButton({
    required IconData icon,
    required String tooltip,
    required bool enabled,
    required VoidCallback onTap,
  }) {
    return IconButton(
      icon: Icon(icon, size: 19),
      tooltip: tooltip,
      color: context.text1,
      // 深色同历史 white24；浅色同比例深字弱化。
      disabledColor: context.text1.withValues(alpha: 0.24),
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
      onPressed: enabled ? onTap : null,
    );
  }
}
