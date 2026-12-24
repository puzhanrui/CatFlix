import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../player/media_badge.dart';
import '../player/play_settings.dart';
import 'user_library.dart';

/// R43 对照修正：本地备份与恢复（数据与存储 → 备份与恢复）。
///
/// 对照参考视频的分类勾选/展开/导出/从文件恢复，但只备份 CatFlix
/// 真实存在的数据：资源（订阅条目）、收藏、追剧、观看历史、
/// 搜索历史、播放与显示设置。弹幕源、组件、WebDAV、网盘凭据、
/// Trakt/TMDB 密钥与令牌、下载任务直链一律不进备份（无对应功能
/// 或属凭据，绝不导出）。资源地址可能带签名参数，备份文件是明文
/// JSON，页面会明确提醒不要发给别人。
///
/// 导出文件写到应用文档目录 backups/（「文件」App 可见），恢复时
/// 列出该目录的备份 JSON 供选择；用户也可把备份文件拷进该目录。
/// 恢复只新增本机没有的内容，不删除/覆盖已有资源、收藏与设置。
///
/// R47：本地导入源不进备份——其文件在本机 localsources/ 下，
/// 备份只带条目会恢复出指向不存在文件的悬空条目。导出/读备份/
/// 恢复三处都按 localDir/local:// 合成地址排除（旧备份或手改
/// 备份混入本地条目也不会恢复）。
/// R57：远程 HTML 网页源是普通远程条目，条目 JSON 原样透传
/// 带上显式 kind='html'，恢复后仍判 HTML；本地 .html 与
/// 其它本地源同口径排除（文件不进备份，明示于此）。
class BackupItem {
  const BackupItem({
    required this.id,
    required this.label,
    required this.bytes,
    required this.value,
  });

  final String id;
  final String label;
  final int bytes;

  /// 原始 JSON 值（Map / String / num / bool）。
  final dynamic value;
}

class BackupCategory {
  const BackupCategory({
    required this.id,
    required this.title,
    required this.items,
  });

  final String id;
  final String title;
  final List<BackupItem> items;

  int get bytes => items.fold<int>(0, (sum, item) => sum + item.bytes);
}

class BackupFileInfo {
  const BackupFileInfo({
    required this.file,
    required this.name,
    required this.bytes,
    required this.modifiedAt,
  });

  final File file;
  final String name;
  final int bytes;
  final DateTime modifiedAt;
}

class BackupService {
  BackupService._();

  static const String _format = 'catflix-backup';
  static const int _version = 1;

  /// 播放与显示设置白名单（不含任何密钥/令牌/徽章包文件记录）。
  static const Map<String, String> _settingKeys = <String, String>{
    'play.kernel.v1': '默认播放内核',
    'play.auto_switch_kernel.v1': '失败自动切换内核',
    'play.auto_switch_line.v1': '失败自动换线路',
    'play.hwdec.v1': '硬件解码',
    'play.fit_mode.v1': '画面比例',
    'play.picture.brightness.v1': '画面亮度',
    'play.picture.contrast.v1': '画面对比度',
    'play.picture.saturation.v1': '画面饱和度',
    'play.skip_marks.v1': '片头/片尾标记',
    'play.gravity_rotation.v1': '重力旋转',
    // R73 续轮播放设置（浏览器 UA 与各资源亮度不进备份：
    // 前者可能含站点标识串、后者是本机观看状态）。
    'play.default_rate.v1': '默认倍速',
    'play.strip_m3u8_ads.v1': '去除 m3u8 插播广告',
    'play.button_style.v1': '播放页按钮样式',
    'play.button_layout.v1': '播放页按钮布局',
    'play.background_playback.v1': '后台播放',
    'play.gesture_sides.v1': '播放手势位置',
    'play.swipe_episode.v1': '上下滑动换集',
    'play.two_finger_swipe_episode.v1': '双指滑动换集',
    'play.osd_scale.v1': '屏显大小',
    'play.long_press_rate.v1': '长按倍速',
    'play.playback_brightness.v1': '播放亮度',
    'play.detail_episode_tap.v1': '详情页点选集',
    'play.preferred_subtitle.v1': '优先字幕',
    'play.short_preload.v1': '短剧预载',
    'play.short_preload_limit.v1': '预载时长上限',
    'play.mpv_buffer_mb.v1': 'MPV 缓冲大小',
    'play.mpv_disk_cache.v1': 'MPV 磁盘缓存',
    'badge.enabled.v1': '媒体徽章总开关',
    'badge.show_in_player.v1': '播放器显示徽章',
    'badge.follow_controls.v1': '徽章随控件显隐',
    'badge.show_on_cards.v1': '资源卡片显示徽章',
    'download.max_concurrent.v1': '同时下载数',
    'download.retry_count.v1': '下载失败重试',
    'download.rate_limit_bytes.v1': '下载限速',
    'tmdb.base_url.v1': 'TMDB 接口地址',
    'tmdb.api_proxy.v1': 'TMDB API 代理',
    'tmdb.image_proxy.v1': 'TMDB 图片代理',
    'tmdb.language.v1': 'TMDB 资料语言',
    'tmdb.region.v1': 'TMDB 资料地区',
    'tmdb.home_enabled.v1': '首页 TMDB 数据',
  };

  static int _bytesOf(dynamic value) =>
      utf8.encode(jsonEncode(value)).length;

  /// R47：本地导入源判定（与 SubscriptionEntry.isLocal 同口径，
  /// 备份层只看原始 JSON map）。
  static bool _isLocalResource(Map<String, dynamic> map) {
    final localDir = (map['localDir'] ?? '').toString();
    final address = (map['address'] ?? '').toString();
    return localDir.isNotEmpty || address.startsWith('local://');
  }

  static List<dynamic> _decodeList(String? raw) {
    if (raw == null || raw.isEmpty) return const <dynamic>[];
    try {
      final decoded = jsonDecode(raw);
      return decoded is List ? decoded : const <dynamic>[];
    } catch (_) {
      return const <dynamic>[];
    }
  }

  static Future<List<BackupCategory>> loadCategories() async {
    final prefs = await SharedPreferences.getInstance();

    List<BackupItem> libraryItems(String key) {
      final items = <BackupItem>[];
      for (final raw in _decodeList(prefs.getString(key))) {
        if (raw is! Map) continue;
        final map = raw.cast<String, dynamic>();
        final title = (map['title'] ?? '').toString();
        final itemKey = (map['key'] ?? '').toString();
        if (title.isEmpty || itemKey.isEmpty) continue;
        items.add(BackupItem(
          id: itemKey,
          label: title,
          bytes: _bytesOf(map),
          value: map,
        ));
      }
      return items;
    }

    final resources = <BackupItem>[];
    for (final raw in _decodeList(prefs.getString('subscriptions.entries'))) {
      if (raw is! Map) continue;
      final map = raw.cast<String, dynamic>();
      final address = (map['address'] ?? '').toString();
      if (address.isEmpty) continue;
      if (_isLocalResource(map)) continue;
      final name = (map['name'] ?? '').toString();
      resources.add(BackupItem(
        id: address,
        label: name.isEmpty ? '未命名资源' : name,
        bytes: _bytesOf(map),
        value: map,
      ));
    }

    final search = <BackupItem>[
      for (final word in prefs.getStringList('search_history_v1') ??
          const <String>[])
        if (word.trim().isNotEmpty)
          BackupItem(
            id: word,
            label: word,
            bytes: utf8.encode(word).length,
            value: word,
          ),
    ];

    final settings = <BackupItem>[];
    _settingKeys.forEach((key, label) {
      if (!prefs.containsKey(key)) return;
      final value = prefs.get(key);
      if (value == null) return;
      settings.add(BackupItem(
        id: key,
        label: label,
        bytes: _bytesOf(value),
        value: value,
      ));
    });

    return <BackupCategory>[
      BackupCategory(id: 'resources', title: '资源', items: resources),
      BackupCategory(
          id: 'favorites',
          title: '收藏',
          items: libraryItems('userlib.favorites.v1')),
      BackupCategory(
          id: 'following',
          title: '追剧',
          items: libraryItems('userlib.following.v1')),
      BackupCategory(
          id: 'history',
          title: '观看历史',
          items: libraryItems('userlib.history.v1')),
      BackupCategory(id: 'search', title: '搜索历史', items: search),
      BackupCategory(
          id: 'settings', title: '播放与显示设置', items: settings),
    ];
  }

  static Future<Directory> _backupDir() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/backups');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// 导出所选条目。selected 为 categoryId -> itemId 集合。
  static Future<BackupFileInfo> exportBackup(
    List<BackupCategory> categories,
    Map<String, Set<String>> selected,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final payloadCategories = <String, dynamic>{};
    for (final category in categories) {
      final picked = selected[category.id] ?? const <String>{};
      if (category.id == 'settings') {
        // 设置必须保留键名，导出为 {key: value} 对象。
        payloadCategories[category.id] = <String, dynamic>{
          for (final item in category.items)
            if (picked.contains(item.id)) item.id: item.value,
        };
      } else {
        payloadCategories[category.id] = <dynamic>[
          for (final item in category.items)
            if (picked.contains(item.id)) item.value,
        ];
      }
    }
    final payload = <String, dynamic>{
      'format': _format,
      'version': _version,
      'createdAt': DateTime.now().toIso8601String(),
      'activeResourceId': prefs.getString('subscriptions.activeId') ?? '',
      'categories': payloadCategories,
    };
    final dir = await _backupDir();
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final name = 'catflix-backup-${now.year}${two(now.month)}${two(now.day)}'
        '-${two(now.hour)}${two(now.minute)}${two(now.second)}.json';
    final file = File('${dir.path}/$name');
    await file.writeAsString(jsonEncode(payload), flush: true);
    return BackupFileInfo(
      file: file,
      name: name,
      bytes: await file.length(),
      modifiedAt: now,
    );
  }

  static Future<List<BackupFileInfo>> listBackupFiles() async {
    final dir = await _backupDir();
    final result = <BackupFileInfo>[];
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.path.split('/').last;
      if (!name.toLowerCase().endsWith('.json')) continue;
      try {
        final stat = await entity.stat();
        result.add(BackupFileInfo(
          file: entity,
          name: name,
          bytes: stat.size,
          modifiedAt: stat.modified,
        ));
      } catch (_) {}
    }
    result.sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt));
    return result;
  }

  /// 读取备份文件并转成分类（供恢复前勾选）；格式不对返回 null。
  static Future<List<BackupCategory>?> readBackupCategories(
      File file) async {
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      final map = decoded.cast<String, dynamic>();
      if (map['format'] != _format) return null;
      final rawCategories = map['categories'];
      if (rawCategories is! Map) return null;
      final categories = rawCategories.cast<String, dynamic>();

      BackupCategory category(String id, String title,
          BackupItem? Function(dynamic raw) convert) {
        final items = <BackupItem>[];
        final rawList = categories[id];
        if (rawList is List) {
          for (final raw in rawList) {
            final item = convert(raw);
            if (item != null) items.add(item);
          }
        }
        return BackupCategory(id: id, title: title, items: items);
      }

      BackupItem? resourceItem(dynamic raw) {
        if (raw is! Map) return null;
        final item = raw.cast<String, dynamic>();
        final address = (item['address'] ?? '').toString();
        if (address.isEmpty) return null;
        if (_isLocalResource(item)) return null;
        final name = (item['name'] ?? '').toString();
        return BackupItem(
          id: address,
          label: name.isEmpty ? '未命名资源' : name,
          bytes: _bytesOf(item),
          value: item,
        );
      }

      BackupItem? libraryItem(dynamic raw) {
        if (raw is! Map) return null;
        final item = raw.cast<String, dynamic>();
        final title = (item['title'] ?? '').toString();
        final key = (item['key'] ?? '').toString();
        if (title.isEmpty || key.isEmpty) return null;
        return BackupItem(
            id: key, label: title, bytes: _bytesOf(item), value: item);
      }

      return <BackupCategory>[
        category('resources', '资源', resourceItem),
        category('favorites', '收藏', libraryItem),
        category('following', '追剧', libraryItem),
        category('history', '观看历史', libraryItem),
        category('search', '搜索历史', (raw) {
          final word = raw.toString();
          if (word.trim().isEmpty) return null;
          return BackupItem(
              id: word,
              label: word,
              bytes: utf8.encode(word).length,
              value: word);
        }),
        BackupCategory(
          id: 'settings',
          title: '播放与显示设置',
          items: <BackupItem>[
            if (categories['settings'] is Map)
              for (final entry
                  in (categories['settings'] as Map).entries)
                if (_settingKeys.containsKey(entry.key.toString()))
                  BackupItem(
                    id: entry.key.toString(),
                    label: _settingKeys[entry.key.toString()]!,
                    bytes: _bytesOf(entry.value),
                    value: entry.value,
                  ),
          ],
        ),
      ];
    } catch (_) {
      return null;
    }
  }

  /// 恢复所选条目：只新增本机没有的内容，不删除/覆盖已有数据。
  /// 返回实际新增总条数；格式不对抛 FormatException。
  static Future<int> restoreBackup(
    File file,
    Map<String, Set<String>> selected,
  ) async {
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is! Map) throw const FormatException('备份文件格式不正确');
    final map = decoded.cast<String, dynamic>();
    if (map['format'] != _format) {
      throw const FormatException('不是 CatFlix 备份文件');
    }
    final rawCategories = map['categories'];
    if (rawCategories is! Map) {
      throw const FormatException('备份文件缺少分类数据');
    }
    final categories = rawCategories.cast<String, dynamic>();
    final prefs = await SharedPreferences.getInstance();
    var added = 0;

    List<dynamic> pickedList(String id) {
      final picked = selected[id] ?? const <String>{};
      final raw = categories[id];
      if (raw is! List) return const <dynamic>[];
      return raw.where((item) {
        if (id == 'resources' && item is Map) {
          return picked.contains((item['address'] ?? '').toString());
        }
        if (item is Map) return picked.contains((item['key'] ?? '').toString());
        return picked.contains(item.toString());
      }).toList();
    }

    // 资源：按地址判重；本机无当前源时才采用备份的当前源。
    final resourcePicked = pickedList('resources');
    if (resourcePicked.isNotEmpty) {
      final existing = _decodeList(prefs.getString('subscriptions.entries'))
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
      final addresses =
          existing.map((e) => (e['address'] ?? '').toString()).toSet();
      for (final raw in resourcePicked) {
        if (raw is! Map) continue;
        final item = raw.cast<String, dynamic>();
        final address = (item['address'] ?? '').toString();
        if (address.isEmpty) continue;
        if (_isLocalResource(item)) continue;
        if (addresses.contains(address)) {
          // R57：同址条目已存在但缺显式 kind（如无后缀网页
          // 先按 JSON 添加）时，用备份里的 kind 补齐，否则
          // 恢复的 HTML 源仍被误判 JSON 配置。不计新增。
          final backupKind = (item['kind'] ?? '').toString();
          if (backupKind.isNotEmpty) {
            for (final e in existing) {
              if ((e['address'] ?? '').toString() == address &&
                  (e['kind'] ?? '').toString().isEmpty) {
                e['kind'] = backupKind;
              }
            }
          }
          continue;
        }
        existing.add(item);
        addresses.add(address);
        added++;
      }
      await prefs.setString('subscriptions.entries', jsonEncode(existing));
      final currentActive = prefs.getString('subscriptions.activeId') ?? '';
      final backupActive = (map['activeResourceId'] ?? '').toString();
      if (currentActive.isEmpty && existing.isNotEmpty) {
        // R85/R135：网页音乐与 LX 音源永不成为当前源——
        // 备份 active 指向独立音乐条目时回退首个非独立
        // 音乐条目；旧备份无 music/lx 类型时行为不变。
        // 本地 LX 条目带 localDir 不进备份（上方已跳过），
        // 远程 LX 条目 kind=lx 随备份带走。
        bool isMusicItem(Map<String, dynamic> e) {
          final k = (e['kind'] ?? '').toString();
          return k == 'music' || k == 'lx';
        }
        final hasBackupActive = existing.any((e) =>
            (e['id'] ?? '').toString() == backupActive && !isMusicItem(e));
        var fallbackId = '';
        for (final e in existing) {
          if (!isMusicItem(e)) {
            fallbackId = (e['id'] ?? '').toString();
            break;
          }
        }
        await prefs.setString(
          'subscriptions.activeId',
          hasBackupActive ? backupActive : fallbackId,
        );
      }
    }

    // 收藏 / 追剧 / 历史：按条目 key 判重，合并后按更新时间排序截断。
    const libraryKeys = <String, String>{
      'favorites': 'userlib.favorites.v1',
      'following': 'userlib.following.v1',
      'history': 'userlib.history.v1',
    };
    for (final entry in libraryKeys.entries) {
      final picked = pickedList(entry.key);
      if (picked.isEmpty) continue;
      final existing = _decodeList(prefs.getString(entry.value))
          .whereType<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList();
      final keys = existing.map((e) => (e['key'] ?? '').toString()).toSet();
      for (final raw in picked) {
        if (raw is! Map) continue;
        final item = raw.cast<String, dynamic>();
        final key = (item['key'] ?? '').toString();
        if (key.isEmpty || keys.contains(key)) continue;
        existing.add(item);
        keys.add(key);
        added++;
      }
      existing.sort((a, b) => ((b['updatedAt'] as num?)?.toInt() ?? 0)
          .compareTo((a['updatedAt'] as num?)?.toInt() ?? 0));
      final cap = entry.key == 'history' ? 100 : 200;
      await prefs.setString(
        entry.value,
        jsonEncode(existing.take(cap).toList()),
      );
    }

    // 搜索历史：并集，已有顺序在前。
    final searchPicked = pickedList('search');
    if (searchPicked.isNotEmpty) {
      final existing = List<String>.of(
          prefs.getStringList('search_history_v1') ?? const <String>[]);
      for (final raw in searchPicked) {
        final word = raw.toString();
        if (word.trim().isEmpty || existing.contains(word)) continue;
        existing.add(word);
        added++;
      }
      await prefs.setStringList('search_history_v1', existing);
    }

    // 设置：只补本机缺失的键，绝不覆盖现有设置；白名单外一律忽略。
    final rawSettings = categories['settings'];
    final pickedSettings = selected['settings'] ?? const <String>{};
    if (rawSettings is Map) {
      for (final entry in rawSettings.entries) {
        final key = entry.key.toString();
        if (!_settingKeys.containsKey(key) ||
            !pickedSettings.contains(key) ||
            prefs.containsKey(key)) {
          continue;
        }
        final value = entry.value;
        if (value is bool) {
          await prefs.setBool(key, value);
        } else if (value is int) {
          await prefs.setInt(key, value);
        } else if (value is double) {
          await prefs.setDouble(key, value);
        } else if (value is String) {
          await prefs.setString(key, value);
        } else {
          continue;
        }
        added++;
      }
    }

    // 恢复直接写了 prefs，相关单例强制重读，页面立即反映新数据。
    await UserLibrary.instance.reloadFromPrefs();
    await PlaySettings.instance.load();
    await MediaBadgeSettings.instance.load();
    return added;
  }
}
