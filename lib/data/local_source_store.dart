import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../core/logging/app_logger.dart';
import 'subscription_manager.dart';

/// R47：本地导入源的主副本存储。
///
/// 主副本放 ApplicationSupport/localsources/<entryId>/（保相对
/// 结构，ZIP 包内子目录原样保留），条目只存相对路径 localDir，
/// 运行时拼绝对路径——App 容器路径变化（重装/迁移）不悬空。
/// scriptcache 只当部署缓存（会被淘汰/清除），本地源换源时
/// 从主副本读字节再走既有部署链，缓存清掉也能重新部署。
class LocalSourceStore {
  LocalSourceStore._();

  /// 相对 ApplicationSupport 的根目录名。
  static const String rootName = 'localsources';

  static Future<Directory> rootDir() async {
    final support = await getApplicationSupportDirectory();
    return Directory('${support.path}/$rootName');
  }

  /// 条目主副本目录的绝对路径（不保证存在）。
  static Future<String> entryDirAbs(SubscriptionEntry entry) async {
    final support = await getApplicationSupportDirectory();
    return '${support.path}/${entry.localDir}';
  }

  /// 入口文件在条目目录内的相对路径：从合成 address
  /// `local://<entryId>/<相对路径>` 解析。解析不出或含 `..`
  /// 穿越段返回 null（调用方报真实错误，不猜路径）。
  static String? entryRelPath(SubscriptionEntry entry) {
    const prefix = 'local://';
    final address = entry.address;
    if (!address.startsWith(prefix)) return null;
    final rest = address.substring(prefix.length);
    final slash = rest.indexOf('/');
    if (slash < 0 || slash == rest.length - 1) return null;
    final rel = rest.substring(slash + 1);
    for (final seg in rel.split('/')) {
      if (seg.isEmpty || seg == '.' || seg == '..') return null;
    }
    return rel;
  }

  /// 入口文件的绝对路径；address 解析失败返回 null。
  static Future<String?> entryFileAbs(SubscriptionEntry entry) async {
    final rel = entryRelPath(entry);
    if (rel == null) return null;
    final dir = await entryDirAbs(entry);
    return '$dir/$rel';
  }

  /// 删除条目连带删主副本目录（资源页删除本地源时调用）。
  /// 目录不存在/删除失败静默：条目已删，残留文件只占空间，
  /// 数据与存储页的本地源统计仍会如实计入。
  static Future<void> deleteEntryFiles(SubscriptionEntry entry) async {
    if (!entry.isLocal) return;
    try {
      final dir = Directory(await entryDirAbs(entry));
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (e) {
      AppLogger.instance.warn(
        '本地源主副本删除失败[stage=local-delete] name=${entry.name} $e',
        screen: '订阅',
        operation: 'localImport',
      );
    }
  }

  /// 本地源占用统计：条目目录数（不含导入暂存目录）+ 递归字节。
  /// 读取失败抛错，由数据与存储页按「读取失败」呈现，不编数字。
  static Future<({int count, int bytes})> stats() async {
    final root = await rootDir();
    if (!await root.exists()) return (count: 0, bytes: 0);
    var count = 0;
    var bytes = 0;
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = entity.path.split('/').last;
      if (name.startsWith('.staging-')) continue;
      count++;
      await for (final file
          in entity.list(recursive: true, followLinks: false)) {
        if (file is File) {
          try {
            bytes += await file.length();
          } catch (_) {}
        }
      }
    }
    return (count: count, bytes: bytes);
  }
}
