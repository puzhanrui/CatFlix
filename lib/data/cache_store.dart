import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../core/logging/app_logger.dart';

/// 缓存持久化抽象：便于注入 SharedPreferences 适配器或内存实现（测试/首屏占位）。
abstract class CacheStorePrefs {
  String? getString(String key);
  Future<bool> setString(String key, String value);
  Future<bool> remove(String key);
  Set<String> getKeys();
}

/// 内存实现（首屏占位 / 单测 / H05 首屏零依赖）。
class MemoryPrefs implements CacheStorePrefs {
  final Map<String, String> _data = <String, String>{};

  @override
  String? getString(String key) => _data[key];

  @override
  Future<bool> setString(String key, String value) async {
    _data[key] = value;
    return true;
  }

  @override
  Future<bool> remove(String key) async => _data.remove(key) != null;

  @override
  Set<String> getKeys() => _data.keys.toSet();
}

/// R41：磁盘版 CacheStorePrefs——SharedPreferences 直通（已是依赖，
/// 无新依赖）。main() 在启动期构造一次，经 App 注入 HomePage；
/// 接口与 MemoryPrefs 完全对齐，CacheStore / HomeModel 零改动。
/// iOS 上 SharedPreferences 落 NSUserDefaults（plist）；首页快照
/// 总量见 saveHome 的 256KB 单项守卫，key 总量上限 48（2 源 ×
/// 3 分类 × 4 栏 ×（数据 + .ts）），无需淘汰循环。
class SharedPreferencesPrefs implements CacheStorePrefs {
  SharedPreferencesPrefs(this._prefs);

  final SharedPreferences _prefs;

  @override
  String? getString(String key) => _prefs.getString(key);

  @override
  Future<bool> setString(String key, String value) =>
      _prefs.setString(key, value);

  @override
  Future<bool> remove(String key) => _prefs.remove(key);

  @override
  Set<String> getKeys() => _prefs.getKeys();
}

/// 首页快照 / 搜索结果缓存（H06：失败保留旧数据、重进秒显）。
class CacheStore {
  CacheStore(this._prefs);

  final CacheStorePrefs _prefs;
  static const String _homePrefix = 'cache.home.';
  static const String _searchPrefix = 'cache.search.';

  /// 首页快照 key 前缀（公开给设置页统计/清除用）。
  static String get homePrefix => _homePrefix;

  Future<void> saveHome(String key, List<Map<String, dynamic>> items) async {
    final json = jsonEncode(items);
    // R41：单项 256KB 守卫——SharedPreferences 落 NSUserDefaults（plist），
    // 单值过大拖慢启动读写；超限跳过写入并记日志，首页仍走网络刷新。
    if (utf8.encode(json).length > 256 * 1024) {
      AppLogger.instance.warn(
        '首页快照过大，跳过磁盘写入：$key ${utf8.encode(json).length} 字节',
        screen: '首页',
        operation: 'cache',
      );
      return;
    }
    await _prefs.setString('$_homePrefix$key', json);
    await _prefs.setString('${_homePrefix}${key}.ts', DateTime.now().toIso8601String());
  }

  List<Map<String, dynamic>> loadHome(String key) {
    final raw = _prefs.getString('$_homePrefix$key');
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.whereType<Map<String, dynamic>>().toList();
      }
    } catch (_) {}
    return const [];
  }

  DateTime? homeTimestamp(String key) {
    final raw = _prefs.getString('${_homePrefix}${key}.ts');
    if (raw == null) return null;
    return DateTime.tryParse(raw);
  }

  Future<void> saveSearch(String keyword, List<Map<String, dynamic>> items) async {
    await _prefs.setString('$_searchPrefix${keyword.trim()}', jsonEncode(items));
  }

  List<Map<String, dynamic>> loadSearch(String keyword) {
    final raw = _prefs.getString('$_searchPrefix${keyword.trim()}');
    if (raw == null) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) return decoded.whereType<Map<String, dynamic>>().toList();
    } catch (_) {}
    return const [];
  }

  Future<void> clearSearchCache() async {
    final keys = _prefs.getKeys().where((k) => k.startsWith(_searchPrefix)).toList();
    for (final k in keys) {
      await _prefs.remove(k);
    }
  }

  /// R41：清除全部首页快照（douban + tmdb 两种 source 的栏目数据与 .ts
  /// 时间戳），供「数据与存储」页调用。
  Future<void> clearHomeCache() async {
    final keys = _prefs.getKeys().where((k) => k.startsWith(_homePrefix)).toList();
    for (final k in keys) {
      await _prefs.remove(k);
    }
  }

  /// R41：只清除 TMDB 首页快照（key 前缀 cache.home.tmdb.），供 TMDB
  /// 设置页「清除 TMDB 首页快照」调用；豆瓣快照不受影响。
  Future<void> clearTmdbHomeCache() async {
    final keys =
        _prefs.getKeys().where((k) => k.startsWith('${_homePrefix}tmdb.')).toList();
    for (final k in keys) {
      await _prefs.remove(k);
    }
  }

  /// R41：统计某前缀下全部值的 UTF-8 字节数（供缓存行显示真实大小）。
  int bytesOfPrefix(String prefix) {
    var total = 0;
    for (final key in _prefs.getKeys()) {
      if (key.startsWith(prefix)) {
        total += utf8.encode(_prefs.getString(key) ?? '').length;
      }
    }
    return total;
  }

  /// R41：统计某前缀下的 key 数（供缓存行显示条数）。
  int countOfPrefix(String prefix) =>
      _prefs.getKeys().where((k) => k.startsWith(prefix)).length;
}
