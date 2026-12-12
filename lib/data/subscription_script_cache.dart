import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

/// md5 命名脚本缓存（Y02/Y03）：按脚本实际 md5 命名 {md5}.js，同一脚本只存一份，
/// 仅校验通过才写，120MB 上限按时间淘汰。
///
/// 注意：本缓存只存「用户订阅下发的源字节」，绝不内置猫源（红线 R1）；
/// 也不修改源 index.js 内容（红线 R2），只做字节级落盘/读取。
class SubscriptionScriptCache {
  SubscriptionScriptCache({this.maxBytes = 120 * 1024 * 1024});

  final int maxBytes;
  static const String _dirName = 'scriptcache';
  static const String _indexName = 'index.json';

  String? _cacheDir;
  Map<String, dynamic> _index = <String, dynamic>{};

  /// 索引：{md5: {"address":..., "ts": iso8601, "size": int}}
  Future<String> _ensureDir() async {
    if (_cacheDir != null) return _cacheDir!;
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/$_dirName');
    if (!await dir.exists()) await dir.create(recursive: true);
    _cacheDir = dir.path;
    await _loadIndex();
    return _cacheDir!;
  }

  Future<void> _loadIndex() async {
    final file = File('$_cacheDir/$_indexName');
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map<String, dynamic>) _index = decoded;
      } catch (_) {
        _index = <String, dynamic>{};
      }
    }
  }

  Future<void> _saveIndex() async {
    final file = File('$_cacheDir/$_indexName');
    await file.writeAsString(jsonEncode(_index));
  }

  /// 计算字节 md5（hex，恒为小写）。
  static String md5Hex(Uint8List bytes) => md5.convert(bytes).toString();

  /// R28：从 .md5 文件正文提取期望 md5 并归一化为小写。
  ///
  /// .md5 文件常见形态：纯 32 位 hex（大小写不定）、`hex  filename` 的
  /// md5sum 格式、带 BOM/空白/换行。旧版在调用方提取后原样与小写 actual
  /// 做大小写敏感比较，服务端只要给大写 hex 就必然 mismatch——这是
  /// 「切换 md5 猫源都不成功」的头号成因。此处统一 trim + lowercase。
  static String? extractMd5(String text) {
    final m = RegExp(r'[0-9a-fA-F]{32}').firstMatch(text);
    return m?.group(0)?.trim().toLowerCase();
  }

  /// R28：期望值归一化（去空白 + 小写），与 [md5Hex] 的小写输出对齐。
  static String? normalizeMd5(String? value) {
    final v = value?.trim().toLowerCase();
    return (v == null || v.isEmpty) ? null : v;
  }

  /// 校验通过后落盘：写入 {md5}.js；同一 md5 只存一份。
  ///
  /// R36：UZN 写源规范里一个源由 `index.js` + 可选 `index.config.js`
  /// 组成，cat_host.js 会把 config 内容作为 start(config) 入参。部分源
  /// （如 smdl）的 start() 直接读 config.pans.list，缺 config 时崩溃为
  /// `/load 500 Cannot read properties of undefined (reading 'list')`。
  /// 故下载 index.js 时尽力一并下载 index.config.js，伴存为 {md5}.config.js；
  /// 无 config 的源（如豆儿）不受影响，冷启动用同一 md5 读出即可。
  Future<String> store({
    required Uint8List data,
    required String address,
    String? expectedMd5,
    Uint8List? configBytes,
    // R79：调用方已自证的 md5（缓存命中路径 readVerified
    // 刚验过）。给出时不再对数 MB 字节重算一遍 md5——
    // 旧链路同一次换源要算三遍（readVerified、swapper
    // 取 cachedMd5、store 再算），纯属重复 CPU。
    String? knownMd5,
  }) async {
    final dir = await _ensureDir();
    final actual = normalizeMd5(knownMd5) ?? md5Hex(data);
    final expected = normalizeMd5(expectedMd5);
    if (expected != null && expected != actual) {
      throw ArgumentError('md5 mismatch: expected $expected, actual $actual');
    }
    final file = File('$dir/$actual.js');
    final wroteNew = !await file.exists();
    if (wroteNew) await file.writeAsBytes(data, flush: true);
    // 伴存 config（坏 config 不影响主 js：单独 try，失败只不写伴文件）。
    if (configBytes != null && configBytes.isNotEmpty) {
      try {
        final cfgFile = File('$dir/$actual.config.js');
        if (!await cfgFile.exists()) {
          await cfgFile.writeAsBytes(configBytes, flush: true);
        }
      } catch (_) {}
    }
    _index[actual] = <String, dynamic>{
      'address': address,
      'ts': DateTime.now().toUtc().toIso8601String(),
      'size': data.length,
    };
    await _saveIndex();
    // R79：无新文件写入时总量不变，跳过淘汰扫描（旧版
    // 每次 store 都对全部缓存文件逐个 stat 求总和，缓存
    // 命中换源白付一段串行 IO）。
    if (wroteNew) await _evictIfNeeded();
    return file.path;
  }

  /// R36：读出与 {md5}.js 伴存的 index.config.js 字节；无伴存返回 null。
  /// 不校验 config 自身 md5（主 js 已自证，config 只作 start 入参）。
  Future<Uint8List?> readConfig(String md5) async {
    final dir = await _ensureDir();
    final key = normalizeMd5(md5) ?? md5;
    final file = File('$dir/$key.config.js');
    if (!await file.exists()) return null;
    try {
      return await file.readAsBytes();
    } catch (_) {
      return null;
    }
  }

  /// 按地址查已知 md5（.md5 下载失败时兜底，见 v63 SubscriptionManager）。
  String? knownMd5ForAddress(String address) {
    for (final entry in _index.entries) {
      final v = entry.value;
      if (v is Map && v['address'] == address) return entry.key;
    }
    return null;
  }

  /// 读取并自证：文件实际 md5 必须等于 key，否则视为坏数据返回 null（不破坏当前源）。
  Future<Uint8List?> readVerified(String md5) async {
    final dir = await _ensureDir();
    // R28：key 同样归一化，避免外部传入大写 md5 时文件名对不上误判坏数据。
    final key = normalizeMd5(md5) ?? md5;
    final file = File('$dir/$key.js');
    if (!await file.exists()) return null;
    final data = await file.readAsBytes();
    if (md5Hex(data) != key) return null;
    return data;
  }

  /// 按订阅地址读取最近一次缓存且自证通过的源字节（冷启动恢复 active 源用）。
  ///
  /// key 规则与 store 完全一致：索引以 md5 为 key、value.address 记录订阅地址，
  /// 字节落在 {md5}.js。同一地址曾缓存多份时按 ts 由新到旧尝试，返回第一份
  /// md5 自证通过的字节；无缓存或全部坏数据返回 null（调用方不得联网下载）。
  Future<Uint8List?> read(String address) async =>
      (await readEntry(address))?.bytes;

  /// R79：同 [read]，但连同自证通过的 md5 一并返回——
  /// 换源缓存短路要拿它与远程 .md5 比对、再传给 store
  /// 免重算，旧版调用方只能对数 MB 字节再算一遍 md5。
  Future<({Uint8List bytes, String md5})?> readEntry(String address) async {
    await _ensureDir();
    final candidates = _index.entries.where((entry) {
      final value = entry.value;
      return value is Map && value['address'] == address;
    }).toList()
      ..sort((a, b) {
        final ta = DateTime.tryParse((a.value as Map)['ts']?.toString() ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0);
        final tb = DateTime.tryParse((b.value as Map)['ts']?.toString() ?? '') ??
            DateTime.fromMillisecondsSinceEpoch(0);
        return tb.compareTo(ta);
      });
    for (final candidate in candidates) {
      final bytes = await readVerified(candidate.key);
      if (bytes != null) {
        return (bytes: bytes, md5: normalizeMd5(candidate.key) ?? candidate.key);
      }
    }
    return null;
  }

  /// 总字节数（Y03 显示）。
  Future<int> totalSizeBytes() async {
    final dir = await _ensureDir();
    var total = 0;
    for (final entry in _index.entries) {
      final file = File('$dir/${entry.key}.js');
      if (await file.exists()) total += await file.length();
    }
    return total;
  }

  /// R38 追加：缓存条目清单（设置页「数据与存储」展示用）。
  ///
  /// 直接取自 index.json（不读脚本字节）：每项含 md5 / address /
  /// size / ts，按缓存时间由新到旧。同一地址换过多个版本时会有多项，
  /// 条目数即 index.json 的项数。调用方展示时只取 address 的 host，
  /// 绝不展示完整地址（地址里可能带签名参数）。
  Future<List<Map<String, dynamic>>> entries() async {
    await _ensureDir();
    final out = <Map<String, dynamic>>[];
    for (final e in _index.entries) {
      final v = e.value;
      if (v is! Map) continue;
      out.add(<String, dynamic>{
        'md5': e.key,
        'address': v['address']?.toString() ?? '',
        'size': v['size'] is int ? v['size'] as int : 0,
        'ts': v['ts']?.toString() ?? '',
      });
    }
    out.sort((a, b) => (b['ts'] as String).compareTo(a['ts'] as String));
    return out;
  }

  String formattedSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  /// 120MB 上限按时间淘汰最旧的 {md5}.js 与索引项；不碰主 index.js/当前源/订阅列表。
  Future<void> _evictIfNeeded() async {
    final dir = await _ensureDir();
    var total = await totalSizeBytes();
    if (total <= maxBytes) return;
    final sorted = _index.entries.toList()
      ..sort((a, b) {
        final ta = DateTime.tryParse((a.value as Map)['ts'] ?? '') ?? DateTime.fromMillisecondsSinceEpoch(0);
        final tb = DateTime.tryParse((b.value as Map)['ts'] ?? '') ?? DateTime.fromMillisecondsSinceEpoch(0);
        return ta.compareTo(tb);
      });
    for (final entry in sorted) {
      if (total <= maxBytes) break;
      final file = File('$dir/${entry.key}.js');
      if (await file.exists()) {
        total -= await file.length();
        await file.delete();
      }
      // R36：同步清理伴存的 config。
      final cfgFile = File('$dir/${entry.key}.config.js');
      if (await cfgFile.exists()) await cfgFile.delete();
      _index.remove(entry.key);
    }
    await _saveIndex();
  }

  /// 一键清除：只删缓存 .js 与索引（Y03）。
  Future<void> clearCache() async {
    final dir = await _ensureDir();
    for (final key in _index.keys.toList()) {
      final file = File('$dir/$key.js');
      if (await file.exists()) await file.delete();
      // R36：同步清理伴存的 config。
      final cfgFile = File('$dir/$key.config.js');
      if (await cfgFile.exists()) await cfgFile.delete();
    }
    _index = <String, dynamic>{};
    await _saveIndex();
  }
}
