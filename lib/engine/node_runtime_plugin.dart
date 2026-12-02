import 'dart:typed_data';

import '../core/channels/cat_bridge.dart';

/// Dart 侧 CatNodeRuntimePlugin 包装（T02 / 架构类图）。
///
/// 原生 Swift 侧负责 dlopen NodeMobile -> node_start(argc, argv)。
/// 本类只做薄封装，便于替换实现与单测注入。
class NodeRuntimePlugin {
  NodeRuntimePlugin({CatBridge? bridge}) : _bridge = bridge ?? CatBridge.instance;

  final CatBridge _bridge;

  /// argv = ["node", hostJsPath, controlPort, token, tmpDir]。
  Future<bool> start({
    required int controlPort,
    required String token,
    required String tmpDir,
    required String hostJsPath,
  }) =>
      _bridge.engineStart(
        controlPort: controlPort,
        token: token,
        tmpDir: tmpDir,
        hostJsPath: hostJsPath,
      );

  /// 字节级搬运：写 <tmpDir>/sources/<id>/index.js（+可选 index.config.js），不改字节。
  Future<String?> deploySource(
    String id,
    Uint8List bytes, {
    Uint8List? configBytes,
    required String tmpDir,
  }) =>
      _bridge.deploySource(id, bytes, configBytes: configBytes, tmpDir: tmpDir);

  Future<bool> deleteSourceDir(String id, {required String tmpDir}) =>
      _bridge.deleteSourceDir(id, tmpDir: tmpDir);

  /// 聚合 stdout / 引擎状态（L02）。
  Future<String> diagnosticLog() => _bridge.diagnosticLog();
}
