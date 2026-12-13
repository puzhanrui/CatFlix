import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/logging/app_logger.dart';
import '../../core/models/site.dart';
import '../../data/subscription_manager.dart';
import 'music_keepalive.dart';

/// R85：网页音乐独立资源。
///
/// 背景（用户原话）：「能不能再资源页也专门做一个适配豆儿
/// 外部源的功能，可以自己切换，和猫源一样，再媒体页点击
/// 也能切换，这样音乐就独立出来了」。此前 Apple Music 只是
/// 猫源里的 type=7 网页站，换猫源即停播（R81 的切源销毁）。
///
/// 设计：网页音乐是独立订阅类型 [SubscriptionKind.music]，
/// 与猫源同列在资源页，但永不成为当前源、不参与换源链：
/// 点卡/点平台表行 = 打开保活音乐页（MusicKeepAlive），
/// 换猫源不碰它。来源两条：
/// - 手动添加（资源页添加 sheet「网页音乐」行，名称+网址）；
/// - 自动登记：猫源站点里 type=7 且 homeUrl 为外部 https
///   的网页站（如豆儿 Apple Music、彩豆 Audio Book），按
///   URL 去重登记为独立资源，站名原名。本地 127.0.0.1 /
///   相对 homeUrl 不登记——它依赖当前源服务动态端口，
///   换源即失效，仍走平台表原入口打开（且 R85 起换源
///   也不再销毁保活页，正在播的歌能放完，刷新才可能失效）。
class MusicResources {
  MusicResources._();

  /// 登记/增删后递增：资源页与平台表监听它刷新条目清单
  /// （各页 SubscriptionManager 是独立实例，靠持久化 +
  /// 本通知同步，不共享内存表）。
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static bool _registering = false;

  /// 外部 https 网页地址判定（自动登记口径）：https + host
  /// 非空且非本机。http 外部站不自动登记（明文页多为源
  /// 服务形态），手动添加不受此限。
  static bool isExternalHttps(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
      return false;
    }
    final host = uri.host.toLowerCase();
    return host != '127.0.0.1' && host != 'localhost' && host != '::1';
  }

  /// URL 判重键：去首尾空白与尾随斜杠（与添加表单同口径）。
  static String urlKey(String url) {
    var a = url.trim();
    while (a.length > 1 && a.endsWith('/')) {
      a = a.substring(0, a.length - 1);
    }
    return a;
  }

  /// 该条目是否正是当前保活会话（按 URL 判，平台表源内站
  /// 入口与独立资源入口打开的是同一页，标识须一致）。
  static bool isPlayingEntry(SubscriptionEntry entry) {
    final keepAlive = MusicKeepAlive.instance;
    return keepAlive.hasSession &&
        urlKey(keepAlive.url) == urlKey(entry.address);
  }

  /// 打开独立音乐资源（保活页全屏呈现；同页复用不重载，
  /// 另一个音乐页则停旧开新，见 MusicKeepAlive.open）。
  /// sourceId 传空：独立资源不绑猫源，换源判定不参与。
  static void openEntry(SubscriptionEntry entry) {
    MusicKeepAlive.instance.open(
      title: entry.name.isEmpty ? '网页音乐' : entry.name,
      url: entry.address,
      siteKey: 'music:${entry.id}',
      sourceId: '',
    );
  }

  /// 读全部已登记的网页音乐资源（持久化真相源）。
  static Future<List<SubscriptionEntry>> loadEntries() async {
    final prefs = await SharedPreferences.getInstance();
    return SubscriptionManager(prefs)
        .entries
        .where((e) => e.isMusic)
        .toList();
  }

  /// 自动登记：扫描当前源站点，type=7 + 外部 https homeUrl
  /// 的网页站登记为独立音乐资源（URL 去重，已有不重复加；
  /// 同址已有非音乐条目时不抢改类型——用户手动登记的形态
  /// 优先，只记日志跳过）。返回新增条数。
  /// stage 日志只记站名与 host，不记完整 URL。
  static Future<int> registerFromSites(List<Site> sites) async {
    if (_registering) return 0;
    final candidates = sites
        .where((s) => s.isWebpage && isExternalHttps(s.homeUrl))
        .toList();
    if (candidates.isEmpty) return 0;
    _registering = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final manager = SubscriptionManager(prefs);
      var added = 0;
      for (final site in candidates) {
        final url = site.homeUrl.trim();
        SubscriptionEntry? existing;
        for (final e in manager.entries) {
          if (urlKey(e.address) == urlKey(url)) {
            existing = e;
            break;
          }
        }
        if (existing != null) continue;
        final name =
            site.fullName.trim().isEmpty ? '网页音乐' : site.fullName.trim();
        final ok = manager.addEntry(
          name: name,
          address: url,
          kind: SubscriptionKind.music,
        );
        if (!ok) continue;
        added++;
        AppLogger.instance.info(
          '[stage=music-resource-register] name=$name '
          'host=${Uri.tryParse(url)?.host ?? '-'}',
          screen: '资源',
          operation: 'music-resource',
        );
      }
      if (added > 0) revision.value++;
      return added;
    } catch (e) {
      AppLogger.instance.warn(
        '[stage=music-resource-register] failed ${e.runtimeType}',
        screen: '资源',
        operation: 'music-resource',
      );
      return 0;
    } finally {
      _registering = false;
    }
  }
}
