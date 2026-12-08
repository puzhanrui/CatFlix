import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// R43：媒体徽章核心（设置 → 媒体徽章）。
///
/// 对标 biecuile 的媒体徽章：4K / HDR / 杜比等规格徽章的开关、
/// 显示位置与徽章包。CatFlix 没有内置图标包，内置包是纯文字徽章；
/// 用户可按 URL 导入 JSON 徽章包（图标下载到沙盒后离线可用）。
/// 解析不到规格就不显示徽章，绝不伪造。
///
/// 本文件包含三部分：
/// - [MediaBadgeSettings]：开关 + 当前徽章包 + 导入包记录（单例，
///   ChangeNotifier，写法对齐 play_settings.dart 的 PlaySettings）。
/// - 解析器：[streamBadgeLabels]（播放流参数）与 [nameBadgeLabels]
///   （资源/集数名称）。
/// - [MediaBadgeRow]：徽章行 Widget（播放页与资源卡片共用）。

/// 内置文字徽章包的 id。
const String kBuiltinBadgePackId = 'builtin';

/// 一个导入的徽章包记录。
class MediaBadgePack {
  const MediaBadgePack({
    required this.id,
    required this.name,
    required this.url,
    required this.icons,
    required this.importedAtMs,
  });

  /// 由来源 URL 哈希生成的稳定 id（同一 URL 重导入 = 更新同一包）。
  final String id;

  /// 显示名：JSON 里的 name/title，缺省用 URL 文件名。
  final String name;

  /// 导入来源 JSON 地址（更新时重新下载它）。
  final String url;

  /// 标签 → 沙盒内相对文件名（相对 badge_packs/<id>/ 目录）。
  /// 键已归一化为徽章标签（如 '4K'、'HDR'、'杜比'），无法识别的
  /// 键原样保留（将来解析器新增标签时仍可能命中）。
  final Map<String, String> icons;

  /// 导入/更新时间（毫秒）。
  final int importedAtMs;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'url': url,
        'icons': icons,
        'importedAtMs': importedAtMs,
      };

  static MediaBadgePack? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final name = raw['name'];
    final url = raw['url'];
    final iconsRaw = raw['icons'];
    if (id is! String || url is! String || iconsRaw is! Map) return null;
    final icons = <String, String>{};
    iconsRaw.forEach((k, v) {
      if (k is String && v is String) icons[k] = v;
    });
    return MediaBadgePack(
      id: id,
      name: name is String && name.isNotEmpty ? name : url,
      url: url,
      icons: icons,
      importedAtMs: raw['importedAtMs'] is int ? raw['importedAtMs'] as int : 0,
    );
  }
}

class MediaBadgeSettings extends ChangeNotifier {
  MediaBadgeSettings._();

  static final MediaBadgeSettings instance = MediaBadgeSettings._();

  static const String _kEnabled = 'badge.enabled.v1';
  static const String _kShowInPlayer = 'badge.show_in_player.v1';
  static const String _kFollowControls = 'badge.follow_controls.v1';
  static const String _kShowOnCards = 'badge.show_on_cards.v1';
  static const String _kPackId = 'badge.pack_id.v1';
  static const String _kPacks = 'badge.packs.v1';

  /// 总开关，默认开。
  bool enabled = true;

  /// 在播放器中显示，默认开。
  bool showInPlayer = true;

  /// 随播放控件显示或隐藏，默认开（关 = 徽章一直留在画面上）。
  bool followControls = true;

  /// 在资源卡片中显示，默认开。
  bool showOnCards = true;

  /// 当前徽章包 id，默认内置文字徽章。
  String packId = kBuiltinBadgePackId;

  /// 已导入的徽章包（内置包不在此列）。
  List<MediaBadgePack> packs = const [];

  /// 应用文档目录（load 时解析，图标文件定位用）；未 load 时为空。
  String? _docsPath;

  bool get isBuiltinPack => packId == kBuiltinBadgePackId;

  MediaBadgePack? get currentPack {
    for (final pack in packs) {
      if (pack.id == packId) return pack;
    }
    return null;
  }

  /// 启动期预读（main() 调用）；读不到只留默认值，绝不抛错。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      enabled = prefs.getBool(_kEnabled) ?? true;
      showInPlayer = prefs.getBool(_kShowInPlayer) ?? true;
      followControls = prefs.getBool(_kFollowControls) ?? true;
      showOnCards = prefs.getBool(_kShowOnCards) ?? true;
      packId = prefs.getString(_kPackId) ?? kBuiltinBadgePackId;
      packs = _decodePacks(prefs.getString(_kPacks));
      // 选中的包记录已不存在（被删/数据损坏）时回退内置包，
      // 避免徽章行永远找不到图标还不自知。
      if (!isBuiltinPack && currentPack == null) {
        packId = kBuiltinBadgePackId;
      }
      try {
        _docsPath = (await getApplicationDocumentsDirectory()).path;
      } catch (_) {}
      notifyListeners();
    } catch (_) {}
  }

  List<MediaBadgePack> _decodePacks(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .map(MediaBadgePack.fromJson)
          .whereType<MediaBadgePack>()
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> _persistPacks() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _kPacks,
      jsonEncode(packs.map((p) => p.toJson()).toList()),
    );
  }

  Future<void> setEnabled(bool value) async {
    if (enabled == value) return;
    enabled = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kEnabled, value);
    notifyListeners();
  }

  Future<void> setShowInPlayer(bool value) async {
    if (showInPlayer == value) return;
    showInPlayer = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kShowInPlayer, value);
    notifyListeners();
  }

  Future<void> setFollowControls(bool value) async {
    if (followControls == value) return;
    followControls = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kFollowControls, value);
    notifyListeners();
  }

  Future<void> setShowOnCards(bool value) async {
    if (showOnCards == value) return;
    showOnCards = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kShowOnCards, value);
    notifyListeners();
  }

  Future<void> setPackId(String value) async {
    if (packId == value) return;
    packId = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPackId, value);
    notifyListeners();
  }

  /// 当前徽章包里 [label] 对应的图标文件；内置包、未导入、无此
  /// 标签图标或文件已丢失时返回 null（调用方回退文字徽章）。
  File? iconFileFor(String label) {
    final pack = currentPack;
    final docs = _docsPath;
    if (pack == null || docs == null) return null;
    final fileName = pack.icons[label];
    if (fileName == null) return null;
    final file = File('$docs/badge_packs/${pack.id}/$fileName');
    return file.existsSync() ? file : null;
  }

  /// 按 URL 导入徽章包：下载 JSON → 解析图标映射 → 图标全部下载
  /// 到沙盒 → 保存记录并选中该包。任一步失败抛 [FormatException]
  /// （message 可直接 toast），且不留半成品（临时目录整体删除、
  /// 旧包记录与文件不动）。
  ///
  /// 同一 URL 重导入视为更新：id 由 URL 哈希决定，成功后替换旧
  /// 记录与图标目录。
  Future<MediaBadgePack> importPack(String rawUrl) async {
    final url = rawUrl.trim();
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      throw const FormatException('徽章包地址无效，请输入 http/https 开头的 JSON 地址');
    }

    final http.Response jsonResponse;
    try {
      jsonResponse = await http
          .get(uri, headers: const {'Accept': 'application/json'})
          .timeout(const Duration(seconds: 20));
    } catch (_) {
      throw const FormatException('下载徽章包失败，请检查地址与网络');
    }
    if (jsonResponse.statusCode != 200) {
      throw FormatException('下载徽章包失败（HTTP ${jsonResponse.statusCode}）');
    }
    if (jsonResponse.bodyBytes.length > 2 * 1024 * 1024) {
      throw const FormatException('徽章包 JSON 过大，已放弃导入');
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(jsonResponse.bodyBytes));
    } catch (_) {
      throw const FormatException('徽章包不是有效的 JSON');
    }

    final parsed = _parseBadgePackJson(decoded);
    if (parsed.icons.isEmpty) {
      throw const FormatException('徽章包里没有可识别的图标映射');
    }
    if (parsed.icons.length > 200) {
      throw const FormatException('徽章包图标数量过多（超过 200 个），已放弃导入');
    }

    final docs = _docsPath ??= (await getApplicationDocumentsDirectory()).path;
    final id = 'pack_${_stableHash(url)}';
    final tmpDir = Directory('$docs/badge_packs/$id.tmp');
    final packDir = Directory('$docs/badge_packs/$id');
    try {
      if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
      await tmpDir.create(recursive: true);

      // 先把全部图标下载进临时目录；任何一个失败整体放弃。
      final entries = parsed.icons.entries.toList();
      final fileNames = <String, String>{};
      const batchSize = 6;
      for (var i = 0; i < entries.length; i += batchSize) {
        final batch = entries.skip(i).take(batchSize).toList();
        final results = await Future.wait(
          batch.map((e) => _downloadIcon(uri, e.key, e.value, tmpDir)),
        );
        for (var j = 0; j < batch.length; j++) {
          fileNames[batch[j].key] = results[j];
        }
      }

      // 全部成功才替换正式目录（更新时旧图标到这一刻才被换掉）。
      if (await packDir.exists()) await packDir.delete(recursive: true);
      await tmpDir.rename(packDir.path);

      final pack = MediaBadgePack(
        id: id,
        name: parsed.name ?? _nameFromUrl(uri),
        url: url,
        icons: fileNames,
        importedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      packs = [
        for (final p in packs)
          if (p.id != id) p,
        pack,
      ];
      await _persistPacks();
      packId = id;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kPackId, id);
      notifyListeners();
      return pack;
    } on FormatException {
      await _deleteQuietly(tmpDir);
      rethrow;
    } catch (_) {
      await _deleteQuietly(tmpDir);
      throw const FormatException('导入徽章包失败，未保存任何内容');
    }
  }

  /// 更新已导入的包（重新按原 URL 下载）；失败抛 [FormatException]，
  /// 旧包保持可用。
  Future<MediaBadgePack> updatePack(MediaBadgePack pack) =>
      importPack(pack.url);

  /// 删除导入包（文件 + 记录）；正选中时回退内置包。
  Future<void> deletePack(MediaBadgePack pack) async {
    packs = [
      for (final p in packs)
        if (p.id != pack.id) p,
    ];
    await _persistPacks();
    final docs = _docsPath;
    if (docs != null) {
      await _deleteQuietly(Directory('$docs/badge_packs/${pack.id}'));
    }
    if (packId == pack.id) {
      packId = kBuiltinBadgePackId;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_kPackId, packId);
    }
    notifyListeners();
  }

  Future<String> _downloadIcon(
    Uri baseUri,
    String label,
    String rawIconUrl,
    Directory dir,
  ) async {
    final iconUri = baseUri.resolve(rawIconUrl.trim());
    if (iconUri.scheme != 'http' && iconUri.scheme != 'https') {
      throw FormatException('图标地址无效（$label）');
    }
    final ext = _iconExtension(iconUri.path);
    if (ext == null) {
      // Image.file 渲染不了 SVG 等格式；明确报错而不是存下坏图标。
      throw FormatException('图标格式不支持（$label），仅支持 png/jpg/webp/gif');
    }
    final http.Response response;
    try {
      response = await http.get(iconUri).timeout(const Duration(seconds: 15));
    } catch (_) {
      throw FormatException('下载图标失败（$label），已放弃导入');
    }
    if (response.statusCode != 200 || response.bodyBytes.isEmpty) {
      throw FormatException('下载图标失败（$label，HTTP ${response.statusCode}）');
    }
    if (response.bodyBytes.length > 2 * 1024 * 1024) {
      throw FormatException('图标文件过大（$label），已放弃导入');
    }
    // 文件名安全化：只用标签哈希 + 扩展名，标签本身不进路径。
    final fileName = '${_stableHash(label)}.$ext';
    await File('${dir.path}/$fileName').writeAsBytes(response.bodyBytes);
    return fileName;
  }

  Future<void> _deleteQuietly(Directory dir) async {
    try {
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
  }
}

/// djb2 哈希（十六进制），只用于生成稳定 id / 安全文件名，非加密用途。
String _stableHash(String input) {
  var hash = 5381;
  for (final unit in input.codeUnits) {
    hash = ((hash << 5) + hash + unit) & 0x7fffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}

String _nameFromUrl(Uri uri) {
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  return segments.isEmpty ? uri.host : segments.last;
}

/// 图标扩展名白名单（Image.file 可渲染的位图格式）；其余返回 null。
String? _iconExtension(String path) {
  final lower = path.toLowerCase();
  for (final ext in const ['png', 'jpg', 'jpeg', 'webp', 'gif']) {
    if (lower.endsWith('.$ext')) return ext == 'jpeg' ? 'jpg' : ext;
  }
  return null;
}

/// 徽章包 JSON 的解析结果：可选包名 + 标签（已归一化）→ 图标地址。
class _ParsedBadgePack {
  const _ParsedBadgePack(this.name, this.icons);

  final String? name;
  final Map<String, String> icons;
}

/// 兼容常见徽章包 JSON 形状（格式未知，逐形尝试）：
/// - `{标签: 图标URL, ...}`
/// - `{name/title: 包名, badges|icons|items|data: {标签: URL} 或 [条目]}`
/// - `[{name|label|key|id|title: 标签, url|icon|src|image: URL}, ...]`
/// - 映射的值也可以是对象：`{标签: {url|icon|src|image: URL}}`
/// 相对图标地址不在此处解析，由调用方按 JSON 地址 resolve。
_ParsedBadgePack _parseBadgePackJson(Object? decoded) {
  String? name;
  final icons = <String, String>{};

  void addIcon(Object? rawLabel, Object? rawUrl) {
    if (rawLabel is! String || rawUrl is! String) return;
    final label = _canonicalBadgeLabel(rawLabel);
    final url = rawUrl.trim();
    if (label.isEmpty || url.isEmpty) return;
    icons[label] = url;
  }

  void parseMap(Map<dynamic, dynamic> map) {
    map.forEach((key, value) {
      if (value is String) {
        addIcon(key, value);
      } else if (value is Map) {
        addIcon(key, value['url'] ?? value['icon'] ?? value['src'] ?? value['image']);
      }
    });
  }

  void parseList(List<dynamic> list) {
    for (final item in list) {
      if (item is Map) {
        addIcon(
          item['name'] ?? item['label'] ?? item['key'] ?? item['id'] ?? item['title'],
          item['url'] ?? item['icon'] ?? item['src'] ?? item['image'],
        );
      }
    }
  }

  if (decoded is List) {
    parseList(decoded);
  } else if (decoded is Map) {
    final rawName = decoded['name'] ?? decoded['title'];
    if (rawName is String && rawName.trim().isNotEmpty) {
      name = rawName.trim();
    }
    var handledNested = false;
    for (final key in const ['badges', 'icons', 'items', 'data']) {
      final nested = decoded[key];
      if (nested is Map) {
        parseMap(nested);
        handledNested = true;
      } else if (nested is List) {
        parseList(nested);
        handledNested = true;
      }
    }
    if (!handledNested) parseMap(decoded);
  }
  return _ParsedBadgePack(name, icons);
}

/// 把徽章包里的键归一化为解析器产出的标签（如 '4k'→'4K'、
/// 'dolby-vision'→'杜比视界'、'web_dl'→'WEB-DL'）；无法识别的键
/// 原样（trim 后）保留。
String _canonicalBadgeLabel(String raw) {
  final key = raw.trim();
  final norm = key.toLowerCase().replaceAll(RegExp(r'[\s_\-]+'), '');
  const aliases = <String, String>{
    '4k': '4K',
    '2160p': '4K',
    'uhd': '4K',
    '2k': '2K',
    '1440p': '2K',
    '1080p': '1080',
    '1080': '1080',
    '720p': '720',
    '720': '720',
    'hdr': 'HDR',
    'hdr10': 'HDR',
    'hdr10+': 'HDR10+',
    'hdr10plus': 'HDR10+',
    'sdr': 'SDR',
    'dolbyvision': '杜比视界',
    'dovi': '杜比视界',
    '杜比视界': '杜比视界',
    'atmos': '杜比全景声',
    'dolbyatmos': '杜比全景声',
    '杜比全景声': '杜比全景声',
    'dolby': '杜比',
    '杜比': '杜比',
    'dts': 'DTS',
    'aac': 'AAC',
    'flac': 'FLAC',
    'mp3': 'MP3',
    'opus': 'OPUS',
    'h265': 'H265',
    'hevc': 'H265',
    'h264': 'H264',
    'avc': 'H264',
    'av1': 'AV1',
    'webdl': 'WEB-DL',
    'webrip': 'WEBRip',
    'bluray': 'BluRay',
    '蓝光': 'BluRay',
    'remux': 'REMUX',
  };
  return aliases[norm] ?? key;
}

/// 从播放流参数生成徽章标签，顺序：分辨率 → HDR/SDR → 音频 → 视频编码。
///
/// 分辨率档位（宽或高任一达标）：≥3800/≥2100 → 4K，≥2500/≥1400 → 2K，
/// ≥1900/≥1000 → 1080，≥1200/≥680 → 720，更小不显示。
/// [isHdr] 为 null 时不显示 HDR/SDR（不知道就不猜）。
/// 音频/视频编码只认已知编码，未知不显示。
List<String> streamBadgeLabels({
  int? width,
  int? height,
  String? videoCodec,
  String? audioCodec,
  bool? isHdr,
}) {
  final labels = <String>[];
  final w = width ?? 0;
  final h = height ?? 0;
  if (w >= 3800 || h >= 2100) {
    labels.add('4K');
  } else if (w >= 2500 || h >= 1400) {
    labels.add('2K');
  } else if (w >= 1900 || h >= 1000) {
    labels.add('1080');
  } else if (w >= 1200 || h >= 680) {
    labels.add('720');
  }

  if (isHdr != null) labels.add(isHdr ? 'HDR' : 'SDR');

  final audio = _audioBadgeLabel(audioCodec);
  if (audio != null) labels.add(audio);

  final video = _videoBadgeLabel(videoCodec);
  if (video != null) labels.add(video);

  return labels;
}

String? _audioBadgeLabel(String? codec) {
  if (codec == null) return null;
  final c = codec.toLowerCase();
  if (c.contains('eac3') ||
      c.contains('ec-3') ||
      c.contains('ac3') ||
      c.contains('ac-3') ||
      c.contains('truehd') ||
      c.contains('dolby')) {
    return '杜比';
  }
  if (c.contains('dts')) return 'DTS';
  if (c.contains('aac')) return 'AAC';
  if (c.contains('flac')) return 'FLAC';
  if (c.contains('mp3')) return 'MP3';
  if (c.contains('opus')) return 'OPUS';
  return null;
}

String? _videoBadgeLabel(String? codec) {
  if (codec == null) return null;
  final c = codec.toLowerCase();
  if (c.contains('hevc') ||
      c.contains('h265') ||
      c.contains('hev1') ||
      c.contains('hvc1')) {
    return 'H265';
  }
  if (c.contains('h264') || c.contains('avc')) return 'H264';
  if (c.contains('av1') || c.contains('av01')) return 'AV1';
  return null;
}

/// 从资源/集数名称解析徽章标签，顺序：分辨率 → HDR/杜比视界 →
/// 杜比全景声/杜比 → DTS → AAC → 来源（WEB-DL/WEBRip/BluRay/REMUX）
/// → 大小 → 码率。解析不到返回空列表。
///
/// 防误报规则（大小写不敏感）：
/// - 分辨率必须带 P/I 后缀（1080P/720P/2160P/1440P）或明确的
///   4K/2K/UHD 词，裸数字（如文件名里的 1080、年份）不算。
/// - 英文词（HDR、DTS、AAC、REMUX 等）要求词边界，前后不能是
///   字母/数字（点、空格、下划线、连字符、括号等分隔符都可以）。
/// - 大小要求数字 + GB/MB/TB 单位，码率要求数字 + Mbps/Kbps 单位。
List<String> nameBadgeLabels(String name) {
  if (name.trim().isEmpty) return const [];
  final labels = <String>[];

  bool has(RegExp pattern) => pattern.hasMatch(name);

  // 分辨率（只取最高一档）。
  if (has(RegExp(r'(?<![0-9a-zA-Z])(?:4k|2160p|uhd)(?![0-9a-zA-Z])',
      caseSensitive: false))) {
    labels.add('4K');
  } else if (has(RegExp(r'(?<![0-9a-zA-Z])(?:2k|1440p)(?![0-9a-zA-Z])',
      caseSensitive: false))) {
    labels.add('2K');
  } else if (has(RegExp(r'(?<![0-9])1080[pi](?![0-9a-zA-Z])',
      caseSensitive: false))) {
    labels.add('1080');
  } else if (has(RegExp(r'(?<![0-9])720[pi](?![0-9a-zA-Z])',
      caseSensitive: false))) {
    labels.add('720');
  }

  // HDR / 杜比视界。
  final isDolbyVision = name.contains('杜比视界') ||
      has(RegExp(r'dolby[\s._-]*vision', caseSensitive: false)) ||
      has(RegExp(r'(?<![0-9a-zA-Z])dovi(?![0-9a-zA-Z])',
          caseSensitive: false));
  if (isDolbyVision) labels.add('杜比视界');
  if (has(RegExp(r'(?<![0-9a-zA-Z])hdr10\+', caseSensitive: false))) {
    labels.add('HDR10+');
  } else if (has(RegExp(r'(?<![0-9a-zA-Z])hdr(?:10)?(?![0-9a-zA-Z+])',
      caseSensitive: false))) {
    labels.add('HDR');
  }

  // 杜比全景声 / 杜比（全景声、视界已覆盖时不再叠加笼统的「杜比」）。
  final isAtmos = name.contains('杜比全景声') ||
      has(RegExp(r'(?<![0-9a-zA-Z])atmos(?![0-9a-zA-Z])',
          caseSensitive: false));
  if (isAtmos) {
    labels.add('杜比全景声');
  } else if (!isDolbyVision &&
      (name.contains('杜比') ||
          has(RegExp(r'(?<![0-9a-zA-Z])(?:eac3|ac3)(?![0-9a-zA-Z])',
              caseSensitive: false)))) {
    labels.add('杜比');
  }

  if (has(RegExp(r'(?<![0-9a-zA-Z])dts(?![0-9a-zA-Z])',
      caseSensitive: false))) {
    labels.add('DTS');
  }
  if (has(RegExp(r'(?<![0-9a-zA-Z])aac(?![0-9a-zA-Z])',
      caseSensitive: false))) {
    labels.add('AAC');
  }

  // 来源（只取一种，按明确程度排序）。
  if (has(RegExp(r'(?<![0-9a-zA-Z])remux(?![0-9a-zA-Z])',
      caseSensitive: false))) {
    labels.add('REMUX');
  } else if (has(RegExp(r'web[\s._-]*dl(?![0-9a-zA-Z])',
      caseSensitive: false))) {
    labels.add('WEB-DL');
  } else if (has(RegExp(r'web[\s._-]*rip(?![0-9a-zA-Z])',
      caseSensitive: false))) {
    labels.add('WEBRip');
  } else if (name.contains('蓝光') ||
      has(RegExp(r'blu[\s._-]*ray(?![0-9a-zA-Z])', caseSensitive: false))) {
    labels.add('BluRay');
  }

  // 大小（如 28.00GB / 71.2 MB），数字原样保留，单位大写、补空格。
  final sizeMatch = RegExp(r'(?<![0-9])(\d+(?:\.\d+)?)\s*(tb|gb|mb)(?![0-9a-zA-Z])',
          caseSensitive: false)
      .firstMatch(name);
  if (sizeMatch != null) {
    labels.add('${sizeMatch.group(1)} ${sizeMatch.group(2)!.toUpperCase()}');
  }

  // 码率（如 25.0 Mbps / 800Kbps）。
  final bitrateMatch =
      RegExp(r'(?<![0-9])(\d+(?:\.\d+)?)\s*(mbps|kbps)(?![0-9a-zA-Z])',
              caseSensitive: false)
          .firstMatch(name);
  if (bitrateMatch != null) {
    final unit = bitrateMatch.group(2)!.toLowerCase() == 'mbps'
        ? 'Mbps'
        : 'Kbps';
    labels.add('${bitrateMatch.group(1)} $unit');
  }

  return labels;
}

/// 徽章行：横排文字徽章（深色半透明底、细描边、白字、小圆角），
/// [compact] 时更小（资源卡片用）。当前徽章包是导入包且标签有
/// 图标文件时显示图标图，加载失败回退文字徽章。
/// [labels] 为空返回 [SizedBox.shrink]。
class MediaBadgeRow extends StatelessWidget {
  const MediaBadgeRow({
    super.key,
    required this.labels,
    this.compact = false,
  });

  final List<String> labels;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    if (labels.isEmpty) return const SizedBox.shrink();
    // 监听设置变化：切换徽章包后已挂载的徽章行立即换图标/回文字。
    return ListenableBuilder(
      listenable: MediaBadgeSettings.instance,
      builder: (context, _) => Wrap(
        spacing: compact ? 4 : 6,
        runSpacing: 4,
        children: [for (final label in labels) _badge(label)],
      ),
    );
  }

  Widget _badge(String label) {
    final iconFile = MediaBadgeSettings.instance.iconFileFor(label);
    if (iconFile != null) {
      return Image.file(
        iconFile,
        height: compact ? 14 : 18,
        fit: BoxFit.contain,
        errorBuilder: (_, __, ___) => _textBadge(label),
      );
    }
    return _textBadge(label);
  }

  Widget _textBadge(String label) {
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 5 : 7,
        vertical: compact ? 1.5 : 2.5,
      ),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(compact ? 4 : 5),
        border: Border.all(color: Colors.white.withValues(alpha: 0.35)),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: Colors.white,
          fontSize: compact ? 10 : 11.5,
          fontWeight: FontWeight.w600,
          height: 1.2,
        ),
      ),
    );
  }
}
