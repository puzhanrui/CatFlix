import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../engine/runtime.dart';

/// R71：网盘登录服务——CatFlix 与蜘蛛侧网盘凭据的唯一 Dart 侧通道。
///
/// 审计结论（见包内 R71-修改说明.md，证据是随引擎下发的源包
/// `CatFlix/nodejs-project/source/index.js`，非猜测）：
/// - 蜘蛛的网盘 Cookie 不在 Dart 手里，也不在 detail/play 请求
///   里：蜘蛛读自己服务端的凭据库（`credentials.getCredential(
///   "quark","cookie")`），写入口是源配置页（/website）调的
///   服务端接口。给本地 /spider/detail POST 加 Cookie 头会被蜘
///   蛛忽略——本服务不做这种假动作。
/// - 真正通到蜘蛛的 Dart 通道是源服务端的凭据接口（与 /website
///   配置页调同一批）：
///   - 读状态：`GET /website/api/status` → `data.providers.quark/
///     baidu = {configured, login, state, label}`；state 即
///     「未配置 / 已登录 NORMAL / 已失效」，由服务端当场向网盘
///     校验 Cookie 得出，不含 Cookie 值，响应里没有秘密。
///   - 写夸克：`PUT /website/api/quark/cookie`，body
///     `{"cookie": "<值>"}`；写百度：`POST /website/api/credential/
///     baidu/cookie`，body `{"value": "<值>"}`（与 /website 页
///     粘贴 Cookie 调同一接口）。写失败（旧源无此接口等）时返回
///     false，不抛、不谎称已同步。
/// - WebView Cookie 同步是「尽力而为」的辅助通道：源配置页在
///   WebView 内登录网盘时，Cookie 可能落在 WKWebsiteDataStore
///   里（`WebViewCookieManager.getCookies(domain:)` 可读，iOS 11+
///   可用，含 HttpOnly），也可能只走服务端接口、根本不进
///   WebView——后一种情况同步读不到是正常的，不代表没登录；
///   蜘蛛侧状态（/status）才是登录态的真相来源。
/// - 本地键 `pan.cookie.quark` / `pan.cookie.baidu`（R70 契约）
///   仍保留：WebView 同步到或手动粘贴的 Cookie 先落这里，状
///   态页在蜘蛛侧不可达时用它做本地兜底（明确标「本地」）。
///
/// 秘密规则：Cookie 值只出现在内存与 SharedPreferences/蜘蛛凭
/// 据库之间；绝不进日志（stage 日志只记站点名与 found/pushed
/// 两个布尔值）、绝不在界面显示、绝不写进说明文档。
enum PanProvider { quark, baidu }

extension PanProviderInfo on PanProvider {
  String get id => switch (this) {
        PanProvider.quark => 'quark',
        PanProvider.baidu => 'baidu',
      };

  String get displayName => switch (this) {
        PanProvider.quark => '夸克网盘',
        PanProvider.baidu => '百度网盘',
      };

  /// 状态行副文案（与服务端 label 同款：Cookie 来源名）。
  String get cookieLabel => switch (this) {
        PanProvider.quark => '夸克 Cookie',
        PanProvider.baidu => '百度 Cookie',
      };

  /// R70 本地存储键。
  String get cookieKey => switch (this) {
        PanProvider.quark => 'pan.cookie.quark',
        PanProvider.baidu => 'pan.cookie.baidu',
      };

  /// WebView Cookie 读取用的网盘域（只要域，不要路径）。
  Uri get webViewDomain => switch (this) {
        PanProvider.quark => Uri.parse('https://pan.quark.cn'),
        PanProvider.baidu => Uri.parse('https://pan.baidu.com'),
      };
}

/// 一条网盘的登录态（只含状态词，不含任何 Cookie 值）。
class PanLoginState {
  const PanLoginState({
    required this.configured,
    required this.loggedIn,
    required this.stateLabel,
    required this.source,
  });

  /// 服务端/本地是否存有 Cookie（「已失效」也是 configured）。
  final bool configured;

  /// 服务端校验通过（蜘蛛侧）或本地存有 Cookie（本地兜底）。
  final bool loggedIn;

  /// 展示用状态词：未配置 / 已登录 NORMAL / 已登录 / 已失效 /
  /// 已登录（本地）。绝不含 Cookie 值。
  final String stateLabel;

  /// 状态来源：spider = 服务端 /status 实测；local = 本地键兜底。
  final PanStateSource source;

  /// 未配置（灰）/ 已登录（绿）/ 已失效（橙）三档。
  bool get isExpired => configured && !loggedIn;
}

enum PanStateSource { spider, local }

/// 蜘蛛侧两网盘状态（/website/api/status 实测；null = 不可达）。
class PanSpiderStatus {
  const PanSpiderStatus({required this.quark, required this.baidu});

  final PanLoginState quark;
  final PanLoginState baidu;
}

/// 一次 WebView 同步的单网盘结果（只记布尔值）。
class PanSyncOutcome {
  const PanSyncOutcome({required this.foundInWebView, required this.pushedToSpider});

  /// WebView 里读到了该域的 Cookie。
  final bool foundInWebView;

  /// 已写入蜘蛛服务端凭据库（写失败时为 false）。
  final bool pushedToSpider;
}

class PanLoginService {
  PanLoginService._();

  static final PanLoginService instance = PanLoginService._();

  static const Duration _statusTimeout = Duration(seconds: 10);
  static const Duration _ioTimeout = Duration(seconds: 8);

  /// 源引擎基址（动态端口唯一真相源）；引擎未就绪时为 null。
  String? get _base {
    final port = AppRuntime.instance.manager.activePort;
    if (port <= 0) return null;
    return 'http://${AppConfig.loopbackHost}:$port';
  }

  /// 读蜘蛛侧登录态：GET /website/api/status。
  ///
  /// 成功返回两网盘状态（state 词直接取服务端 `state` 字段，
  /// 如「未配置」「已登录 NORMAL」「已失效」）；引擎未就绪、
  /// 非 200、解析失败时返回 null（调用方走本地兜底）。
  /// 响应不含 Cookie 值；日志只记成功与否与状态词。
  Future<PanSpiderStatus?> fetchSpiderStatus() async {
    final base = _base;
    if (base == null) return null;
    try {
      final resp = await http
          .get(Uri.parse('$base/website/api/status'))
          .timeout(_statusTimeout);
      if (resp.statusCode != 200) return null;
      final decoded = jsonDecode(resp.body);
      if (decoded is! Map) return null;
      final data = decoded['data'];
      if (data is! Map) return null;
      final providers = data['providers'];
      if (providers is! Map) return null;
      final quark = _stateFromSpider(providers['quark']);
      final baidu = _stateFromSpider(providers['baidu']);
      if (quark == null || baidu == null) return null;
      AppLogger.instance.info(
        '[stage=pan-spider-status] ok quark=${quark.stateLabel} '
        'baidu=${baidu.stateLabel}',
        screen: '设置',
        operation: 'pan-login-status',
      );
      return PanSpiderStatus(quark: quark, baidu: baidu);
    } catch (_) {
      return null;
    }
  }

  /// 解析服务端单网盘状态 `{configured, login, state, label}`。
  /// `state` 为空时按 configured/login 推一个诚实状态词。
  static PanLoginState? _stateFromSpider(dynamic raw) {
    if (raw is! Map) return null;
    final configured = raw['configured'] == true;
    final loggedIn = raw['login'] == true;
    final state = (raw['state'] ?? '').toString().trim();
    final label = state.isNotEmpty
        ? state
        : (configured
            ? (loggedIn ? '已登录' : '已失效')
            : '未配置');
    return PanLoginState(
      configured: configured,
      loggedIn: loggedIn,
      stateLabel: label,
      source: PanStateSource.spider,
    );
  }

  /// 本地配置字节数：GET /config 响应体长度（真实值；失败为 null，
  /// 调用方不画假数）。响应体不记日志。
  Future<int?> fetchLocalConfigBytes() async {
    final base = _base;
    if (base == null) return null;
    try {
      final resp =
          await http.get(Uri.parse('$base/config')).timeout(_ioTimeout);
      if (resp.statusCode != 200) return null;
      return resp.bodyBytes.length;
    } catch (_) {
      return null;
    }
  }

  /// 从 WebView Cookie 同步：读 pan.quark.cn / pan.baidu.com 的
  /// Cookie，读到即存本地键，并尽力写入蜘蛛凭据库。
  ///
  /// 返回每网盘 found/pushed。WebView 里没有 Cookie 是正常
  /// 结果（服务端登录不一定落 WebView），不是错误。
  Future<Map<PanProvider, PanSyncOutcome>> syncFromWebView() async {
    final result = <PanProvider, PanSyncOutcome>{};
    final manager = WebViewCookieManager();
    for (final provider in PanProvider.values) {
      var found = false;
      var pushed = false;
      try {
        final cookies =
            await manager.getCookies(domain: provider.webViewDomain);
        if (cookies.isNotEmpty) {
          final header = cookies
              .map((c) => '${c.name}=${c.value}')
              .join('; ');
          if (header.isNotEmpty) {
            found = true;
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(provider.cookieKey, header);
            pushed = await _pushCookieToSpider(provider, header);
          }
        }
      } catch (_) {
        // 读不到 Cookie 即当作未找到，不抛、不谎报。
      }
      result[provider] =
          PanSyncOutcome(foundInWebView: found, pushedToSpider: pushed);
    }
    AppLogger.instance.info(
      '[stage=pan-cookie-sync] quarkFound=${result[PanProvider.quark]!.foundInWebView} '
      'quarkPushed=${result[PanProvider.quark]!.pushedToSpider} '
      'baiduFound=${result[PanProvider.baidu]!.foundInWebView} '
      'baiduPushed=${result[PanProvider.baidu]!.pushedToSpider}',
      screen: '设置',
      operation: 'pan-cookie-sync',
    );
    return result;
  }

  /// 手动粘贴 Cookie：存本地键 + 尽力写入蜘蛛凭据库。
  /// 返回是否写进了蜘蛛（false 时本地仍已保存，调用方如实提示）。
  /// 空串返回 false，不写空值覆盖已有登录。
  Future<bool> saveManualCookie(PanProvider provider, String value) async {
    final cookie = value.trim();
    if (cookie.isEmpty) return false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(provider.cookieKey, cookie);
    final pushed = await _pushCookieToSpider(provider, cookie);
    AppLogger.instance.info(
      '[stage=pan-cookie-manual] provider=${provider.id} pushed=$pushed',
      screen: '设置',
      operation: 'pan-cookie-manual',
    );
    return pushed;
  }

  /// 清除登录：删本地键 + 尽力把蜘蛛侧凭据写空（服务端删除即写空）。
  /// 蜘蛛侧失败也不抛——本地已清除，状态页刷新后以蜘蛛侧为准。
  Future<void> clearPanLogin(PanProvider provider) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(provider.cookieKey);
    try {
      await _pushCookieToSpider(provider, '');
    } catch (_) {
      // 尽力而为；清除以本地为准。
    }
    AppLogger.instance.info(
      '[stage=pan-cookie-clear] provider=${provider.id}',
      screen: '设置',
      operation: 'pan-cookie-clear',
    );
  }

  /// 本地兜底状态：读 pan.cookie.* 是否存在（R70 契约）。
  /// 只在蜘蛛侧不可达时用，stateLabel 明确标「本地」。
  Future<PanLoginState> localState(PanProvider provider) async {
    final prefs = await SharedPreferences.getInstance();
    final cookie = prefs.getString(provider.cookieKey);
    final has = cookie != null && cookie.isNotEmpty;
    return PanLoginState(
      configured: has,
      loggedIn: has,
      stateLabel: has ? '已登录（本地）' : '未配置',
      source: PanStateSource.local,
    );
  }

  /// 写 Cookie 进蜘蛛服务端凭据库（与 /website 页同一接口）。
  /// 夸克走专用 PUT，百度走通用凭据 POST；夸克 PUT 非 200 时
  /// 回退通用 POST。任何失败返回 false，不抛。
  Future<bool> _pushCookieToSpider(PanProvider provider, String cookie) async {
    final base = _base;
    if (base == null) return false;
    try {
      if (provider == PanProvider.quark) {
        final resp = await http
            .put(
              Uri.parse('$base/website/api/quark/cookie'),
              headers: {'content-type': 'application/json; charset=utf-8'},
              body: jsonEncode(<String, dynamic>{'cookie': cookie}),
            )
            .timeout(_ioTimeout);
        if (resp.statusCode == 200) return true;
        // 旧源无专用接口时回退通用凭据接口。
        return _pushViaCredentialApi(base, provider, cookie);
      }
      return _pushViaCredentialApi(base, provider, cookie);
    } catch (_) {
      return false;
    }
  }

  /// 通用凭据接口：POST /website/api/credential/:provider/cookie。
  Future<bool> _pushViaCredentialApi(
      String base, PanProvider provider, String cookie) async {
    try {
      final resp = await http
          .post(
            Uri.parse('$base/website/api/credential/${provider.id}/cookie'),
            headers: {'content-type': 'application/json; charset=utf-8'},
            body: jsonEncode(<String, dynamic>{'value': cookie}),
          )
          .timeout(_ioTimeout);
      return resp.statusCode == 200;
    } catch (_) {
      return false;
    }
  }
}
