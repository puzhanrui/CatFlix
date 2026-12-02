import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/config/app_config.dart';
import '../core/logging/app_logger.dart';
import '../data/subscription_manager.dart';
import '../data/subscription_script_cache.dart';
import 'runtime.dart';

/// 冷启动源恢复服务。
///
/// 背景：SourceManager 的 _activeId/_activePort 是纯内存字段，进程重启后归零；
/// Store._sites 只在收到 sourceChanged 时才被填充。订阅条目与脚本缓存虽然持久化在
/// SharedPreferences / 文件系统，但 App 重开后没有任何环节重新拉起引擎并 swap，
/// 结果就是 Store.sites 为空、搜索 fan-out 0 源。
///
/// 本服务在 runApp 之后被 fire-and-forget 调用，把"上次激活源"重新加载进引擎：
///   SharedPreferences → SubscriptionManager.active → 命中缓存则自证读取，
///   否则按描述符回源下载并校验落盘 → EngineBootstrap.ensureReady → SourceManager.swap。
/// swap 成功会发出 sourceChanged，main.dart 的监听把 sites/activeId 写回 Store，
/// 搜索页 / 首页下拉菜单 / 资源页随即自动刷新（G2）。
///
/// 设计约束：
///  - 全程 try/catch，任何失败只记 AppLogger，绝不向外抛、绝不影响首帧与 UI；
///  - 防重入：并发调用共享同一轮 Future，跑完自动清空，允许手动再次触发；
///  - 不内置猫源、不改 cat_host.js（红线 R1/R2）。
class SourceRestore {
  SourceRestore._();

  static final SourceRestore instance = SourceRestore._();

  static const String _screen = '源管理';
  static const String _operation = 'restore';

  /// 当前是否有一轮恢复在进行中（供 UI 显示"源加载中…"）。
  bool get isRestoring => _inFlight != null;

  Future<bool>? _inFlight;

  /// 恢复上次激活源；返回是否成功。
  ///
  /// 并发调用共享同一轮执行（防重入，ensureReady 的落地文件写入只跑一次）；
  /// 一轮结束后清空，使"重新加载源"入口可以再次触发。
  Future<bool> restore() {
    final running = _inFlight;
    if (running != null) return running;

    final task = _restore();
    _inFlight = task;
    unawaited(task.whenComplete(() {
      if (identical(_inFlight, task)) _inFlight = null;
    }));
    return task;
  }

  Future<bool> _restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final subs = SubscriptionManager(prefs);
      final active = subs.active;
      if (active == null) {
        AppLogger.instance.info(
          '无激活订阅，跳过冷启动恢复',
          screen: _screen,
          operation: _operation,
        );
        return false;
      }

      final cache = SubscriptionScriptCache();
      // knownMd5ForAddress 是同步查询，依赖惰性加载的索引，先确保索引已读盘。
      await cache.ensureLoaded();

      Uint8List? bytes;
      final knownMd5 = cache.knownMd5ForAddress(active.address);
      if (knownMd5 != null && knownMd5.isNotEmpty) {
        bytes = await cache.readVerified(knownMd5); // 坏数据返回 null → 回源重下。
      }
      if (bytes == null || bytes.isEmpty) {
        AppLogger.instance.info(
          '缓存未命中或校验失败，回源下载: ${active.name}',
          screen: _screen,
          operation: _operation,
        );
        bytes = await downloadAndCache(active, cache);
      }
      if (bytes.isEmpty) {
        AppLogger.instance.warn(
          '源字节为空，放弃恢复: ${active.name}',
          screen: _screen,
          operation: _operation,
        );
        return false;
      }

      final ready = await AppRuntime.instance.bootstrap.ensureReady();
      if (ready == null) {
        AppLogger.instance.error(
          '引擎未就绪，放弃恢复',
          screen: _screen,
          operation: _operation,
        );
        return false;
      }

      final result = await AppRuntime.instance.manager.swap(active.id, bytes);
      if (!result.ok) {
        AppLogger.instance.error(
          'swap 失败: ${result.error}',
          screen: _screen,
          operation: _operation,
        );
        return false;
      }
      AppLogger.instance.info(
        '冷启动恢复成功: ${active.name} (${active.id}) @ ${result.newPort}',
        screen: _screen,
        operation: _operation,
      );
      return true;
    } catch (error, stack) {
      // 绝不抛到 UI / Zone；失败只记日志。
      try {
        AppLogger.instance.error(
          '冷启动恢复异常: $error\n$stack',
          screen: _screen,
          operation: _operation,
        );
      } catch (_) {
        // 日志系统自身不可用时静默。
      }
      return false;
    }
  }

  /// 按订阅地址回源下载脚本、可选 md5 校验后落盘，返回源字节。
  ///
  /// 与 sources_page._swapTo 的手动换源共用同一套下载/校验/落盘逻辑：
  ///  .md5 地址 → 下载去掉 .md5 的 js，并取 .md5 文本里的 32 位 hex 作为期望 md5；
  ///  .js 地址 → 下载自身；JSON 订阅 → 退化为直接下载 address（沿用既有行为）。
  Future<Uint8List> downloadAndCache(
    SubscriptionEntry entry,
    SubscriptionScriptCache cache,
  ) async {
    final descriptor = SubscriptionDescriptor.classify(entry.address);
    final jsUrl = descriptor.jsUrl ?? descriptor.md5Url ?? entry.address;
    final resp =
        await http.get(Uri.parse(jsUrl)).timeout(AppConfig.detailTimeout);
    if (resp.statusCode != 200) {
      throw StateError('下载失败 HTTP ${resp.statusCode}: $jsUrl');
    }
    final bytes = Uint8List.fromList(resp.bodyBytes);

    String? expectedMd5;
    if (descriptor.md5Url != null) {
      final md5Resp = await http
          .get(Uri.parse(descriptor.md5Url!))
          .timeout(AppConfig.detailTimeout);
      if (md5Resp.statusCode == 200) {
        expectedMd5 =
            RegExp(r'[0-9a-fA-F]{32}').firstMatch(md5Resp.body)?.group(0);
      }
    }
    await cache.store(
        data: bytes, address: entry.address, expectedMd5: expectedMd5);
    return bytes;
  }
}
