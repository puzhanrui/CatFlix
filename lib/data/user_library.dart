import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/models/video_item.dart';
import '../services/trakt/trakt_models.dart';

/// R34：我的页持久化存储（观看历史 / 收藏 / 追剧订阅）。
///
/// 为什么是 SharedPreferences 而不是 sqflite：三张表都是小量 JSON
///（历史上限 100 条、收藏/追剧各 200 条，单条只有标题/海报/站点/id/
///集数/进度/时间），与现有 SubscriptionManager、search_history_v1
///同一量级；引入 sqflite 要多一套建表/迁移/查询代码，没有收益。
///
/// 与 Store 的分工：Store 只留内存续播进度（_progress，key =
/// sessionID=站点::id::线路::集序号）；本库是「带标题/海报、可展示」
///的持久化记录，key = 站点::id（同一部片在不同源是不同条目）。
/// 播放进度由 PlayerPage 经 updatePosition 回写（节流后），
/// 播放开始由详情页/匹配页的 _openPlayer 经 recordWatch 建条目。
/// 空表时我的页显示真实空态，绝不写假条目。
class LibraryEntry {
  const LibraryEntry({
    required this.key,
    required this.title,
    required this.pic,
    required this.siteKey,
    required this.id,
    this.totalEpisodes,
    this.episodeIndex,
    this.episodeName,
    this.positionSeconds = 0,
    required this.updatedAt,
    this.traktId,
    this.tmdbId,
  });

  /// 唯一键：'$siteKey::$id'。
  final String key;
  final String title;
  final String pic;
  final String siteKey;
  final String id;

  /// 总集数（未知为 null；网格不渲染「共 n 集」，绝不印「共 0 集」）。
  final int? totalEpisodes;

  /// 最近一次播到的集序号/集名（仅历史条目有）。
  final int? episodeIndex;
  final String? episodeName;

  /// 最近一次播到的进度（秒，仅历史条目有）。
  final double positionSeconds;

  /// 加入/最近观看时间（「最近」排序的键）。
  final DateTime updatedAt;

  /// R36：Trakt 剧集 id（Trakt watchlist 同步/推送的匹配键；
  /// VideoItem 没有 trakt 字段，id 只留在本条目里，不进 toVideoItem）。
  final int? traktId;

  /// R36：TMDB id（Trakt 匹配的辅助键；同上，只留在本条目里）。
  /// 注意：Trakt-only 条目没有 TMDB 海报反查（详情页不用 TMDB
  /// 补资料，见 R41 说明 §6），只显示 Trakt 标题 + 通用占位图，
  /// 绝不编造海报。
  final int? tmdbId;

  /// 恢复成详情页可直接用的 VideoItem（带原始 siteKey/id）。
  VideoItem toVideoItem() => VideoItem(
        id: id,
        title: title,
        pic: pic,
        siteKey: siteKey,
      );

  Map<String, dynamic> toJson() => {
        'key': key,
        'title': title,
        'pic': pic,
        'siteKey': siteKey,
        'id': id,
        if (totalEpisodes != null) 'totalEpisodes': totalEpisodes,
        if (episodeIndex != null) 'episodeIndex': episodeIndex,
        if (episodeName != null) 'episodeName': episodeName,
        if (positionSeconds > 0) 'positionSeconds': positionSeconds,
        if (traktId != null) 'traktId': traktId,
        if (tmdbId != null) 'tmdbId': tmdbId,
        'updatedAt': updatedAt.millisecondsSinceEpoch,
      };

  factory LibraryEntry.fromJson(Map<String, dynamic> json) {
    final siteKey = (json['siteKey'] ?? '').toString();
    final id = (json['id'] ?? '').toString();
    return LibraryEntry(
      key: (json['key'] ?? '').toString().isEmpty
          ? '$siteKey::$id'
          : (json['key'] ?? '').toString(),
      title: (json['title'] ?? '').toString(),
      pic: (json['pic'] ?? '').toString(),
      siteKey: siteKey,
      id: id,
      totalEpisodes: (json['totalEpisodes'] as num?)?.toInt(),
      episodeIndex: (json['episodeIndex'] as num?)?.toInt(),
      episodeName: (json['episodeName'] as String?)?.toString(),
      positionSeconds: (json['positionSeconds'] as num?)?.toDouble() ?? 0,
      traktId: (json['traktId'] as num?)?.toInt(),
      tmdbId: (json['tmdbId'] as num?)?.toInt(),
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        (json['updatedAt'] as num?)?.toInt() ?? 0,
      ),
    );
  }
}

/// 我的页三张表的持久化真相源（单例，main() 启动步里 load()）。
///
/// load() 内部 try/catch：读不到 SharedPreferences 时只留空内存表，
/// 绝不抛错阻塞启动；之后每次写入仍会重试。内存表先改 + 通知，
/// 再落盘，页面不等待磁盘。
class UserLibrary extends ChangeNotifier {
  UserLibrary._();

  static final UserLibrary instance = UserLibrary._();

  static const String _historyKey = 'userlib.history.v1';
  static const String _favoritesKey = 'userlib.favorites.v1';
  static const String _followingKey = 'userlib.following.v1';

  /// 历史上限 100 条（SharedPreferences 只放小量 JSON）。
  static const int _historyCap = 100;

  /// 收藏/追剧上限 200 条。
  static const int _listCap = 200;

  SharedPreferences? _prefs;
  bool _loaded = false;

  /// 是否已完成首次加载（main 启动步里 await，首帧前即为 true）。
  bool get isLoaded => _loaded;

  List<LibraryEntry> _history = <LibraryEntry>[];
  List<LibraryEntry> _favorites = <LibraryEntry>[];
  List<LibraryEntry> _following = <LibraryEntry>[];

  /// 最近观看在前。
  List<LibraryEntry> get history => List.unmodifiable(_history);

  /// 最近收藏在前。
  List<LibraryEntry> get favorites => List.unmodifiable(_favorites);

  /// 最近追剧在前。
  List<LibraryEntry> get following => List.unmodifiable(_following);

  static String keyFor(VideoItem item) => '${item.siteKey}::${item.id}';

  static String keyForParts(String siteKey, String id) => '$siteKey::$id';

  Future<void> load() async {
    if (_loaded) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      _prefs = prefs;
      _history = _read(prefs, _historyKey);
      _favorites = _read(prefs, _favoritesKey);
      _following = _read(prefs, _followingKey);
      _loaded = true;
      notifyListeners();
    } catch (_) {
      // 启动期读不到也不阻塞：留空内存表，后续写入时再重试拿实例。
      _loaded = false;
    }
  }

  List<LibraryEntry> _read(SharedPreferences prefs, String key) {
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return <LibraryEntry>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return <LibraryEntry>[];
      return decoded
          .whereType<Map<String, dynamic>>()
          .map(LibraryEntry.fromJson)
          .where((e) => e.title.isNotEmpty && e.id.isNotEmpty)
          .toList();
    } catch (_) {
      return <LibraryEntry>[];
    }
  }

  Future<void> _ensureLoaded() async {
    if (!_loaded) await load();
    // load() 失败时 _prefs 仍可能为空：写入前再拿一次实例。
    if (_prefs == null) {
      try {
        _prefs = await SharedPreferences.getInstance();
      } catch (_) {}
    }
  }

  Future<void> _persist(String key, List<LibraryEntry> entries) async {
    final prefs = _prefs;
    if (prefs == null) return;
    try {
      await prefs.setString(
        key,
        jsonEncode(entries.map((e) => e.toJson()).toList()),
      );
    } catch (_) {
      // 磁盘写失败不影响内存表与页面，只记一笔（不抛给调用方）。
    }
  }

  bool isFavorite(String key) => _favorites.any((e) => e.key == key);

  bool isFollowing(String key) => _following.any((e) => e.key == key);

  /// 记录一次观看（播放开始时调）：有则更新集/进度并移到最前，
  /// 无则新建；超 100 条时丢最旧的。
  Future<void> recordWatch(
    VideoItem item, {
    int? episodeIndex,
    String? episodeName,
    int? totalEpisodes,
    double positionSeconds = 0,
  }) async {
    await _ensureLoaded();
    final key = keyFor(item);
    final now = DateTime.now();
    final idx = _history.indexWhere((e) => e.key == key);
    final old = idx >= 0 ? _history[idx] : null;
    final entry = LibraryEntry(
      key: key,
      title: item.title,
      pic: item.pic,
      siteKey: item.siteKey,
      id: item.id,
      totalEpisodes: totalEpisodes ?? old?.totalEpisodes,
      episodeIndex: episodeIndex ?? old?.episodeIndex,
      episodeName: episodeName ?? old?.episodeName,
      positionSeconds: positionSeconds > 0
          ? positionSeconds
          : (old?.positionSeconds ?? 0),
      updatedAt: now,
      // R36：旧条目若带 Trakt id，观看记录更新时原样保留。
      traktId: old?.traktId,
      tmdbId: old?.tmdbId,
    );
    if (idx >= 0) _history.removeAt(idx);
    _history.insert(0, entry);
    if (_history.length > _historyCap) {
      _history = _history.sublist(0, _historyCap);
    }
    notifyListeners();
    await _persist(_historyKey, _history);
  }

  /// 播放进度回写（PlayerPage 节流后调）：无历史条目时不新建
  ///（条目只在播放开始时由 recordWatch 建，避免进度流造出空条目）。
  Future<void> updatePosition(String key, double seconds) async {
    final idx = _history.indexWhere((e) => e.key == key);
    if (idx < 0) return;
    final old = _history[idx];
    if (seconds <= 0 || (old.positionSeconds - seconds).abs() < 1) return;
    _history[idx] = LibraryEntry(
      key: old.key,
      title: old.title,
      pic: old.pic,
      siteKey: old.siteKey,
      id: old.id,
      totalEpisodes: old.totalEpisodes,
      episodeIndex: old.episodeIndex,
      episodeName: old.episodeName,
      positionSeconds: seconds,
      updatedAt: DateTime.now(),
      // R36：进度回写不丢 Trakt id。
      traktId: old.traktId,
      tmdbId: old.tmdbId,
    );
    // 只改进度不重排、不通知（避免播放中我的页反复排序跳动）。
    await _persist(_historyKey, _history);
  }

  /// 收藏开关：返回切换后的新状态。
  Future<bool> toggleFavorite(VideoItem item, {int? totalEpisodes}) async {
    await _ensureLoaded();
    final key = keyFor(item);
    final idx = _favorites.indexWhere((e) => e.key == key);
    final bool nowFav;
    if (idx >= 0) {
      _favorites.removeAt(idx);
      nowFav = false;
    } else {
      _favorites.insert(
        0,
        LibraryEntry(
          key: key,
          title: item.title,
          pic: item.pic,
          siteKey: item.siteKey,
          id: item.id,
          totalEpisodes: totalEpisodes,
          updatedAt: DateTime.now(),
        ),
      );
      if (_favorites.length > _listCap) {
        _favorites = _favorites.sublist(0, _listCap);
      }
      nowFav = true;
    }
    notifyListeners();
    await _persist(_favoritesKey, _favorites);
    return nowFav;
  }

  /// 追剧开关：返回切换后的新状态（追更日历弹层用）。
  Future<bool> toggleFollowing(VideoItem item, {int? totalEpisodes}) async {
    await _ensureLoaded();
    final key = keyFor(item);
    final idx = _following.indexWhere((e) => e.key == key);
    final bool nowFollowing;
    if (idx >= 0) {
      _following.removeAt(idx);
      nowFollowing = false;
    } else {
      _following.insert(
        0,
        LibraryEntry(
          key: key,
          title: item.title,
          pic: item.pic,
          siteKey: item.siteKey,
          id: item.id,
          totalEpisodes: totalEpisodes,
          updatedAt: DateTime.now(),
        ),
      );
      if (_following.length > _listCap) {
        _following = _following.sublist(0, _listCap);
      }
      nowFollowing = true;
    }
    notifyListeners();
    await _persist(_followingKey, _following);
    return nowFollowing;
  }

  /// R36：按 key 找条目（详情页取消追剧前取 traktId/tmdbId 用）：
  /// 先查追剧，再查历史、收藏。
  LibraryEntry? findByKey(String key) {
    for (final list in <List<LibraryEntry>>[_following, _history, _favorites]) {
      final idx = list.indexWhere((e) => e.key == key);
      if (idx >= 0) return list[idx];
    }
    return null;
  }

  /// R36：给某条追剧记录补写 Trakt id（详情页关注后查到 Trakt 匹配时调）：
  /// 其余字段原样保留；找不到时不做任何事。
  Future<void> stampTraktIds(String key, int traktId, int? tmdbId) async {
    await _ensureLoaded();
    final idx = _following.indexWhere((e) => e.key == key);
    if (idx < 0) return;
    final old = _following[idx];
    _following[idx] = LibraryEntry(
      key: old.key,
      title: old.title,
      pic: old.pic,
      siteKey: old.siteKey,
      id: old.id,
      totalEpisodes: old.totalEpisodes,
      episodeIndex: old.episodeIndex,
      episodeName: old.episodeName,
      positionSeconds: old.positionSeconds,
      updatedAt: old.updatedAt,
      traktId: traktId,
      tmdbId: tmdbId,
    );
    notifyListeners();
    await _persist(_followingKey, _following);
  }

  /// R36：把 Trakt watchlist 合并进本地追剧（pull 侧；push 侧见
  /// TraktService.syncFollowing，拉取失败时它先抛错，绝不会走到这里）。
  ///
  /// 合并规则（逐条按顺序判重，命中即复用本地条目，仅补缺失的
  /// traktId/tmdbId，不改其 key/pic/siteKey/id/updatedAt；未命中则在
  /// _following 末尾追加一条 siteKey='trakt' 的新条目）：
  ///   (a) entry.traktId == show.traktId（show.traktId != 0 时）；
  ///   (b) show.tmdbId != null 且 entry.tmdbId == show.tmdbId；
  ///   (c) entry.siteKey 以 'tmdb:' 开头且 entry.id == show.tmdbId.toString()
  ///       （VideoItem 没有 tmdb-id 字段，tmdb: 源的 id 本身就是 TMDB id）；
  ///   (d) 标题归一化相等（两边 trim + lowercase，非空才比）。
  /// 空标题或 traktId == 0 的 show 直接跳过（既不新增也不计数）。
  /// 标题匹配是尽力而为（best-effort）：同名不同片可能误判，属已知局限。
  /// 完成后按 200 条上限截断（沿用 sublist(0, cap)，丢最旧的）、
  /// 只通知一次、只落盘一次，返回新增条数。
  Future<int> mergeTraktWatchlist(List<TraktShow> shows) async {
    await _ensureLoaded();
    var added = 0;
    for (final show in shows) {
      if (show.traktId == 0 || show.title.trim().isEmpty) continue;
      final normalizedTitle = show.title.trim().toLowerCase();
      final idx = _following.indexWhere((e) {
        if (show.traktId != 0 && e.traktId == show.traktId) return true;
        if (show.tmdbId != null && e.tmdbId == show.tmdbId) return true;
        if (show.tmdbId != null &&
            e.siteKey.startsWith('tmdb:') &&
            e.id == show.tmdbId.toString()) return true;
        final entryTitle = e.title.trim().toLowerCase();
        return entryTitle.isNotEmpty && entryTitle == normalizedTitle;
      });
      if (idx >= 0) {
        final old = _following[idx];
        final filledTraktId = old.traktId ?? show.traktId;
        final filledTmdbId = old.tmdbId ?? show.tmdbId;
        if (filledTraktId != old.traktId || filledTmdbId != old.tmdbId) {
          _following[idx] = LibraryEntry(
            key: old.key,
            title: old.title,
            pic: old.pic,
            siteKey: old.siteKey,
            id: old.id,
            totalEpisodes: old.totalEpisodes,
            episodeIndex: old.episodeIndex,
            episodeName: old.episodeName,
            positionSeconds: old.positionSeconds,
            updatedAt: old.updatedAt,
            traktId: filledTraktId,
            tmdbId: filledTmdbId,
          );
        }
        continue;
      }
      _following.add(LibraryEntry(
        key: 'trakt::${show.traktId}',
        title: show.title,
        pic: '',
        siteKey: 'trakt',
        id: show.traktId.toString(),
        traktId: show.traktId,
        tmdbId: show.tmdbId,
        updatedAt: DateTime.now(),
      ));
      added++;
    }
    if (_following.length > _listCap) {
      _following = _following.sublist(0, _listCap);
    }
    notifyListeners();
    await _persist(_followingKey, _following);
    return added;
  }

  /// R43 对照修正：清空观看历史（数据与存储 → 清空观看历史）。
  /// 只清历史表，收藏/追剧不动；内存与落盘同步。
  Future<void> clearHistory() async {
    await _ensureLoaded();
    _history = <LibraryEntry>[];
    notifyListeners();
    await _persist(_historyKey, _history);
  }

  /// 备份恢复后强制重读三张表（恢复直接写 SharedPreferences，
  /// 不重读的话我的页仍显示旧内存表）。
  Future<void> reloadFromPrefs() async {
    _loaded = false;
    await load();
  }

  /// R127：按 key 删一条观看历史（单条删除）；不存在时不做任何事。
  /// 只动历史表，收藏/追剧不受影响。
  Future<void> removeHistoryByKey(String key) async {
    await _ensureLoaded();
    final idx = _history.indexWhere((e) => e.key == key);
    if (idx < 0) return;
    _history.removeAt(idx);
    notifyListeners();
    await _persist(_historyKey, _history);
  }

  /// R36：按 key 删一条追剧；不存在时不做任何事。
  Future<void> removeFollowingByKey(String key) async {
    await _ensureLoaded();
    final idx = _following.indexWhere((e) => e.key == key);
    if (idx < 0) return;
    _following.removeAt(idx);
    notifyListeners();
    await _persist(_followingKey, _following);
  }
}
