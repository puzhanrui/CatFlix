import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/config/app_config.dart';
import '../../data/user_library.dart';
import 'trakt_models.dart';

/// R36：Trakt 追剧同步服务（设备码 OAuth + watchlist + 追更日历）。
///
/// 同步语义（syncFollowing）：
/// 1. 拉取失败（fetchWatchlist 抛错）时在任何本地写入之前直接抛错，
///    本地追剧表原样不动；
/// 2. 推送是逐条 best-effort：单条失败只计为未推送，绝不中断循环、
///    绝不抛错。
///
/// 安全红线：client_id / client_secret / access_token / refresh_token /
/// device_code / user_code 绝不出现在任何日志、报错文案与注释里。
/// 本文件不含任何真实密钥——密钥由用户在应用内 Trakt 设置页自行粘贴。
///
/// 同步由 UserLibrary.mergeTraktWatchlist / stampTraktIds 落地：
/// 拉取先合并（按 traktId / tmdbId / TMDB 源 id / 标题去重并集），
/// 再把本地未打 Trakt 标记的追剧逐条按标题搜索后推送并回写 id；
/// 已打标记的条目不再重复推送。
class TraktService extends ChangeNotifier {
  TraktService._();

  static final TraktService instance = TraktService._();

  static const String _authHost = 'https://auth.trakt.tv';
  static const String _apiHost = 'https://api.trakt.tv';

  /// 单次 HTTP 调用的超时：沿用 AppConfig.detailTimeout（8s），
  /// 与应用内其他网络调用同一预算。
  static const Duration _requestTimeout = AppConfig.detailTimeout;

  static const String _kClientId = 'trakt.client_id.v1';
  static const String _kClientSecret = 'trakt.client_secret.v1';
  static const String _kAccessToken = 'trakt.access_token.v1';
  static const String _kRefreshToken = 'trakt.refresh_token.v1';
  static const String _kUsername = 'trakt.username.v1';
  static const String _kExpiresAt = 'trakt.expires_at.v1';

  SharedPreferences? _prefs;

  String _clientId = '';
  String _clientSecret = '';
  String? _accessToken;
  String? _refreshToken;
  String? _username;

  /// access_token 到期时刻（毫秒时间戳）；缺失视为已过期。
  int? _expiresAtMs;

  String? _lastError;

  /// 最近一次面向用户的失败文案；成功后为 null。
  String? get lastError => _lastError;

  String? get username => _username;

  /// 是否已填入用户自己的 Trakt 应用密钥。
  bool get hasCredentials =>
      _clientId.isNotEmpty && _clientSecret.isNotEmpty;

  /// 是否持有 access_token（即使已过期也算已登录，刷新逻辑会处理）。
  bool get isLoggedIn => _accessToken != null;

  /// 启动期读 prefs 进内存；内部 try/catch，绝不抛错阻塞启动。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      _clientId = prefs.getString(_kClientId) ?? '';
      _clientSecret = prefs.getString(_kClientSecret) ?? '';
      _accessToken = prefs.getString(_kAccessToken);
      _refreshToken = prefs.getString(_kRefreshToken);
      _username = prefs.getString(_kUsername);
      _expiresAtMs = prefs.getInt(_kExpiresAt);
      notifyListeners();
    } catch (_) {
      // 读不到只留空态；后续写入时再重试拿实例。
    }
  }

  Future<void> _saveTokens({
    required String accessToken,
    required String refreshToken,
    required int expiresInSeconds,
  }) async {
    _accessToken = accessToken;
    _refreshToken = refreshToken;
    _expiresAtMs = DateTime.now().millisecondsSinceEpoch +
        expiresInSeconds * 1000;
    try {
      final prefs = _prefs ?? await SharedPreferences.getInstance();
      _prefs = prefs;
      await prefs.setString(_kAccessToken, accessToken);
      await prefs.setString(_kRefreshToken, refreshToken);
      await prefs.setInt(_kExpiresAt, _expiresAtMs!);
    } catch (_) {
      // 内存态已更新，落盘失败不影响本次登录。
    }
  }

  /// 保存用户粘贴的应用密钥；新密钥使旧 token 失效，故一并清掉。
  Future<void> saveCredentials(String clientId, String clientSecret) async {
    _clientId = clientId.trim();
    _clientSecret = clientSecret.trim();
    _accessToken = null;
    _refreshToken = null;
    _username = null;
    _expiresAtMs = null;
    _lastError = null;
    try {
      final prefs = _prefs ?? await SharedPreferences.getInstance();
      _prefs = prefs;
      await prefs.setString(_kClientId, _clientId);
      await prefs.setString(_kClientSecret, _clientSecret);
      await prefs.remove(_kAccessToken);
      await prefs.remove(_kRefreshToken);
      await prefs.remove(_kUsername);
      await prefs.remove(_kExpiresAt);
    } catch (_) {}
    notifyListeners();
  }

  /// 清掉登录态（token/用户名/过期时间），保留应用密钥。
  Future<void> clearTokens() async {
    _accessToken = null;
    _refreshToken = null;
    _username = null;
    _expiresAtMs = null;
    try {
      final prefs = _prefs ?? await SharedPreferences.getInstance();
      _prefs = prefs;
      await prefs.remove(_kAccessToken);
      await prefs.remove(_kRefreshToken);
      await prefs.remove(_kUsername);
      await prefs.remove(_kExpiresAt);
    } catch (_) {}
    notifyListeners();
  }

  void _setError(String message) {
    _lastError = message;
    notifyListeners();
  }

  TraktException _fail(String code, String message) {
    _setError(message);
    return TraktException(code, message);
  }

  Map<String, String> _headers({bool authed = false}) {
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'trakt-api-version': '2',
      'trakt-api-key': _clientId,
    };
    final token = _accessToken;
    if (authed && token != null) {
      headers['Authorization'] = 'Bearer $token';
    }
    return headers;
  }

  bool get _tokenExpired {
    final exp = _expiresAtMs;
    if (exp == null) return true;
    // 提前 60s 视为过期，避免临界点请求被服务端拒掉。
    return exp <= DateTime.now().millisecondsSinceEpoch + 60000;
  }

  Map<String, dynamic> _decodeObject(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) return decoded;
    } catch (_) {}
    return <String, dynamic>{};
  }

  List<dynamic> _decodeList(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is List) return decoded;
    } catch (_) {}
    return <dynamic>[];
  }

  /// 请求设备码（用户在验证页输入 userCode 完成授权）。
  Future<TraktDeviceCode> requestDeviceCode() async {
    if (!hasCredentials) {
      throw _fail('no_credentials', '请先填写 Trakt 应用的 Client ID 与 Client Secret');
    }
    try {
      final resp = await http
          .post(
            Uri.parse('$_authHost/oauth/device/code'),
            headers: _headers(),
            body: jsonEncode(<String, dynamic>{'client_id': _clientId}),
          )
          .timeout(_requestTimeout);
      if (resp.statusCode == 200) {
        return TraktDeviceCode.fromJson(_decodeObject(resp.body));
      }
      throw _fail('http', '获取授权码失败（HTTP ${resp.statusCode}）');
    } on TraktException {
      rethrow;
    } catch (_) {
      throw _fail('network', '网络异常，请检查网络后重试');
    }
  }

  /// 轮询换取 access_token；用户取消（shouldStop 为真）时返回 false。
  ///
  /// 400 错误码按 Trakt 文档处理：authorization_pending/pending 继续等、
  /// slow_down 间隔 +5s、expired_token/expired 与 access_denied/denied
  /// 直接结束；404/410 视为授权码已失效。网络异常最多重试 3 次。
  /// 总预算为授权码的 expiresInSeconds，超时返回 false。
  Future<bool> pollForToken(
    TraktDeviceCode code, {
    required bool Function() shouldStop,
  }) async {
    final deadline =
        DateTime.now().add(Duration(seconds: code.expiresInSeconds));
    var interval = code.intervalSeconds;
    var networkFailures = 0;

    Future<bool> sleep(int seconds) async {
      await Future.delayed(Duration(seconds: seconds));
      return shouldStop();
    }

    while (true) {
      if (shouldStop()) return false;
      if (DateTime.now().isAfter(deadline)) {
        _setError('授权码已过期');
        return false;
      }
      http.Response resp;
      try {
        resp = await http
            .post(
              Uri.parse('$_authHost/oauth/device/token'),
              headers: _headers(),
              body: jsonEncode(<String, dynamic>{
                'code': code.deviceCode,
                'client_id': _clientId,
                'client_secret': _clientSecret,
                // 设备码授权的标准 grant_type（Trakt 官方示例亦带此字段）。
                'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
              }),
            )
            .timeout(_requestTimeout);
      } catch (_) {
        networkFailures++;
        if (networkFailures >= 3) {
          _setError('网络异常，请重试');
          return false;
        }
        if (await sleep(interval)) return false;
        continue;
      }
      if (resp.statusCode == 200) {
        final body = _decodeObject(resp.body);
        final access = (body['access_token'] ?? '').toString();
        final refresh = (body['refresh_token'] ?? '').toString();
        final expiresIn = (body['expires_in'] as num?)?.toInt() ?? 604800;
        if (access.isEmpty || refresh.isEmpty) {
          _setError('登录失败，请重试');
          return false;
        }
        await _saveTokens(
          accessToken: access,
          refreshToken: refresh,
          expiresInSeconds: expiresIn,
        );
        // 用户名 best-effort：失败不影响登录成功。
        _username = await fetchUsername();
        if (_username != null) {
          try {
            final prefs = _prefs ?? await SharedPreferences.getInstance();
            _prefs = prefs;
            await prefs.setString(_kUsername, _username!);
          } catch (_) {}
        }
        _lastError = null;
        notifyListeners();
        return true;
      }
      if (resp.statusCode == 400) {
        final error = (_decodeObject(resp.body)['error'] ?? '').toString();
        switch (error) {
          case 'authorization_pending':
          case 'pending':
            if (await sleep(interval)) return false;
            continue;
          case 'slow_down':
            interval += 5;
            if (await sleep(interval)) return false;
            continue;
          case 'expired_token':
          case 'expired':
            _setError('授权码已过期');
            return false;
          case 'access_denied':
          case 'denied':
            _setError('已拒绝授权');
            return false;
          default:
            // 未知 400（如 invalid_grant）：按未授权处理，等一轮再试，
            // 总预算（deadline）兜底，不会无限轮询。
            if (await sleep(interval)) return false;
            continue;
        }
      }
      if (resp.statusCode == 404 || resp.statusCode == 410) {
        _setError('授权码已过期');
        return false;
      }
      // 其他 HTTP 状态：等一轮再试，总预算兜底。
      if (await sleep(interval)) return false;
    }
  }

  /// access_token 将过期时用 refresh_token 换新（单次使用，
  /// 成功后新旧 token 一并替换）。未过期直接返回。
  Future<void> refreshTokenIfNeeded() async {
    if (_refreshToken == null) {
      throw _fail('not_logged_in', '请先登录 Trakt');
    }
    if (!_tokenExpired) return;
    if (!hasCredentials) {
      throw _fail('no_credentials', '请先填写 Trakt 应用的 Client ID 与 Client Secret');
    }
    http.Response resp;
    try {
      resp = await http
          .post(
            Uri.parse('$_authHost/oauth/token'),
            headers: _headers(),
            body: jsonEncode(<String, dynamic>{
              'refresh_token': _refreshToken,
              'client_id': _clientId,
              'client_secret': _clientSecret,
              'grant_type': 'refresh_token',
            }),
          )
          .timeout(_requestTimeout);
    } catch (_) {
      throw _fail('network', '网络异常，请检查网络后重试');
    }
    if (resp.statusCode == 200) {
      final body = _decodeObject(resp.body);
      final access = (body['access_token'] ?? '').toString();
      final refresh = (body['refresh_token'] ?? '').toString();
      final expiresIn = (body['expires_in'] as num?)?.toInt() ?? 604800;
      if (access.isEmpty) {
        throw _fail('http', '刷新登录失败，请重新登录');
      }
      // 刷新成功必返回新 refresh_token；万一缺失则保留旧的，
      // 避免把仍可用的刷新凭证丢掉。
      await _saveTokens(
        accessToken: access,
        refreshToken: refresh.isEmpty ? _refreshToken! : refresh,
        expiresInSeconds: expiresIn,
      );
      return;
    }
    if (resp.statusCode == 401 || resp.statusCode == 400) {
      await clearTokens();
      throw _fail('expired', '登录已过期，请重新登录');
    }
    throw _fail('http', '刷新登录失败（HTTP ${resp.statusCode}）');
  }

  /// 读当前用户的剧集 watchlist（OAuth 必需）。
  Future<List<TraktShow>> fetchWatchlist() async {
    if (!isLoggedIn) {
      throw _fail('not_logged_in', '请先登录 Trakt');
    }
    await refreshTokenIfNeeded();
    http.Response resp;
    try {
      resp = await http
          .get(
            Uri.parse('$_apiHost/sync/watchlist/shows'),
            headers: _headers(authed: true),
          )
          .timeout(_requestTimeout);
    } catch (_) {
      throw _fail('network', '网络异常，请检查网络后重试');
    }
    if (resp.statusCode == 200) {
      return _decodeList(resp.body)
          .whereType<Map<String, dynamic>>()
          .map(TraktShow.fromJson)
          .where((s) => s.traktId != 0)
          .toList();
    }
    if (resp.statusCode == 401) {
      await clearTokens();
      throw _fail('expired', '登录已过期，请重新登录');
    }
    throw _fail('http', '读取追剧列表失败（HTTP ${resp.statusCode}）');
  }

  Map<String, dynamic> _watchlistBody({int? traktId, int? tmdbId}) {
    final ids = <String, dynamic>{};
    if (traktId != null) ids['trakt'] = traktId;
    if (tmdbId != null) ids['tmdb'] = tmdbId;
    return <String, dynamic>{
      'shows': [
        {'ids': ids},
      ],
    };
  }

  Future<void> _postWatchlist(
    String path, {
    int? traktId,
    int? tmdbId,
  }) async {
    if (traktId == null && tmdbId == null) {
      throw _fail('unknown', '缺少剧集标识');
    }
    if (!isLoggedIn) {
      throw _fail('not_logged_in', '请先登录 Trakt');
    }
    await refreshTokenIfNeeded();
    http.Response resp;
    try {
      resp = await http
          .post(
            Uri.parse('$_apiHost$path'),
            headers: _headers(authed: true),
            body: jsonEncode(_watchlistBody(traktId: traktId, tmdbId: tmdbId)),
          )
          .timeout(_requestTimeout);
    } catch (_) {
      throw _fail('network', '网络异常，请检查网络后重试');
    }
    // 任何 2xx 均为成功（Trakt 对已存在条目返回 201 并计入 existing）。
    if (resp.statusCode >= 200 && resp.statusCode < 300) return;
    if (resp.statusCode == 401) {
      await clearTokens();
      throw _fail('expired', '登录已过期，请重新登录');
    }
    throw _fail('http', '同步追剧失败（HTTP ${resp.statusCode}）');
  }

  /// 把一部剧加入 Trakt watchlist（traktId / tmdbId 至少其一）。
  Future<void> addToWatchlist({int? traktId, int? tmdbId}) =>
      _postWatchlist('/sync/watchlist', traktId: traktId, tmdbId: tmdbId);

  /// 把一部剧移出 Trakt watchlist（traktId / tmdbId 至少其一）。
  Future<void> removeFromWatchlist({int? traktId, int? tmdbId}) =>
      _postWatchlist(
        '/sync/watchlist/remove',
        traktId: traktId,
        tmdbId: tmdbId,
      );

  /// 按标题在 Trakt 上找剧（best-effort 标题匹配）：
  /// 未登录 / 无结果 / 任何失败都返回 null，绝不抛错，
  /// 调用方不得依赖它一定命中。
  Future<TraktShow?> searchShow(String title) async {
    final query = title.trim();
    if (query.isEmpty || !isLoggedIn) return null;
    try {
      await refreshTokenIfNeeded();
      final resp = await http
          .get(
            Uri.parse('$_apiHost/search/show').replace(
              queryParameters: <String, String>{
                'query': query,
                'limit': '5',
              },
            ),
            headers: _headers(authed: true),
          )
          .timeout(_requestTimeout);
      if (resp.statusCode != 200) return null;
      final items = _decodeList(resp.body).whereType<Map<String, dynamic>>();
      if (items.isEmpty) return null;
      final show = TraktShow.fromJson(items.first);
      if (show.traktId == 0) return null;
      return show;
    } catch (_) {
      return null;
    }
  }

  /// 取我的追更日历（start 起 days 天内的首播）。
  /// days 夹取 1..31。
  Future<List<TraktAiring>> fetchCalendar(DateTime start, int days) async {
    final clamped = days.clamp(1, 31);
    if (!isLoggedIn) {
      throw _fail('not_logged_in', '请先登录 Trakt');
    }
    await refreshTokenIfNeeded();
    final date =
        '${start.year.toString().padLeft(4, '0')}-${start.month.toString().padLeft(2, '0')}-${start.day.toString().padLeft(2, '0')}';
    http.Response resp;
    try {
      resp = await http
          .get(
            Uri.parse('$_apiHost/calendars/my/shows/$date/$clamped'),
            headers: _headers(authed: true),
          )
          .timeout(_requestTimeout);
    } catch (_) {
      throw _fail('network', '网络异常，请检查网络后重试');
    }
    if (resp.statusCode == 200) {
      return _decodeList(resp.body)
          .whereType<Map<String, dynamic>>()
          .map(TraktAiring.fromJson)
          .toList();
    }
    if (resp.statusCode == 401) {
      await clearTokens();
      throw _fail('expired', '登录已过期，请重新登录');
    }
    throw _fail('http', '读取追更日历失败（HTTP ${resp.statusCode}）');
  }

  /// 取当前登录用户名；任何失败返回 null，绝不抛错。
  Future<String?> fetchUsername() async {
    if (!isLoggedIn) return null;
    try {
      final resp = await http
          .get(
            Uri.parse('$_apiHost/users/me'),
            headers: _headers(authed: true),
          )
          .timeout(_requestTimeout);
      if (resp.statusCode != 200) return null;
      final name = (_decodeObject(resp.body)['username'] ?? '').toString();
      return name.isEmpty ? null : name;
    } catch (_) {
      return null;
    }
  }

  /// 双向同步：先拉后推。
  ///
  /// 1. 拉取：fetchWatchlist() 抛错时直接 rethrow，本地数据 untouched；
  ///    成功后把 Trakt 有、本地没有的剧写入本地追剧（siteKey 'trakt'）。
  /// 2. 推送：本地追剧里非 Trakt 来源的条目，逐条按标题搜 Trakt、
  ///    命中则加入 watchlist；单条失败只计为未推送，不中断、不抛错。
  Future<TraktSyncResult> syncFollowing() async {
    // 拉取失败直接抛错：merge 之前没有任何本地写入（见文件头同步语义）。
    final remote = await fetchWatchlist();
    final added = await UserLibrary.instance.mergeTraktWatchlist(remote);
    var pushed = 0;
    final local = UserLibrary.instance.following;
    for (final entry in local) {
      // Trakt 拉下来的条目与已打过标记的条目不再重复推送。
      if (entry.siteKey == 'trakt' || entry.traktId != null) continue;
      try {
        final found = await searchShow(entry.title);
        if (found == null) continue;
        await addToWatchlist(traktId: found.traktId, tmdbId: found.tmdbId);
        await UserLibrary.instance
            .stampTraktIds(entry.key, found.traktId, found.tmdbId);
        pushed++;
      } catch (_) {
        // 单条推送失败只计为未推送，继续下一条。
      }
    }
    return TraktSyncResult(added: added, pushed: pushed);
  }
}
