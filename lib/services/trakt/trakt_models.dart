/// R36：Trakt 数据模型（纯 Dart，无 Flutter / 网络依赖）。
///
/// 解析一律容错：字段缺失只给默认值，绝不抛错——Trakt 返回的
/// show/episode 对象在不同端点下字段完整度不一（如 watchlist 与
/// search 的 show 对象都含 ids/title/year，但 calendar 的 episode
/// 可能缺 title）。

/// 面向用户的 Trakt 失败（code 供调用方分支，message 直接展示）。
class TraktException implements Exception {
  const TraktException(this.code, this.message);

  /// 'no_credentials' | 'not_logged_in' | 'expired' | 'denied' |
  /// 'network' | 'http' | 'unknown'
  final String code;

  /// 直接展示给用户的中文文案。
  final String message;

  @override
  String toString() => 'TraktException($code): $message';
}

/// 设备码授权（POST /oauth/device/code 的响应）。
class TraktDeviceCode {
  const TraktDeviceCode({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUrl,
    required this.intervalSeconds,
    required this.expiresInSeconds,
  });

  /// 轮询时提交的长码（绝不记日志、不展示）。
  final String deviceCode;

  /// 展示给用户、让用户在验证页输入的短码（通常 8 位）。
  final String userCode;

  /// 验证页地址（以响应为准，不硬编码）。
  final String verificationUrl;

  /// 轮询间隔（秒）；收到 slow_down 时调用方再 +5。
  final int intervalSeconds;

  /// 授权码有效期（秒）；自请求时刻起算的轮询总预算。
  final int expiresInSeconds;

  factory TraktDeviceCode.fromJson(Map<String, dynamic> json) {
    return TraktDeviceCode(
      deviceCode: (json['device_code'] ?? '').toString(),
      userCode: (json['user_code'] ?? '').toString(),
      verificationUrl: (json['verification_url'] ?? '').toString(),
      intervalSeconds: (json['interval'] as num?)?.toInt() ?? 5,
      expiresInSeconds: (json['expires_in'] as num?)?.toInt() ?? 600,
    );
  }
}

/// 一部剧（watchlist / search 的 show 对象）。
class TraktShow {
  const TraktShow({
    required this.traktId,
    this.tmdbId,
    required this.title,
    this.year,
  });

  /// Trakt 内部 id（同步的主键）。
  final int traktId;

  /// TMDB id（用于与本地条目 / 海报匹配，可空）。
  final int? tmdbId;

  final String title;
  final int? year;

  /// 接受两种形态：watchlist/search 的外层条目（含 'show' 键），
  /// 或直接就是 show 对象本身；缺失字段只给默认值，绝不抛错。
  factory TraktShow.fromJson(Map<String, dynamic> json) {
    final raw = json['show'];
    final Map<String, dynamic> show =
        raw is Map<String, dynamic> ? raw : json;
    final rawIds = show['ids'];
    final Map<String, dynamic> ids =
        rawIds is Map<String, dynamic> ? rawIds : <String, dynamic>{};
    return TraktShow(
      traktId: (ids['trakt'] as num?)?.toInt() ?? 0,
      tmdbId: (ids['tmdb'] as num?)?.toInt(),
      title: (show['title'] ?? '').toString(),
      year: (show['year'] as num?)?.toInt(),
    );
  }
}

/// 一条追更日历（GET /calendars/my/shows 的一项）。
class TraktAiring {
  const TraktAiring({
    required this.traktId,
    required this.title,
    required this.firstAired,
    required this.season,
    required this.episode,
  });

  final int traktId;
  final String title;

  /// 首播时间（Trakt 返回 UTC；展示时由调用方转本地时区）。
  final DateTime firstAired;

  final int season;
  final int episode;

  /// 容错解析：first_aired 解析失败时回退到 epoch（调用方按时间
  /// 排序时此类条目会沉底），其余缺失字段给 0/空串，绝不抛错。
  factory TraktAiring.fromJson(Map<String, dynamic> json) {
    final rawShow = json['show'];
    final Map<String, dynamic> show =
        rawShow is Map<String, dynamic> ? rawShow : <String, dynamic>{};
    final rawIds = show['ids'];
    final Map<String, dynamic> ids =
        rawIds is Map<String, dynamic> ? rawIds : <String, dynamic>{};
    final rawEpisode = json['episode'];
    final Map<String, dynamic> episode = rawEpisode is Map<String, dynamic>
        ? rawEpisode
        : <String, dynamic>{};
    final aired = DateTime.tryParse(
      (json['first_aired'] ?? '').toString(),
    );
    return TraktAiring(
      traktId: (ids['trakt'] as num?)?.toInt() ?? 0,
      title: (show['title'] ?? '').toString(),
      firstAired: aired ?? DateTime.fromMillisecondsSinceEpoch(0),
      season: (episode['season'] as num?)?.toInt() ?? 0,
      episode: (episode['number'] as num?)?.toInt() ?? 0,
    );
  }
}

/// 一次双向同步的结果（供设置页同步按钮 / 我的页展示）。
class TraktSyncResult {
  const TraktSyncResult({required this.added, required this.pushed});

  /// 从 Trakt 拉取后新加入本地追剧的条数。
  final int added;

  /// 本地追剧成功推到 Trakt watchlist 的条数。
  final int pushed;
}
