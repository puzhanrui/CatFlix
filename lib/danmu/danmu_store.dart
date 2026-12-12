import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// R73：弹幕源存储（设置 → 播放 → 弹幕源 / 默认显示弹幕）。
///
/// 对标 biecuile 弹幕视频（用户 2026-12-12 提供）：弹幕源是一张
/// 有序列表，播放时按从上到下的顺序依次匹配、匹配到即停止；
/// 每条源有名称、根地址（填到 token 为止，不带 /api/v2）、开关。
/// 添加时分「LogVar 弹幕服务器 / 弹弹play 开放平台」两类，二者
/// 走同一套弹弹play 兼容 API 形态（见 danmu_client.dart）；
/// biecuile 的第三类「本机弹幕插件（JS）」在 CatFlix 没有对应
/// 引擎，不提供入口（添加页说明里写明，不画假入口）。
///
/// 安全边界：源地址可能含 token，只存在本机 SharedPreferences，
/// 默认不内置任何源；日志只记 host（见 danmu_client.dart），
/// 绝不把地址全文写进日志。
///
/// 写法对齐 player/play_settings.dart：单例 ChangeNotifier，
/// load() 内部 try/catch 绝不抛错，setter 先改内存、写盘、再
/// notifyListeners。
enum DanmuSourceType {
  logvar,
  dandanplay;

  String get label => switch (this) {
        DanmuSourceType.logvar => 'LogVar 弹幕服务器',
        DanmuSourceType.dandanplay => '弹弹play 开放平台',
      };

  static DanmuSourceType fromStored(String? value) =>
      value == 'dandanplay' ? DanmuSourceType.dandanplay : DanmuSourceType.logvar;
}

/// 一条弹幕源。[root] 为根地址（到 token 为止，无尾斜杠、
/// 不带 /api/v2，保存时已规范化，见 [DanmuStore.normalizeRoot]）。
class DanmuSource {
  DanmuSource({
    required this.id,
    required this.name,
    required this.root,
    required this.type,
    this.enabled = true,
  });

  final String id;
  String name;
  String root;
  DanmuSourceType type;
  bool enabled;

  /// 日志/测速只允许出现的 host 部分（不含 token 路径）。
  String get host {
    final uri = Uri.tryParse(root);
    if (uri == null || uri.host.isEmpty) return '(无效地址)';
    return uri.host;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'root': root,
        'type': type.name,
        'enabled': enabled,
      };

  static DanmuSource? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final root = (raw['root'] ?? '').toString().trim();
    if (root.isEmpty) return null;
    return DanmuSource(
      id: (raw['id'] ?? '').toString().isEmpty
          ? 'src-${root.hashCode}'
          : raw['id'].toString(),
      name: (raw['name'] ?? '').toString(),
      root: root,
      type: DanmuSourceType.fromStored(raw['type']?.toString()),
      enabled: raw['enabled'] != false,
    );
  }
}

class DanmuStore extends ChangeNotifier {
  DanmuStore._();

  static final DanmuStore instance = DanmuStore._();

  static const String _kSources = 'danmu.sources.v1';
  static const String _kDefaultShow = 'danmu.default_show.v1';

  /// 弹幕源有序列表（匹配顺序即列表顺序）。
  final List<DanmuSource> sources = <DanmuSource>[];

  /// 默认显示弹幕（设置 → 播放开关，默认开，与 biecuile 一致）。
  /// 播放页弹幕初始状态取此值；R74 起视频页弹幕面板的
  /// 「显示弹幕」与此为同一开关，面板改动写回这里。
  bool defaultShow = true;

  /// 已启用的源（匹配/测速只用这些？测速测全部，见源管理页）。
  List<DanmuSource> get enabledSources =>
      sources.where((s) => s.enabled).toList();

  /// 启动期预读（main() 调用）；读不到只留默认值，绝不抛错。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      defaultShow = prefs.getBool(_kDefaultShow) ?? true;
      final raw = prefs.getString(_kSources);
      sources.clear();
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final item in decoded) {
            final source = DanmuSource.fromJson(item);
            if (source != null) sources.add(source);
          }
        }
      }
      notifyListeners();
    } catch (_) {}
  }

  Future<void> _save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kSources,
      jsonEncode(sources.map((s) => s.toJson()).toList()),
    );
    notifyListeners();
  }

  Future<void> setDefaultShow(bool value) async {
    if (defaultShow == value) return;
    defaultShow = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kDefaultShow, value);
    notifyListeners();
  }

  /// 新增一条源（追加到列表末尾，即匹配顺序最后）。
  Future<DanmuSource> add({
    required String name,
    required String root,
    required DanmuSourceType type,
  }) async {
    final source = DanmuSource(
      id: 'src-${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      root: root,
      type: type,
    );
    sources.add(source);
    await _save();
    return source;
  }

  /// 编辑已有源（名称/地址/类型；开关与顺序不变）。
  Future<void> update(
    DanmuSource source, {
    required String name,
    required String root,
    required DanmuSourceType type,
  }) async {
    source.name = name;
    source.root = root;
    source.type = type;
    await _save();
  }

  Future<void> setEnabled(DanmuSource source, bool value) async {
    if (source.enabled == value) return;
    source.enabled = value;
    await _save();
  }

  Future<void> remove(DanmuSource source) async {
    sources.remove(source);
    await _save();
  }

  /// 拖动排序落盘。[oldIndex]/[newIndex] 为
  /// ReorderableListView.onReorder 的原始下标。
  Future<void> reorder(int oldIndex, int newIndex) async {
    if (oldIndex < 0 || oldIndex >= sources.length) return;
    var target = newIndex;
    if (target > oldIndex) target -= 1;
    if (target < 0) target = 0;
    if (target >= sources.length) target = sources.length - 1;
    if (target == oldIndex) return;
    final item = sources.removeAt(oldIndex);
    sources.insert(target, item);
    await _save();
  }

  /// 测速后按耗时重排落盘：[ordered] 为排好序的完整列表
  /// （成功在前按耗时升序、失败在后，排序逻辑在源管理页）。
  Future<void> replaceOrder(List<DanmuSource> ordered) async {
    if (ordered.length != sources.length) return;
    sources
      ..clear()
      ..addAll(ordered);
    await _save();
  }

  /// 地址规范化：去空白；无 scheme 时补 https://；去掉尾斜杠；
  /// 用户误带 /api/v2 时剥掉（说明文案要求填到 token 为止，
  /// 剥掉比报错更省事，编辑页保存前试探会验证可用性）。
  /// 返回 null = 不是可用地址（无 host / 非 http(s)）。
  static String? normalizeRoot(String input) {
    var text = input.trim();
    if (text.isEmpty) return null;
    if (!text.contains('://')) text = 'https://$text';
    final uri = Uri.tryParse(text);
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    var path = uri.path;
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    if (path.toLowerCase().endsWith('/api/v2')) {
      path = path.substring(0, path.length - '/api/v2'.length);
      while (path.endsWith('/')) {
        path = path.substring(0, path.length - 1);
      }
    }
    final port = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme}://${uri.host}$port$path';
  }
}
