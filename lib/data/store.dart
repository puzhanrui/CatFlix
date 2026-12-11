import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/models/site.dart';
import 'subscription_manager.dart';

/// 全局状态：当前源、站点清单、续播进度、选中 Tab（架构类图 Store）。
/// 续播进度（P02）由 MPV 与 Swift 回退播放器共同写入此真相源。
class Store extends ChangeNotifier {
  List<Site> _sites = <Site>[];
  List<Site> get sites => List.unmodifiable(_sites);

  /// R59：最近一次非空的猫源站点清单（换到 HTML/直播源时
  /// [sites] 被清空，但旧 JS/PY 引擎 worker 并未卸载——
  /// _swapToHtml/_swapToLive 都不 unload，见 source_swapper）。
  /// push:// 网盘分享链接解析靠它找推送/网盘站走
  /// detail→play；搜索池仍只读 [sites]，HTML 源下保持为空，
  /// 不假装可搜。冷启动直接进 HTML 源时为空（引擎未加载
  /// 任何猫源），push 解析诚实提示先切一次猫源。
  ///
  /// R65：该清单持久化到 SharedPreferences（见
  /// [_lastCatSitesKey]），冷启动恢复（[restoreLastCatSites]）
  /// 后 HTML 源下点盘搜结果仍有候选解析站。只恢复池子，
  /// 不恢复 [sites]——搜索池仍为空，语义不变。恢复的池子
  /// 是否还属于当前已加载 worker 由 push-site 日志的
  /// activeId/srcId 对照 + 失败分流（Route not found →
  /// 站点不支持）明示，不在此假装校验。
  List<Site> _lastCatSites = <Site>[];
  List<Site> get lastCatSites => List.unmodifiable(_lastCatSites);

  /// R65：[_lastCatSites] 所属订阅条目 id（换源时由
  /// [setActiveSource] 同步；持久化时一并保存，供 push-site
  /// 日志对照池—worker 是否同源）。
  String _lastCatSourceId = '';
  String get lastCatSourceId => _lastCatSourceId;

  /// R65：retained 猫源池持久化键（SharedPreferences，与
  /// subscriptions.entries 同一存储口径；JSON 字符串）。
  static const String _lastCatSitesKey = 'store.lastCatSites';

  /// R65：把当前 [_lastCatSites] 写盘（非空时由 [setSites] /
  /// [setActiveSource] 触发，fire-and-forget，失败静默——
  /// 内存池仍可用，下次换源再写）。
  Future<void> _persistLastCatSites() async {
    if (_lastCatSites.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _lastCatSitesKey,
        jsonEncode(<String, dynamic>{
          'sourceId': _lastCatSourceId,
          'savedAt': DateTime.now().millisecondsSinceEpoch,
          'sites': _lastCatSites.map((s) => s.toJson()).toList(),
        }),
      );
    } catch (_) {}
  }

  /// R65：冷启动恢复 retained 猫源池。返回恢复的站点数
  /// （0 = 无保存/解析失败）。已含内存池时不覆盖；只恢复
  /// key/api 齐全的站（Site.fromJson 容错，坏条目跳过）。
  /// 内部 try/catch，读不到只留空，绝不阻塞启动。
  Future<int> restoreLastCatSites() async {
    if (_lastCatSites.isNotEmpty) return _lastCatSites.length;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_lastCatSitesKey);
      if (raw == null || raw.isEmpty) return 0;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return 0;
      final list = decoded['sites'];
      if (list is! List) return 0;
      final sites = <Site>[];
      for (final item in list) {
        if (item is! Map) continue;
        try {
          final site = Site.fromJson(item.cast<String, dynamic>());
          if (site.key.isNotEmpty && site.api.isNotEmpty) sites.add(site);
        } catch (_) {}
      }
      if (sites.isEmpty) return 0;
      _lastCatSites = sites;
      _lastCatSourceId = (decoded['sourceId'] ?? '').toString();
      notifyListeners();
      return sites.length;
    } catch (_) {
      return 0;
    }
  }

  /// key = sessionID（片名+站点+id 归一），value = 已播秒数。
  final Map<String, double> _progress = <String, double>{};
  double progressOf(String key) => _progress[key] ?? 0;

  String _selectedTab = 'video';
  String get selectedTab => _selectedTab;

  String _activeSourceId = '';
  String get activeSourceId => _activeSourceId;

  /// R34 §九.1：当前订阅的显示名（如「唐三」），由 main() 的
  /// _wireActiveSourceName 从 SubscriptionManager 同步；无订阅时为空，
  /// 首页源胶囊回退显示数据源名（豆瓣首页 / TMDB 首页）。
  String _activeSourceName = '';
  String get activeSourceName => _activeSourceName;

  void setActiveSourceName(String name) {
    if (_activeSourceName == name) return;
    _activeSourceName = name;
    notifyListeners();
  }

  /// R57：当前源是 HTML 网页源时的条目（媒体页整页显示该
  /// 网页，见 html_home_page.dart）；非 HTML 当前源为 null。
  /// 由换源链（SourceSwapper._swapToHtml）/ 冷启动恢复写入。
  SubscriptionEntry? _activeHtmlEntry;
  SubscriptionEntry? get activeHtmlEntry => _activeHtmlEntry;

  void setActiveHtmlEntry(SubscriptionEntry? entry) {
    if (_activeHtmlEntry?.id == entry?.id &&
        _activeHtmlEntry?.address == entry?.address) {
      return;
    }
    _activeHtmlEntry = entry;
    notifyListeners();
  }

  void setSites(List<Site> sites) {
    _sites = sites;
    // R59：非空清单即当前猫源构成，同步留存供 push 解析；
    // 清空（HTML/直播/删除回退）不抹留存，理由见 lastCatSites。
    // R65：留存同时写盘（冷启动恢复用）。
    if (sites.isNotEmpty) {
      _lastCatSites = List<Site>.of(sites);
      unawaited(_persistLastCatSites());
    }
    notifyListeners();
  }

  void setActiveSource(String id) {
    _activeSourceId = id;
    // R65：留存池的所属订阅 id 与运行时 active 对齐——
    // setSites 常先于 setActiveSource 调用（main 的
    // sourceChanged 监听），写盘时若还是旧 id 会记错源；
    // 这里 id 一变就补写一次，push-site 日志才能对照。
    if (id.isNotEmpty &&
        _lastCatSites.isNotEmpty &&
        _lastCatSourceId != id) {
      _lastCatSourceId = id;
      unawaited(_persistLastCatSites());
    }
    // R57：切到任何非该 HTML 条目的源（JS/PY/子集/直播/
    // 删除回退的空 id）都清掉 HTML 整页态——各既有换源路径
    // 只调 setActiveSource 即可自动退出网页首页，不必逐处
    // 补清理。HTML 换源的顺序是先 setActiveSource 再
    // setActiveHtmlEntry，不受此清影响。
    if (_activeHtmlEntry != null && _activeHtmlEntry!.id != id) {
      _activeHtmlEntry = null;
    }
    notifyListeners();
  }

  void setSelectedTab(String tab) {
    if (_selectedTab == tab) return;
    _selectedTab = tab;
    notifyListeners();
  }

  void updateProgress(String key, double value) {
    if (value <= 0) return;
    _progress[key] = value;
    notifyListeners();
  }

  void removeProgress(String key) {
    _progress.remove(key);
    notifyListeners();
  }

  /// 恢复续播位置（秒），无记录返回 0。
  double resumePosition(String key) => _progress[key] ?? 0;
}
