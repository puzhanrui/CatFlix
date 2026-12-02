import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'app.dart';
import 'core/channels/cat_bridge.dart';
import 'core/config/app_config.dart';
import 'core/logging/app_logger.dart';
import 'core/logging/log_reporter.dart';
import 'data/store.dart';
import 'engine/runtime.dart';
import 'engine/source_manager.dart';
import 'engine/source_restore.dart';

/// 单个启动阶段允许的最长等待时间。
///
/// native 初始化（MPV / MethodChannel）一旦卡死，首帧将永不渲染（黑屏）。
/// 超时后按失败处理并继续 runApp，保证用户至少能看到可见的诊断信息。
const Duration _bootStepTimeout = Duration(seconds: 5);

/// main() 启动阶段的诊断收集器。
///
/// 设计目标：runApp 之前的任何异常都被捕获、记录并转化为可见错误页，
/// 而不是在 Release 模式下静默地表现为黑屏。
class _BootGuard {
  final List<String> steps = <String>[];
  BootFailure? failure;

  /// 执行一个异步启动阶段；失败只记录，不向外抛出。
  Future<bool> run(String phase, Future<void> Function() body) async {
    final watch = Stopwatch()..start();
    try {
      await body().timeout(_bootStepTimeout);
      steps.add('OK   $phase (${watch.elapsedMilliseconds}ms)');
      return true;
    } catch (error, stack) {
      _record(phase, error, stack, watch.elapsedMilliseconds);
      return false;
    }
  }

  /// 执行一个同步启动阶段；失败只记录，不向外抛出。
  bool runSync(String phase, void Function() body) {
    final watch = Stopwatch()..start();
    try {
      body();
      steps.add('OK   $phase (${watch.elapsedMilliseconds}ms)');
      return true;
    } catch (error, stack) {
      _record(phase, error, stack, watch.elapsedMilliseconds);
      return false;
    }
  }

  void _record(String phase, Object error, StackTrace stack, int elapsedMs) {
    steps.add('FAIL $phase (${elapsedMs}ms): $error');
    // 只保留第一个失败：它最可能是阻断首帧的根因。
    failure ??= BootFailure(phase: phase, error: error, stack: stack);
    try {
      AppLogger.instance.error(
        '启动阶段[$phase]失败: $error\n$stack',
        screen: '启动',
        operation: 'boot',
      );
    } catch (_) {
      // 日志系统自身不可用时必须静默，绝不能影响 runApp。
    }
  }

  BootReport get report => BootReport(
        failure: failure,
        steps: List<String>.unmodifiable(steps),
      );
}

Future<void> main() async {
  final guard = _BootGuard();

  // Flutter binding 必须最先初始化；即便失败也继续尝试 runApp。
  guard.runSync('WidgetsFlutterBinding.ensureInitialized', () {
    WidgetsFlutterBinding.ensureInitialized();
  });

  Store? store;
  SourceManager? manager;

  // 纯 Dart 状态构造放在 native 初始化之前：即便 MPV 初始化失败，
  // Store / SourceManager 仍可用，"仍要继续"才能进入正常页面。
  guard.runSync('Store/SourceManager/AppRuntime.inject', () {
    store = Store();
    manager = SourceManager();
    AppRuntime.instance.inject(manager: manager!, store: store!);
  });

  // G2 关键：换源成功后 sourceChanged → Store.setSites，菜单/搜索池当场刷新。
  guard.runSync('sourceChanged 监听', () {
    final m = manager;
    final s = store;
    if (m == null || s == null) {
      throw StateError('Store/SourceManager 未构造成功');
    }
    m.onSourceChanged.listen((snapshot) {
      s.setSites(snapshot.sites);
      s.setActiveSource(snapshot.activeId);
    });
  });

  // 引擎事件流（L02），早于 runApp 建立监听。
  guard.runSync('CatBridge.initEventStream', () {
    CatBridge.instance.initEventStream();
  });

  // 竖屏优先，播放页可横屏（由 PlayerPage 侧临时放开）。
  await guard.run('SystemChrome.setPreferredOrientations', () async {
    await SystemChrome.setPreferredOrientations(<DeviceOrientation>[
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
  });

  // MPV 初始化（Q2/P01）——黑屏首要怀疑点。
  // MediaKit.ensureInitialized() 是同步 void 方法（内部自行 try/catch + rethrow），
  // 用 runSync 保护：失败只记录绝不阻塞首帧；真正播放时 PlayerPage 会再试一次。
  guard.runSync('MediaKit.ensureInitialized', () {
    MediaKit.ensureInitialized();
  });

  // 关键：无论上面发生什么，runApp 一定执行，把启动报告交给 UI 显示。
  runApp(CatFlixApp(
    store: store,
    manager: manager,
    controlPort: AppConfig.controlPort,
    bootReport: guard.report,
  ));

  // 日志自动上报：首帧之后 fire-and-forget，绝不阻塞 runApp。
  unawaited(LogReporter.instance.start());
  final bootFailure = guard.report.failure;
  if (bootFailure != null) {
    LogReporter.instance.reportBootFailure(
      phase: bootFailure.phase,
      error: bootFailure.error,
      stack: bootFailure.stack,
    );
  }

  // 冷启动自动恢复上次激活源：必须放在 runApp 之后 fire-and-forget，
  // 绝不阻塞首帧。swap 成功发出 sourceChanged → 上面的监听写入 Store，
  // 搜索页 / 首页下拉菜单 / 资源页会自动刷新（G2）。
  unawaited(_restoreSourcesAfterFirstFrame());
}

/// 首帧之后异步恢复源；任何异常都吞掉只记日志，绝不影响已渲染的 UI。
Future<void> _restoreSourcesAfterFirstFrame() async {
  try {
    await SourceRestore.instance.restore();
  } catch (error, stack) {
    // 最后一道防线：restore 内部已全程兜底，这里只防漏网异常进入 Zone。
    try {
      AppLogger.instance.error(
        '冷启动恢复源未捕获异常: $error\n$stack',
        screen: '源管理',
        operation: 'restore',
      );
    } catch (_) {
      // 日志系统自身不可用时静默。
    }
  }
}
