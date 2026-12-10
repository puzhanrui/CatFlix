import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../api/douban_service.dart';
import '../../core/app_toast.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/play_result.dart';
import '../../core/models/video_item.dart';
import '../../data/local_source_store.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import '../../player/player_session.dart';
import '../../widgets/theme.dart';
import '../detail/video_detail_page.dart';
import '../player/player_page.dart';
import '../search/search_page.dart';
import 'source_switch_sheet.dart';

/// R57：HTML 网页源的媒体页整页显示（对齐 biecuile「HTML
/// 网页」：网页整页显示在首页，注入与 OK 影视 / FongMi 一样
/// 的 window.fm 接口，页面里的「交给原生播放」用本应用
/// 播放器）。
///
/// 桥注入时序（诚实边界）：webview_flutter 没有 document
/// start 用户脚本入口（原生 CatConfigWebViewPlugin 只是
/// canOpen 空壳，无 WKUserScript 通道），故在
/// onPageStarted 注入、onPageFinished 再注入一次（已装则
/// 只重发 fmsdk 就绪事件）。页面若在自身脚本最早期同步读
/// window.fm 可能读不到，应监听 fmsdk 事件或在用户交互时
/// 调用——这是 WebHome 系网页源的通行写法。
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

  @override
  void initState() {
    super.initState();
    unawaited(_init());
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
      ..setBackgroundColor(Colors.black)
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
  function call(method, args) {
    return new Promise(function (resolve) {
      var id = 'fm' + (++seq) + '_' + Date.now();
      pending[id] = resolve;
      send(method, args, id);
      setTimeout(function () {
        if (pending[id]) {
          delete pending[id];
          resolve({ ok: false, status: 0, headers: {}, body: '', error: 'timeout' });
        }
      }, 65000);
    });
  }
  window.__catflixFmResolve = function (id, json) {
    var resolve = pending[id];
    if (!resolve) return;
    delete pending[id];
    try { resolve(JSON.parse(json)); } catch (e) { resolve({ ok: false, error: String(e) }); }
  };
  var fm = {
    play: function () { send('play', Array.prototype.slice.call(arguments)); return Promise.resolve(true); },
    search: function () { send('search', Array.prototype.slice.call(arguments)); return Promise.resolve(true); },
    vod: function () { send('vod', Array.prototype.slice.call(arguments)); return Promise.resolve(true); },
    req: function (url, options) { return call('req', [url, options || {}]); },
    res: function (url, options) {
      return call('res', [url, options || {}]).then(function (r) {
        return (r && r.url) ? r.url : url;
      });
    },
    toast: function (msg) { send('toast', [String(msg == null ? '' : msg)]); },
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
      }
    }
  };
  fm.getCache = fm.cache.get;
  fm.setCache = fm.cache.set;
  window.fm = fm;
  window.fmsdk = { version: '1.0', platform: 'ios', ready: true };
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
    // 日志只记方法 + 当前页 host，绝不记完整 URL/参数
    //（可能带签名）。
    AppLogger.instance.info(
      'window.fm 调用[stage=html-fm] method=$method '
      'host=${Uri.tryParse(_currentUrl)?.host ?? ''}',
      screen: '媒体',
      operation: 'htmlSource',
    );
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
        final msg = args.isNotEmpty ? args.first.toString() : '';
        if (mounted && msg.isNotEmpty) showAppToast(context, msg);
        break;
      case 'req':
        final result = await _fmReq(args);
        await _resolveFm(id, result);
        break;
      case 'res':
        await _resolveFm(id, _fmRes(args));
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
  void _fmPlay(List<dynamic> args) {
    var url = '';
    var title = '';
    var headers = <String, String>{};
    var hasPic = false;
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
      'headers=${headers.keys.join(',')} hasPic=$hasPic',
      screen: '媒体',
      operation: 'htmlSource',
    );
    _playUrl(url, title, headers);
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

  /// fm.req(url, options)：Dart 侧 http 请求（只 http/https），
  /// 返回 {ok,status,headers,body,error}。options 宽容：
  /// method/headers/body|data/timeout(ms)。
  Future<Map<String, dynamic>> _fmReq(List<dynamic> args) async {
    Map<String, dynamic> fail(String error) => <String, dynamic>{
          'ok': false,
          'status': 0,
          'headers': <String, String>{},
          'body': '',
          'error': error,
        };
    if (args.isEmpty) return fail('missing url');
    final url = args[0].toString().trim();
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return fail('only http/https allowed');
    }
    var method = 'GET';
    var headers = <String, String>{};
    String? body;
    var timeoutMs = 20000;
    if (args.length >= 2 && args[1] is Map) {
      final options = (args[1] as Map).cast<String, dynamic>();
      method = (options['method'] ?? 'GET').toString().toUpperCase();
      headers = _headersFrom(options['headers'] ?? options['header']);
      final rawBody = options['body'] ?? options['data'];
      if (rawBody != null) {
        body = rawBody is String ? rawBody : jsonEncode(rawBody);
      }
      final rawTimeout = options['timeout'];
      if (rawTimeout is num) {
        timeoutMs = rawTimeout.toInt().clamp(1000, 60000).toInt();
      }
    }
    final client = http.Client();
    try {
      final request = http.Request(method, uri)..headers.addAll(headers);
      if (body != null && method != 'GET' && method != 'HEAD') {
        request.body = body;
      }
      final streamed =
          await client.send(request).timeout(Duration(milliseconds: timeoutMs));
      final resp = await http.Response.fromStream(streamed)
          .timeout(Duration(milliseconds: timeoutMs));
      var text = resp.body;
      var truncated = false;
      const maxBodyChars = 2000000;
      if (text.length > maxBodyChars) {
        text = text.substring(0, maxBodyChars);
        truncated = true;
      }
      return <String, dynamic>{
        'ok': resp.statusCode >= 200 && resp.statusCode < 300,
        'status': resp.statusCode,
        'headers': resp.headers,
        'body': text,
        'error': '',
        if (truncated) 'truncated': true,
      };
    } catch (e) {
      // 只记异常类型：http 异常文本含完整 URL（可能带签名）。
      AppLogger.instance.warn(
        'fm.req 失败[stage=html-fm-req] host=${uri.host} ${e.runtimeType}',
        screen: '媒体',
        operation: 'htmlSource',
      );
      return fail('request failed: ${e.runtimeType}');
    } finally {
      client.close();
    }
  }

  /// fm.res(url, options)：CatFlix 无本地网关/代理改写层，
  /// 原样返回 URL（带 headers 时播放链无法经此通道带头，
  /// 日志明示限制，不假装已代理）。
  Map<String, dynamic> _fmRes(List<dynamic> args) {
    final url = args.isNotEmpty ? args[0].toString().trim() : '';
    var hasHeaders = false;
    if (args.length >= 2 && args[1] is Map) {
      final options = (args[1] as Map).cast<String, dynamic>();
      hasHeaders =
          _headersFrom(options['headers'] ?? options['header']).isNotEmpty;
    }
    if (hasHeaders) {
      AppLogger.instance.warn(
        'fm.res 带 headers 无本地网关承载[stage=html-fm-res] '
        'host=${Uri.tryParse(url)?.host ?? ''}，已原样返回 URL',
        screen: '媒体',
        operation: 'htmlSource',
      );
    }
    return <String, dynamic>{'ok': url.isNotEmpty, 'url': url, 'error': ''};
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

  void _playUrl(String url, String title, Map<String, String> headers) {
    final trimmed = url.trim();
    // fm.play 是页面明确「交给原生播放」的信号：签名直链常
    // 无媒体后缀（路径即 token），不能按后缀拒绝；只拦
    // 非流媒体 scheme。嗅探候选仍按后缀过滤（_isMediaUrl）。
    final scheme = Uri.tryParse(trimmed)?.scheme.toLowerCase() ?? '';
    const playable = <String>{'http', 'https', 'rtmp', 'rtsp'};
    if (!playable.contains(scheme)) {
      AppLogger.instance.warn(
        'fm.play 非媒体链接已拒绝[stage=html-fm-play] '
        'scheme=$scheme host=${Uri.tryParse(trimmed)?.host ?? ''}',
        screen: '媒体',
        operation: 'htmlSource',
      );
      if (mounted) {
        showAppToast(context, '该链接不是可直接播放的媒体地址，未播放',
            isError: true);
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
        decoration: const BoxDecoration(
          color: AppTheme.darkSurface,
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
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
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.bold),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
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
                    color: Colors.white.withValues(alpha: 0.06),
                    indent: 56,
                  ),
                  itemBuilder: (_, i) {
                    final candidate = candidates[i];
                    return ListTile(
                      leading: const Icon(Icons.play_circle_outline,
                          color: AppTheme.pink),
                      title: Text(candidate.label,
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                        Uri.tryParse(candidate.url)?.host ?? '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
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
      backgroundColor: Colors.black,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _toolbar(name, host),
          if (_loading && _progress < 100)
            LinearProgressIndicator(
              value: _progress <= 0 ? null : _progress / 100,
              minHeight: 2,
              color: AppTheme.pink,
              backgroundColor: Colors.white.withValues(alpha: 0.08),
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
                      color: Colors.black,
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
                                style: const TextStyle(
                                    color: Colors.white70, fontSize: 14),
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
      color: Colors.black,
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
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 15,
                      fontWeight: FontWeight.bold),
                ),
                if (host.isNotEmpty)
                  Text(
                    host,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style:
                        const TextStyle(color: Colors.white54, fontSize: 11),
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
      color: Colors.white,
      disabledColor: Colors.white24,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
      onPressed: enabled ? onTap : null,
    );
  }
}
