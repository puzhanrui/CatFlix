import 'dart:convert';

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

/// 首页快照 / 搜索结果缓存（H06：失败保留旧数据、重进秒显）。
class CacheStore {
  CacheStore(this._prefs);

  final CacheStorePrefs _prefs;
  static const String _homePrefix = 'cache.home.';
  static const String _searchPrefix = 'cache.search.';

  Future<void> saveHome(String key, List<Map<String, dynamic>> items) async {
    await _prefs.setString('$_homePrefix$key', jsonEncode(items));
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
}
