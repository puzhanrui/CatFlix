import 'dart:io';

import 'package:flutter/foundation.dart' show FlutterError;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../core/logging/app_logger.dart';
import 'source_manager.dart';

/// 引擎启动引导（T02/T05 集成）：
/// 1. 从 assets 读 cat_host.js 字节（真抄件，不改字节）落到文件系统；
/// 2. 调 SourceManager.ensureStarted（dlopen + node_start + /ping）。
///
/// 首屏零 Node（H05）：本服务只在用户配置/切换源时调用，App 启动期不触碰。
class EngineBootstrap {
  EngineBootstrap(this._manager);

  final SourceManager _manager;
  bool _bootstrapped = false;

  /// 确保引擎就绪，返回工作目录 tmpDir（后续 deploySource 写入此目录）。
  Future<String?> ensureReady() async {
    if (_bootstrapped) return _manager.tmpDir;
    try {
      final support = await getApplicationSupportDirectory();
      final tmpDir = '${support.path}/nodejs';
      await Directory(tmpDir).create(recursive: true);

      // cat_host.js 从 Flutter assets 落到文件系统（rootBundle 读取，字节不变）。
      final hostFile = File('$tmpDir/cat_host.js');
      if (!await hostFile.exists()) {
        final data = await rootBundle.load('assets/engine/cat_host.js');
        await hostFile.writeAsBytes(data.buffer.asUint8List(), flush: true);
      }
      // engine-boot.js 垫片（可选 --require），同样落地。
      final bootFile = File('$tmpDir/engine-boot.js');
      if (!await bootFile.exists()) {
        try {
          final bootData = await rootBundle.load('assets/engine/engine-boot.js');
          await bootFile.writeAsBytes(bootData.buffer.asUint8List(), flush: true);
        } on FlutterError {
          // 垫片缺失不阻塞宿主启动。
        }
      }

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
