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

  /// R47：本地导入源的主副本目录（相对 ApplicationSupport 的路径，
  /// 形如 `localsources/<entryId>`）。非 null 即本地源：address 是
  /// 合成标识 `local://<entryId>/<入口文件相对路径>`（后缀保证
  /// classify/类型角标正确，入口相对路径由此解析，不另存字段），
  /// 运行时拼 ApplicationSupport 绝对路径读文件。主副本不放
  /// scriptcache——那会被 120MB 淘汰/清除缓存删掉，只当部署缓存。
  String? localDir;

  /// R47：本地源入口类型（'js' / 'py' / 'json' / 'html' / 'live'；ZIP 包按包内
  /// 入口归一到这三类之一）。与 address 后缀一致，换源本地分支
  /// 以它分发，不靠 classify 猜。
  String? localKind;

  /// R47：本地源入口文件内容的 md5（导入时计算）。重复导入按它
  /// 判重：内容相同跳过并提示，同名不同内容并存。
  String? localMd5;

  /// R57：显式类型（枚举名，如 'html'）。普通网页 URL 无后缀
  /// 可判（https://example.com/app 与 JSON 配置地址同形），
  /// 必须靠添加时写入的显式 kind 区分；老数据/旧备份缺此
  /// 字段为 null，按 [effectiveKind] 从 localKind/address
  /// 推导，双向兼容（老版本读到多出的键自动忽略）。
  String? kind;

  /// R75：PY 源形态标记（'spider' / 'service'）。导入时静态
  /// 识别或激活成功时写入，资源卡片据此标注「PY 直播」；
  /// 未识别/老数据为 null，卡片保持普通 PY 标注不猜测。
  String? pyShape;

  bool get isLocal => localDir != null && localDir!.isNotEmpty;

  /// R57：条目的有效类型——显式 [kind] 优先，其次本地入口
  /// 类型 [localKind]，最后按地址形态 classify。所有条目级
  /// 分发（换源/角标/筛选/冷启动）都走这里，不再直接对
  /// address classify，否则无后缀的 HTML 网页源会被误判
  /// JSON 配置。
  SubscriptionKind get effectiveKind {
    final explicit = SubscriptionDescriptor.kindFromName(kind);
    if (explicit != null) return explicit;
    switch (localKind) {
      case 'js':
        return SubscriptionKind.js;
      case 'py':
        return SubscriptionKind.py;
      case 'json':
        return SubscriptionKind.json;
      case 'html':
        return SubscriptionKind.html;
      case 'live':
        // R104：本地导入的 m3u/m3u8/txt 直播列表文件。
        return SubscriptionKind.live;
      case 'lx':
        // R135：本地导入的洛雪 LX 音源脚本（.js，但不是猫源）。
        return SubscriptionKind.lx;
    }
    return SubscriptionDescriptor.classify(address).kind;
  }

  bool get isHtml => effectiveKind == SubscriptionKind.html;

  /// R85：网页音乐独立资源（与猫源同列、永不成为当前源）。
  bool get isMusic => effectiveKind == SubscriptionKind.music;

  /// R135：洛雪 LX 音源（与猫源/网页音乐平级的独立资源，
  /// 永不成为当前源、不参与换源链）。
  bool get isLx => effectiveKind == SubscriptionKind.lx;

  /// R135：独立音乐类资源（网页音乐 + LX 音源）统一守卫：
  /// 永不成为当前源。原 isMusic 守卫逐处泛化到这里，
  /// 只与网页音乐相关的呈现仍用 [isMusic]。
  bool get isStandaloneMusic => isMusic || isLx;

  SubscriptionEntry({
    String? id,
    required this.name,
    required this.address,
    this.addedAt,
    this.lastLatencyMs,
    this.latencyFailed = false,
    this.lastSiteCount,
    this.lastSearchableCount,
    this.localDir,
    this.localKind,
    this.localMd5,
    this.kind,
    this.pyShape,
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
      // R54：直播列表地址同样去后缀派生名称。
      if (last.endsWith('.m3u')) last = last.substring(0, last.length - 4);
      if (last.endsWith('.m3u8')) last = last.substring(0, last.length - 5);
      if (last.endsWith('.txt')) last = last.substring(0, last.length - 4);
      // R57：HTML 网页地址同样去后缀派生名称。
      if (last.endsWith('.html')) last = last.substring(0, last.length - 5);
      if (last.endsWith('.htm')) last = last.substring(0, last.length - 4);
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
        // R47：本地源字段同走可选写入模式（见上方兼容说明）。
        if (localDir != null) 'localDir': localDir,
        if (localKind != null) 'localKind': localKind,
        if (localMd5 != null) 'localMd5': localMd5,
        // R57：显式类型同走可选写入（备份原样透传条目 JSON，
        // 远程 HTML 源的 kind 随备份带走；本地 HTML 与其它
        // 本地源同口径不进备份，见 backup_service）。
        if (kind != null) 'kind': kind,
        if (pyShape != null) 'pyShape': pyShape,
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
        localDir: json['localDir']?.toString(),
        localKind: json['localKind']?.toString(),
        localMd5: json['localMd5']?.toString(),
        kind: json['kind']?.toString(),
        pyShape: json['pyShape']?.toString(),
      );
}

/// 订阅地址形态（照 v63 SubscriptionDescriptor；R28 新增 py）。
/// R54 新增 live：m3u/txt 直播列表地址直加为直播源。
/// R57 新增 html：网页整页作首页 + window.fm 桥（见
/// html_home_page.dart）；.html/.htm 地址可由 classify 判，
/// 无后缀的普通网页 URL 靠条目显式 kind 区分。
/// R85 新增 music：网页音乐独立资源（显式 kind 登记，classify
/// 永不返回——普通 https 网页地址与 JSON/HTML 同形不猜）。
/// R135 新增 lx：洛雪 LX 音源（同理只靠显式 kind / localKind
/// 登记，classify 永不猜——LX 脚本链接与 JS 猫源同为 .js，
/// 猜错会把音源脚本当猫源部署）。
enum SubscriptionKind { md5, js, json, py, live, html, music, lx }

class SubscriptionDescriptor {
  final SubscriptionKind kind;
  final String? md5Url;
  final String? jsUrl;
  final String? jsonUrl;

  /// R28：PY 源直链（.py 蜘蛛文件地址）。
  final String? pyUrl;

  /// R54：直播列表直链（.m3u/.txt 频道列表地址）。
  final String? liveUrl;

  /// R57：HTML 网页地址（.html/.htm 直链）。
  final String? htmlUrl;

  /// R85：网页音乐地址（仅显式 kind 条目，classify 不产生）。
  final String? musicUrl;

  /// R135：LX 音源脚本地址（仅显式 kind 条目，classify 不产生）。
  final String? lxUrl;

  const SubscriptionDescriptor({
    required this.kind,
    this.md5Url,
    this.jsUrl,
    this.jsonUrl,
    this.pyUrl,
    this.liveUrl,
    this.htmlUrl,
    this.musicUrl,
    this.lxUrl,
  });

  /// R57：显式 kind 字段（枚举名）→ 枚举；未知/缺失返回
  /// null，调用方回退推导（老数据/手改备份不崩）。
  static SubscriptionKind? kindFromName(String? name) {
    switch (name) {
      case 'md5':
        return SubscriptionKind.md5;
      case 'js':
        return SubscriptionKind.js;
      case 'json':
        return SubscriptionKind.json;
      case 'py':
        return SubscriptionKind.py;
      case 'live':
        return SubscriptionKind.live;
      case 'html':
        return SubscriptionKind.html;
      case 'music':
        return SubscriptionKind.music;
      case 'lx':
        return SubscriptionKind.lx;
      default:
        return null;
    }
  }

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
      case SubscriptionKind.live:
        return '直播';
      case SubscriptionKind.html:
        return 'HTML';
      case SubscriptionKind.music:
        return '音乐';
      case SubscriptionKind.lx:
        return 'LX音源';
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
    // R48：本地导入源的合成 address `local://<id>/<文件名>` 里
    // 文件名是用户原名，可能带 #/?/空格（如「a#b.py」）——不能
    // 按远程 URL 剥 query/fragment，否则后缀被截断、PY 角标/
    // 分类胶囊误判成 JSON。本地地址直接按完整后缀判（换源分发
    // 本就以 localKind 为准，这里只保证角标/筛选正确）。
    if (trimmed.toLowerCase().startsWith('local://')) {
      final lower = trimmed.toLowerCase();
      if (lower.endsWith('.py')) {
        return SubscriptionDescriptor(kind: SubscriptionKind.py, pyUrl: trimmed);
      }
      if (lower.endsWith('.md5')) {
        return SubscriptionDescriptor(
          kind: SubscriptionKind.md5,
          md5Url: trimmed,
          jsUrl: trimmed.substring(0, trimmed.length - 4),
        );
      }
      if (lower.endsWith('.js')) {
        return SubscriptionDescriptor(kind: SubscriptionKind.js, jsUrl: trimmed);
      }
      if (lower.endsWith('.m3u') ||
          lower.endsWith('.m3u8') ||
          lower.endsWith('.txt')) {
        return SubscriptionDescriptor(kind: SubscriptionKind.live, liveUrl: trimmed);
      }
      // R57：本地导入的 .html/.htm 网页源。
      if (lower.endsWith('.html') || lower.endsWith('.htm')) {
        return SubscriptionDescriptor(kind: SubscriptionKind.html, htmlUrl: trimmed);
      }
      return SubscriptionDescriptor(kind: SubscriptionKind.json, jsonUrl: trimmed);
    }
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
    // R54：.m3u/.txt 直播列表（.m3u8 单流不在此列，仍落 json 分支
    // 由换源时内容嗅探兜底判错并明示）。
    if (lowered.endsWith('.m3u') || lowered.endsWith('.txt')) {
      return SubscriptionDescriptor(kind: SubscriptionKind.live, liveUrl: trimmed);
    }
    // R57：.html/.htm 网页直链判 HTML 源。无后缀的普通网页
    // URL 不在这里猜——与 JSON 配置地址同形，误判会伤配置
    // 订阅；那类靠添加 HTML 时写入的显式 kind 区分。
    if (lowered.endsWith('.html') || lowered.endsWith('.htm')) {
      return SubscriptionDescriptor(kind: SubscriptionKind.html, htmlUrl: trimmed);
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
    // R85/R135：网页音乐与 LX 音源永不成为当前源——active
    // 指向独立音乐条目（手改备份/旧数据）或为空时，回退到
    // 首个非独立音乐条目。
    final activeEntry = active;
    if (activeEntry == null || activeEntry.isStandaloneMusic) {
      _activeId = '';
      for (final e in _entries) {
        if (!e.isStandaloneMusic) {
          _activeId = e.id;
          break;
        }
      }
    }
  }

  Future<void> _persist() async {
    await _prefs.setString(
      _entriesKey,
      jsonEncode(_entries.map((e) => e.toJson()).toList()),
    );
    await _prefs.setString(_activeKey, _activeId);
  }

  /// 添加订阅；名称空时从地址派生。返回是否成功（重复地址拒绝）。
  /// R57：[kind] 为显式类型（HTML 网页添加时传入，普通网页
  /// URL 靠它与 JSON 配置区分）；不传则按地址形态推导。
  bool addEntry({String? name, required String address, SubscriptionKind? kind}) {
    final addr = address.trim();
    if (addr.isEmpty) return false;
    if (_entries.any((e) => e.address == addr)) return false;
    final entry = SubscriptionEntry(
      name: (name == null || name.trim().isEmpty) ? SubscriptionEntry.deriveName(addr) : name.trim(),
      address: addr,
      // R31：新条目盖添加时间戳，卡片可显示真实日期。
      addedAt: DateTime.now().millisecondsSinceEpoch,
      kind: kind?.name,
    );
    _entries.add(entry);
    _persist();
    notifyListeners();
    return true;
  }

  /// R47：注册一条本地导入源。id 由导入器预先生成（主副本目录
  /// `localsources/<id>` 要先于条目落盘），address 为合成标识
  /// `local://<id>/<入口相对路径>`。判重不在这里：导入器先按
  /// [findLocalByMd5] 做内容判重；这里只防 id/address 撞车。
  /// 返回新条目，撞车返回 null。
  SubscriptionEntry? addLocalEntry({
    required String id,
    required String name,
    required String address,
    required String localDir,
    required String localKind,
    required String localMd5,
    String? pyShape,
  }) {
    if (_entries.any((e) => e.id == id || e.address == address)) return null;
    final entry = SubscriptionEntry(
      id: id,
      name: name.trim().isEmpty ? '本地源' : name.trim(),
      address: address,
      addedAt: DateTime.now().millisecondsSinceEpoch,
      localDir: localDir,
      localKind: localKind,
      localMd5: localMd5,
      // R57：本地 HTML 同步写显式 kind（与 localKind 一致，
      // effectiveKind 任一路径都判 html）。R135：本地 LX 同理
      // 写显式 kind=lx，防 .js 后缀被 classify 误判 JS 猫源。
      kind: (localKind == 'html' || localKind == 'live' || localKind == 'lx')
          ? localKind
          : null,
      pyShape: pyShape,
    );
    _entries.add(entry);
    _persist();
    notifyListeners();
    return entry;
  }

  /// R47：按入口内容 md5 找已导入的本地源（重复导入判重）。
  SubscriptionEntry? findLocalByMd5(String md5) {
    for (final e in _entries) {
      if (e.isLocal && e.localMd5 == md5) return e;
    }
    return null;
  }

  /// 重命名（Y04）。
  void renameEntry(String id, String name) {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx < 0 || name.trim().isEmpty) return;
    _entries[idx].name = name.trim();
    _persist();
    notifyListeners();
  }

  /// R57：给已有条目补/改显式类型（如同一网址先按 JSON
  /// 配置添加、后经 HTML 入口添加时升级为 HTML，不必删了
  /// 重加）。条目不存在返回 false。
  bool setEntryKind(String id, SubscriptionKind kind) {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx < 0) return false;
    if (_entries[idx].kind == kind.name) return true;
    _entries[idx].kind = kind.name;
    _persist();
    notifyListeners();
    return true;
  }

  /// R63：编辑条目（名称 + 地址）。返回 null = 成功，非 null =
  /// 中文错误原因（不落盘）。地址与其它条目重复时拒绝，避免
  /// 两张卡指向同一源后判重/激活口径混乱。地址真的变化时
  /// 清掉旧地址的测速与站点计数缓存（卡片回「未检测/-」，
  /// 由上层重新测速/换源回填），不拿旧数据冒充新地址的。
  /// 本地源地址是合成标识，调用方不传新地址（传了也忽略，
  /// 只改名），防把 local:// 入口改坏。
  String? editEntry(String id, {required String name, String? address}) {
    final idx = _entries.indexWhere((e) => e.id == id);
    if (idx < 0) return '源不存在，可能已被删除';
    final newName = name.trim();
    if (newName.isEmpty) return '名称不能为空';
    final entry = _entries[idx];
    var newAddress = entry.address;
    if (!entry.isLocal && address != null) {
      newAddress = address.trim();
      if (newAddress.isEmpty) return '地址不能为空';
      if (_entries.any((e) => e.id != id && e.address == newAddress)) {
        return '该地址已存在于源列表中';
      }
    }
    final addressChanged = newAddress != entry.address;
    entry.name = newName;
    entry.address = newAddress;
    if (addressChanged) {
      entry.lastLatencyMs = null;
      entry.latencyFailed = false;
      entry.lastSiteCount = null;
      entry.lastSearchableCount = null;
    }
    _persist();
    notifyListeners();
    return null;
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
    if (_activeId == id) {
      // R85/R135：回退首个非独立音乐条目（永不成为当前源）。
      _activeId = '';
      for (final e in _entries) {
        if (!e.isStandaloneMusic) {
          _activeId = e.id;
          break;
        }
      }
    }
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
    // R85/R135：网页音乐与 LX 音源不参与换源，拒绝设为当前源。
    if (!_entries.any((e) => e.id == id && !e.isStandaloneMusic)) return;
    _activeId = id;
    _persist();
    notifyListeners();
  }

  /// R75：写入 PY 源形态标记（导入识别/激活成功时调用，
  /// 卡片标注「PY 直播」的数据源）。值不变不落盘不通知。
  void setEntryPyShape(String id, String? shape) {
    for (final entry in _entries) {
      if (entry.id != id) continue;
      if (entry.pyShape == shape) return;
      entry.pyShape = shape;
      _persist();
      notifyListeners();
      return;
    }
  }
}
