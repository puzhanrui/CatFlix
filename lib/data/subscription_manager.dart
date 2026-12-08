import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// 订阅条目（Y01：名称 + 地址）。
class SubscriptionEntry {
  final String id;
  String name;
  String address;

  /// R31：添加时间（epoch ms）。新条目由 [SubscriptionManager.addEntry]
  /// 盖戳；R31 之前添加的老条目无此数据，为 null —— 卡片日期位显示
  /// 「—」，绝不伪造日期。
  int? addedAt;

  /// R31：最近一次测速耗时（ms）。null 且 [latencyFailed] 为 false =
  /// 从未测速（卡片显示灰色「未检测」）。
  int? lastLatencyMs;

  /// R31：最近一次测速超时/失败（卡片显示红色「超时」）。
  bool latencyFailed;

  /// R31：最近一次换源成功时该源的站点总数 / 可搜索数（与资源页
  /// 站点总览同口径，见 sources_page 的 buildSearchPool 计数）。
  /// 从未成功激活过的源为 null，卡片显示「-」，绝不编造。
  int? lastSiteCount;
  int? lastSearchableCount;

  SubscriptionEntry({
    String? id,
    required this.name,
    required this.address,
    this.addedAt,
    this.lastLatencyMs,
    this.latencyFailed = false,
    this.lastSiteCount,
    this.lastSearchableCount,
  }) : id = id ?? const Uuid().v4();

  /// 从地址派生可读名称（照 v63：优先路径末段去 .md5/.js，否则 host）。
  static String deriveName(String address) {
    try {
      final uri = Uri.parse(address);
      var last = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : uri.host;
      if (last.endsWith('.md5')) last = last.substring(0, last.length - 4);
      if (last.endsWith('.js')) last = last.substring(0, last.length - 3);
      // R28：PY 源地址同样去后缀派生名称。
      if (last.endsWith('.py')) last = last.substring(0, last.length - 3);
      return last.isEmpty ? uri.host : last;
    } catch (_) {
      return address;
    }
  }

  /// R31：可选字段仅在有值时写入，老版本读到多出的键自动忽略、
  /// 本版本读老数据时缺键即 null —— 双向兼容。
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'address': address,
        if (addedAt != null) 'addedAt': addedAt,
        if (lastLatencyMs != null) 'lastLatencyMs': lastLatencyMs,
        if (latencyFailed) 'latencyFailed': true,
        if (lastSiteCount != null) 'lastSiteCount': lastSiteCount,
        if (lastSearchableCount != null) 'lastSearchableCount': lastSearchableCount,
      };

  factory SubscriptionEntry.fromJson(Map<String, dynamic> json) => SubscriptionEntry(
        id: json['id']?.toString(),
        name: (json['name'] ?? '').toString(),
        address: (json['address'] ?? '').toString(),
        addedAt: (json['addedAt'] as num?)?.toInt(),
        lastLatencyMs: (json['lastLatencyMs'] as num?)?.toInt(),
        latencyFailed: json['latencyFailed'] == true,
        lastSiteCount: (json['lastSiteCount'] as num?)?.toInt(),
        lastSearchableCount: (json['lastSearchableCount'] as num?)?.toInt(),
      );
}

/// 订阅地址形态（照 v63 SubscriptionDescriptor；R28 新增 py）。
enum SubscriptionKind { md5, js, json, py }

class SubscriptionDescriptor {
  final SubscriptionKind kind;
  final String? md5Url;
  final String? jsUrl;
  final String? jsonUrl;

  /// R28：PY 源直链（.py 蜘蛛文件地址）。
  final String? pyUrl;

  const SubscriptionDescriptor({
    required this.kind,
    this.md5Url,
    this.jsUrl,
    this.jsonUrl,
    this.pyUrl,
  });

  /// 列表角标文案（R28：对齐 biecuile 资源页的类型标识）。
  String get kindLabel {
    switch (kind) {
      case SubscriptionKind.md5:
        return 'MD5';
      case SubscriptionKind.js:
        return 'JS';
      case SubscriptionKind.json:
        return 'JSON';
      case SubscriptionKind.py:
        return 'PY';
    }
  }

  /// 根据地址形态分类：.md5 直链 / index.js 直链 / .py 直链 / JSON 订阅。
  ///
  /// R28 修复：旧版直接对整串地址 endsWith 判后缀，地址只要带 query
  /// （`index.js?token=…`、`….md5?v=2`、CDN 签名参数）或 fragment 就全部
  /// 落进 json 分支，随后被当成 JS 脚本部署、验活必失败——这是「md5 猫源
  /// 切换不成功」的一个确定性成因。现先剥离 ?/# 之后的部分再判后缀，
  /// 后缀比较不区分大小写；派生 URL 保留原始 query。
  static SubscriptionDescriptor classify(String raw) {
    final trimmed = raw.trim();
    var pathEnd = trimmed.length;
    for (final sep in const ['?', '#']) {
      final i = trimmed.indexOf(sep);
      if (i >= 0 && i < pathEnd) pathEnd = i;
    }
    final pathPart = trimmed.substring(0, pathEnd);
    final suffix = trimmed.substring(pathEnd); // 原始 query/fragment（可为空）
    final lowered = pathPart.toLowerCase();
    if (lowered.endsWith('.py')) {
      return SubscriptionDescriptor(kind: SubscriptionKind.py, pyUrl: trimmed);
    }
    if (lowered.endsWith('.md5')) {
      // R30 修复：R28 版派生 jsUrl 时丢掉了 query/fragment 后缀——
      // 带签名参数的 .md5 地址（…/index.js.md5?token=…）校验文件能
      // 下（md5Url 是全串），派生出的 JS 地址却没了 token，下载
      // 403/404，换源死在 download 阶段。与下方 .js 分支一致保留后缀。
      final jsUrl = pathPart.substring(0, pathPart.length - 4) + suffix;
      return SubscriptionDescriptor(kind: SubscriptionKind.md5, md5Url: trimmed, jsUrl: jsUrl);
    }
    if (lowered.endsWith('.js')) {
      return SubscriptionDescriptor(
        kind: SubscriptionKind.js,
        jsUrl: trimmed,
        md5Url: '$pathPart.md5$suffix',
      );
    }
    return SubscriptionDescriptor(kind: SubscriptionKind.json, jsonUrl: trimmed);
  }
}

/// 多订阅管理（Y01/Y04）：增删/切换/重命名，持久化到 SharedPreferences。
class SubscriptionManager extends ChangeNotifier {
  SubscriptionManager(this._prefs) {
    _load();
  }

  final SharedPreferences _prefs;
  static const String _entriesKey = 'subscriptions.entries';
  static const String _activeKey = 'subscriptions.activeId';

  List<SubscriptionEntry> _entries = <SubscriptionEntry>[];
  List<SubscriptionEntry> get entries => List.unmodifiable(_entries);

  String _activeId = '';
  String get activeId => _activeId;

  SubscriptionEntry? get active {
    for (final e in _entries) {
      if (e.id == _activeId) return e;
    }
    return null;
  }

  void _load() {
    final raw = _prefs.getString(_entriesKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          _entries = decoded
              .whereType<Map<String, dynamic>>()
              .map(SubscriptionEntry.fromJson)
              .toList();
        }
      } catch (_) {
        _entries = <SubscriptionEntry>[];
      }
    }
    _activeId = _prefs.getString(_activeKey) ?? '';
    if (_activeId.isEmpty && _entries.isNotEmpty) _activeId = _entries.first.id;
  }

  Future<void> _persist() async {
    await _prefs.setString(
      _entriesKey,
      jsonEncode(_entries.map((e) => e.toJson()).toList()),
    );
    await _prefs.setString(_activeKey, _activeId);
  }

  /// 添加订阅；名称空时从地址派生。返回是否成功（重复地址拒绝）。
  bool addEntry({String? name, required String address}) {
    final addr = address.trim();
    if (addr.isEmpty) return false;
    if (_entries.any((e) => e.address == addr)) return false;
    final entry = SubscriptionEntry(
      name: (name == null || name.trim().isEmpty) ? SubscriptionEntry.deriveName(addr) : name.trim(),
      address: addr,
      // R31：新条目盖添加时间戳，卡片可显示真实日期。
      addedAt: DateTime.now().millisecondsSinceEpoch,
    );
    _entries.add(entry);
    _persist();
    notifyListeners();
    return true;
  }

  /// 重命名（Y04）。
  void renameEntry(String id, String name) {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx < 0 || name.trim().isEmpty) return;
    _entries[idx].name = name.trim();
    _persist();
    notifyListeners();
  }

  /// 更新地址。
  void updateAddress(String id, String address) {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx < 0 || address.trim().isEmpty) return;
    _entries[idx].address = address.trim();
    _persist();
    notifyListeners();
  }

  /// 删除（Y04）：配置站/内置源不在此列表，天然不可误删。
  void deleteEntry(String id) {
    _entries.removeWhere((e) => e.id == id);
    if (_activeId == id) _activeId = _entries.isNotEmpty ? _entries.first.id : '';
    _persist();
    notifyListeners();
  }

  /// R31：记录一次测速成功（毫秒），并持久化。
  void recordLatency(String id, int elapsedMs) {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    _entries[idx].lastLatencyMs = elapsedMs;
    _entries[idx].latencyFailed = false;
    _persist();
    notifyListeners();
  }

  /// R31：记录一次测速超时/失败，并持久化。
  void recordLatencyFailure(String id) {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    _entries[idx].lastLatencyMs = null;
    _entries[idx].latencyFailed = true;
    _persist();
    notifyListeners();
  }

  /// R31：记录换源成功后的站点计数（总数 / 可搜索数），并持久化。
  void recordSiteCounts(String id, int siteCount, int searchableCount) {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx < 0) return;
    _entries[idx].lastSiteCount = siteCount;
    _entries[idx].lastSearchableCount = searchableCount;
    _persist();
    notifyListeners();
  }

  /// R43：拖拽排序落位——按 [orderedIds] 给出的完整 id 顺序重排
  /// [_entries] 并持久化。顺序即 entries 顺序：[_persist] 按列表序
  /// 写 JSON、[_load] 按 JSON 序读回不重排，重启后保持；首页
  /// 「切换资源」弹层与资源页都按 entries 序显示，排序后自动跟随。
  /// 校验：id 集合必须与现有条目完全一致（不多不少不重复），否则
  /// 拒绝且不写盘；顺序未变同样不写盘不通知。返回是否真的重排了。
  bool reorderEntries(List<String> orderedIds) {
    if (orderedIds.length != _entries.length) return false;
    final byId = <String, SubscriptionEntry>{
      for (final e in _entries) e.id: e,
    };
    if (orderedIds.toSet().length != orderedIds.length) return false;
    final reordered = <SubscriptionEntry>[];
    for (final id in orderedIds) {
      final entry = byId[id];
      if (entry == null) return false;
      reordered.add(entry);
    }
    var changed = false;
    for (var i = 0; i < _entries.length; i++) {
      if (_entries[i].id != reordered[i].id) {
        changed = true;
        break;
      }
    }
    if (!changed) return false;
    _entries = reordered;
    _persist();
    notifyListeners();
    return true;
  }

  /// 切换当前订阅（触发换源由上层 SourceManager 完成）。
  void setActive(String id) {
    if (!_entries.any((e) => e.id == id)) return;
    _activeId = id;
    _persist();
    notifyListeners();
  }
}
