import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../core/logging/app_logger.dart';
import 'source_manager.dart';

/// Worker 兼容垫片文件名：原生 argv 的 --require 指向 tmpDir 下同名文件，
/// 两侧必须保持一致（ios/Runner/Plugins/CatNodeRuntimePlugin.swift）。
const String kCatCompatFileName = 'cat-compat.js';

/// 引擎启动引导（T02/T05 集成）：
/// 1. 从 assets 读 cat_host.js 字节（真抄件，不改字节）落到文件系统；
/// 2. 调 SourceManager.ensureStarted（dlopen + node_start + /ping）。
///
/// 首屏零 Node（H05）：runApp 之前绝不触碰；v64-R9 起冷启动恢复在首帧之后
/// fire-and-forget 调用本服务，不阻塞首帧渲染。
class EngineBootstrap {
  EngineBootstrap(this._manager);

  final SourceManager _manager;
  bool _bootstrapped = false;

  /// R76：ensureReady 单飞——冷启动恢复与手动换源并发调用时
  /// 合并，避免资产刷新并发写同一文件、宿主重复启动判定。
  Future<String?>? _readyFuture;

  /// 用资产字节覆盖落地文件（仅当 sha256 不同）。
  ///
  /// v64-R9：修复升级场景下旧垫片常驻 tmpDir 导致新 cat-compat.js 永不生效的问题。
  /// 资产缺失（FlutterError）或读写/比对异常一律 fail-open，绝不阻塞引擎启动。
  Future<void> _refreshAssetIfChanged(String assetPath, File target) async {
    try {
      final data = await rootBundle.load(assetPath);
      final Uint8List assetBytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      final assetHash = sha256.convert(assetBytes).toString();
      if (await target.exists()) {
        final landedHash = sha256.convert(await target.readAsBytes()).toString();
        if (landedHash == assetHash) return; // 字节一致，无需重复写入。
      }
      await target.writeAsBytes(assetBytes, flush: true);
      AppLogger.instance.info(
        '引擎资产已刷新: ${target.path} ($assetPath)',
        screen: '源管理',
        operation: 'bootstrap',
      );
    } on FlutterError {
      // 资产缺失不阻塞宿主启动（原生侧检测不到文件会跳过 --require）。
    } catch (e) {
      // 落地/比对失败同样 fail-open，仅记日志。
      AppLogger.instance.warn(
        '引擎资产刷新失败（已忽略）: ${target.path} -> $e',
        screen: '源管理',
        operation: 'bootstrap',
      );
    }
  }

  /// 确保引擎就绪，返回工作目录 tmpDir（后续 deploySource 写入此目录）。
  /// R76：已 bootstrap 不再无条件放行——宿主可能已在空闲期
  /// 死亡（真机 16:22 正常、16:30 /load 连接被拒），每次
  /// ensureReady 先经 SourceManager.ensureHostAlive 复检，
  /// 死了就重启自愈，重启失败才返回 null 给可读错误。
  Future<String?> ensureReady() {
    final pending = _readyFuture;
    if (pending != null) return pending;
    late final Future<String?> fut;
    fut = _ensureReadyInternal().whenComplete(() {
      if (identical(_readyFuture, fut)) _readyFuture = null;
    });
    _readyFuture = fut;
    return fut;
  }

  Future<String?> _ensureReadyInternal() async {
    final sw = Stopwatch()..start();
    if (_bootstrapped) {
      final alive = await _manager.ensureHostAlive(reason: 'ensureReady');
      AppLogger.instance.info(
        '阶段耗时[stage=swap-timing] ensure-ready ${sw.elapsedMilliseconds}ms '
        'ok=$alive',
        screen: '源管理',
        operation: 'swapTiming',
      );
      if (alive) return _manager.tmpDir;
      AppLogger.instance.error(
        '引擎宿主已停止且自动重启失败[stage=node-host-restart-fail]，'
        '${SourceManager.hostDeadMessage}',
        screen: '源管理',
        operation: 'bootstrap',
      );
      return null;
    }
    try {
      final support = await getApplicationSupportDirectory();
      final tmpDir = '${support.path}/nodejs';
      await Directory(tmpDir).create(recursive: true);

      // cat_host.js 从 Flutter assets 落到文件系统（rootBundle 读取，字节不变）。
      // v64-R35：由 "if (!exists)" 改为 _refreshAssetIfChanged（sha256 比对覆盖）。
      // 根因：R9 只给 engine-boot.js / cat-compat.js 加了 hash 刷新，却漏了
      // cat_host.js 本身。用户从旧版升级安装时 tmpDir 已有旧 cat_host.js，
      // "if (!exists)" 判定为 false 不覆盖，真机一直跑旧引擎——R34 的
      // probeSites 多端口修复因此从未在真机生效，豆儿换源仍 verify 失败。
      final hostFile = File('$tmpDir/cat_host.js');
      // R79：三份资产刷新互不依赖，并行跑（各自 rootBundle
      // 读 + sha256 比对），首启少等两段串行 IO。
      // v64-R9：垫片按字节 hash 比对刷新。旧版升级时 tmpDir 里残留的旧垫片
      // 会因 "if (!exists)" 永不更新，导致 R8 新 cat-compat.js 从未在真机生效。
      // 现每次 ensureReady 比对 sha256，不同则覆盖；相同则零写入。
      await Future.wait(<Future<void>>[
        _refreshAssetIfChanged('assets/engine/cat_host.js', hostFile),
        _refreshAssetIfChanged(
          'assets/engine/engine-boot.js',
          File('$tmpDir/engine-boot.js'),
        ),
        _refreshAssetIfChanged(
          'assets/engine/$kCatCompatFileName',
          File('$tmpDir/$kCatCompatFileName'),
        ),
      ]);

      final ok = await _manager.ensureStarted(
        tmpDir: tmpDir,
        hostJsPath: hostFile.path,
      );
      if (!ok) {
        AppLogger.instance.error('引擎 bootstrap 失败', screen: '源管理', operation: 'bootstrap');
        return null;
      }
      _bootstrapped = true;
      return tmpDir;
    } catch (e) {
      AppLogger.instance.error('引擎 bootstrap 异常: $e', screen: '源管理', operation: 'bootstrap');
      return null;
    }
  }
}
