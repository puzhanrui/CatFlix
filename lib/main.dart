import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api/tmdb_config.dart';
import 'app.dart';
import 'core/app_settings.dart';
import 'core/channels/cat_bridge.dart';
import 'core/config/app_config.dart';
import 'core/http_client.dart';
import 'core/logging/app_logger.dart';
import 'core/logging/log_reporter.dart';
import 'data/cache_store.dart';
import 'data/download_manager.dart';
import 'data/live_registry.dart';
import 'data/local_source_store.dart';
import 'data/store.dart';
import 'data/subscription_manager.dart';
import 'data/subscription_script_cache.dart';
import 'data/user_library.dart';
import 'engine/python_source_activation.dart';
import 'engine/runtime.dart';
import 'engine/source_manager.dart';
import 'player/media_badge.dart';
import 'player/play_settings.dart';
import 'services/trakt/trakt_service.dart';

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

/// R34 §九.1：把当前订阅的显示名（如「唐三」）同步进 Store，供首页
/// 源胶囊显示。启动时读一次 SharedPreferences（新建
/// SubscriptionManager 实例，不用长驻实例，避免读到旧内存表）。
/// 全程 try/catch：拿不到名字时胶囊回退显示数据源名，绝不影响启动与换源。
///
/// R41：删掉了原来挂在 manager.onSourceChanged 上的每次换源重读——
/// 它是药丸卡住的帮凶：_changed 事件在 SourceManager.swap 内部发出，
/// 早于 SourceSwapper._finishSwap 的 subscriptions.setActive 落盘，
/// 事件到达时 prefs 里还是旧 activeId，读到的永远是旧源名，还会把
/// _finishSwap 刚写对的名字再覆盖回旧值。换源后的名字现在由
/// _finishSwap / _swapToPython 直接用 entry.name 同步（不读 prefs，
/// 无竞态）；冷启动恢复走同一份 prefs，启动时这一次同步已足够。
Future<void> _wireActiveSourceName(Store? store) async {
  if (store == null) return;
  try {
    final prefs = await SharedPreferences.getInstance();
    final name = SubscriptionManager(prefs).active?.name ?? '';
    store.setActiveSourceName(name);
  } catch (_) {}
}

/// 冷启动恢复上次激活的源（v64-R9）。
///
/// 全程 fire-and-forget：只读 SharedPreferences + 本地脚本缓存，绝不联网；
/// 任何失败只记日志，不影响首帧与 UI。sourceChanged 监听已在 main() 中注册，
/// loadFirst 成功后会自动 Store.setSites / setActiveSource。
Future<void> _restoreLastActiveSource() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final subscriptions = SubscriptionManager(prefs);
    final SubscriptionEntry? entry = subscriptions.active;
    if (entry == null || entry.id.isEmpty) {
      AppLogger.instance.info(
        '冷启动恢复跳过：无 active 订阅',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }

    // R48：PY 源冷启动恢复（本地 .py 主副本 / 本地配置的 .py
    // spider / 已缓存的远程 .py），不走下面的 JS 脚本缓存链——
    // 那条链对 .py 地址永远 cache miss，R47 前本地 PY 源杀
    // 进程后不恢复。PY 条目无论恢复成败都到此为止，不落回
    // JS 链误报。本地 JS/JSON 仍走原链，行为不变。
    if (await _restorePythonSourceIfNeeded(entry)) return;

    final cache = SubscriptionScriptCache();
    final Uint8List? bytes = await cache.read(entry.address);
    if (bytes == null || bytes.isEmpty) {
      // 缓存缺失就跳过：启动期不联网下载，避免拖慢首屏/耗流量。
      AppLogger.instance.info(
        '冷启动恢复跳过：${entry.id} 无本地缓存',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    // R38 合并（用户 R36/R37 修复，供应侧）：读出换源时伴存的 index.config.js
    //（按主 js 的 md5 命名），一并传给 loadFirst 作 start(config) 入参——
    // 修 smdl 缺 config 崩溃。无伴存（如豆儿源）时返回 null，行为与旧版
    // 完全一致。R36 抽链时丢了这一路，R38 在 source_swapper 与此处一并补回。
    final configBytes = await cache.readConfig(SubscriptionScriptCache.md5Hex(bytes));

    final manager = AppRuntime.instance.manager;
    // 用户可能在恢复完成前手动换源；已有 active 时不覆盖用户的选择。
    if (manager.hasActive || manager.isSwapping) {
      AppLogger.instance.info(
        '冷启动恢复跳过：用户已操作源 ${manager.activeId}',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }

    final String? tmpDir = await AppRuntime.instance.bootstrap.ensureReady();
    if (tmpDir == null) {
      AppLogger.instance.error(
        '冷启动恢复失败：引擎未就绪',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }

    // ensureStarted 期间用户可能已手动换源，再判一次，避免覆盖用户选择。
    if (manager.hasActive || manager.isSwapping) {
      AppLogger.instance.info(
        '冷启动恢复跳过：引擎就绪后检测到用户操作',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }

    final SwapResult result = await manager.loadFirst(entry.id, bytes,
        configBytes: configBytes);
    if (!result.ok) {
      AppLogger.instance.error(
        '冷启动恢复失败：${entry.id} ${result.error}',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    AppLogger.instance.info(
      '冷启动恢复成功：${entry.id} @ ${result.newPort}',
      screen: '启动',
      operation: 'restoreSource',
    );
  } catch (error, stack) {
    // 兜底：恢复链路的任何异常都不能影响启动与 UI。
    try {
      AppLogger.instance.error(
        '冷启动恢复异常: $error\n$stack',
        screen: '启动',
        operation: 'restoreSource',
      );
    } catch (_) {
      // 日志系统自身不可用时静默。
    }
  }
}

/// R48：冷启动恢复 PY 源。返回 true = 该条目是 PY 源、已由
/// 本函数处理（成功或已记失败日志）；false = 不是 PY 源，
/// 调用方继续走 JS 脚本缓存恢复链。
///
/// 判定与 pyRef 解析：
/// - 本地源 localKind='py'：主副本入口文件绝对路径；
/// - 本地源 localKind='json' 且配置 spider 指向同目录 .py
///   兄弟文件：该兄弟文件绝对路径（路径穿越拒绝）；
/// - 远程 .py 地址：原 URL，但激活时 requireCachedFile，
///   只用之前换源已下载的 pysources 缓存，冷启动绝不联网。
/// 激活走 [activatePythonSource]（probe + init 验活 + 单站点
/// 写 Store，与资源页换源同一条链）；用户已手动换源则跳过，
/// 不覆盖。失败只记 stage 日志，不影响首帧，用户点卡片可
/// 重新换源并看到真实 toast。
Future<bool> _restorePythonSourceIfNeeded(SubscriptionEntry entry) async {
  String? pyRef;
  if (entry.isLocal) {
    if (entry.localKind == 'py') {
      pyRef = await LocalSourceStore.entryFileAbs(entry);
      if (pyRef == null) {
        AppLogger.instance.error(
          '冷启动恢复失败[stage=python-file]：本地 PY 入口路径损坏（${entry.address}）',
          screen: '启动',
          operation: 'restoreSource',
        );
        return true;
      }
    } else if (entry.localKind == 'json') {
      pyRef = await _localJsonPySpiderRef(entry);
      if (pyRef == null) return false; // 非 PY spider，走 JS 链。
    } else {
      return false;
    }
  } else if (SubscriptionDescriptor.classify(entry.address).kind ==
      SubscriptionKind.py) {
    pyRef = entry.address;
  } else {
    return false;
  }

  final ref = pyRef;
  if (ref == null) return true;
  final manager = AppRuntime.instance.manager;
  bool userAlreadySwapped() =>
      manager.hasActive ||
      manager.isSwapping ||
      AppRuntime.instance.store.activeSourceId.isNotEmpty;
  if (userAlreadySwapped()) {
    AppLogger.instance.info(
      '冷启动恢复跳过：用户已操作源 ${AppRuntime.instance.store.activeSourceId}',
      screen: '启动',
      operation: 'restoreSource',
    );
    return true;
  }
  try {
    final site = await activatePythonSource(
      entry: entry,
      pyRef: ref,
      requireCachedFile: !entry.isLocal,
      shouldAbort: userAlreadySwapped,
    );
    AppLogger.instance.info(
      '冷启动恢复成功[stage=python]：${entry.id} 站点 ${site.key}（${site.name}）',
      screen: '启动',
      operation: 'restoreSource',
    );
  } on PythonSourceActivationException catch (e) {
    AppLogger.instance.error(
      '冷启动恢复失败[stage=${e.stage}]：${entry.id} ${e.message}',
      screen: '启动',
      operation: 'restoreSource',
    );
  } catch (e) {
    AppLogger.instance.error(
      '冷启动恢复失败[stage=python]：${entry.id} $e',
      screen: '启动',
      operation: 'restoreSource',
    );
  }
  return true;
}

/// R48：本地 JSON 配置的 spider 若指向 .py 兄弟文件，返回其
/// 绝对路径；否则（无 spider / JS spider / 远程 spider / 配置
/// 损坏）返回 null，调用方走既有 JS 恢复链或等用户点卡片。
Future<String?> _localJsonPySpiderRef(SubscriptionEntry entry) async {
  try {
    final configAbs = await LocalSourceStore.entryFileAbs(entry);
    if (configAbs == null) return null;
    final decoded = jsonDecode(await File(configAbs).readAsString());
    if (decoded is! Map<String, dynamic>) return null;
    final spiderRaw = (decoded['spider'] ?? '').toString().trim();
    if (spiderRaw.isEmpty) return null;
    var rel = spiderRaw.split(';').first.trim().replaceAll('\\', '/');
    if (rel.startsWith('http://') || rel.startsWith('https://')) return null;
    while (rel.startsWith('./')) {
      rel = rel.substring(2);
    }
    if (rel.isEmpty ||
        rel.startsWith('/') ||
        !rel.toLowerCase().endsWith('.py') ||
        rel.split('/').any((seg) => seg == '..' || seg == '.' || seg.isEmpty)) {
      return null;
    }
    final absPath = '${File(configAbs).parent.path}/$rel';
    return await File(absPath).exists() ? absPath : null;
  } catch (_) {
    return null;
  }
}

Future<void> main() async {
  // R40 P1：必须在任何图片/网络请求之前，把 HttpClient 默认 UA 换成
  // iPhone Safari UA（见 core/http_client.dart）。放 main() 第一行，
  // 早于 WidgetsFlutterBinding 与一切 client 创建。
  HttpOverrides.global = CatFlixHttpOverrides();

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
      // R54：直播构成随快照同步（冷启动 loadFirst 路径靠它；
      // 手动换源时 SourceSwapper 随后以配置提取结果整体替换，
      // 这里只在构成所属条目不同时补位，避免覆盖合并结果）。
      if (LiveRegistry.instance.entryId != snapshot.activeId) {
        unawaited(() async {
          var name = s.activeSourceName;
          try {
            final prefs = await SharedPreferences.getInstance();
            for (final e in SubscriptionManager(prefs).entries) {
              if (e.id == snapshot.activeId) name = e.name;
            }
          } catch (_) {}
          if (LiveRegistry.instance.entryId == snapshot.activeId) return;
          await LiveRegistry.instance.replaceForEntry(
            entryId: snapshot.activeId,
            entryName: name,
            extract: snapshot.liveExtract,
          );
        }());
      }
    });
  });

  // 引擎事件流（L02），早于 runApp 建立监听。
  guard.runSync('CatBridge.initEventStream', () {
    // R44：Swift 流式代理的脱敏日志（stage=proxy*）进 Dart
    // 日志页；回调注入避开 app_logger <-> cat_bridge 循环 import。
    CatBridge.instance.onPlayLog = (line) =>
        AppLogger.instance.info(line, screen: '播放', operation: 'proxy');
    CatBridge.instance.initEventStream();
  });

  // 全局只竖屏正向（R44 起去掉 portraitDown：Info.plist iPhone
  // 本就不支持倒置，下发它只会让方向集与系统不一致）；播放页
  // 重力旋转/手动旋转时临时放开横屏，退出恢复 portraitUp。
  await guard.run('SystemChrome.setPreferredOrientations', () async {
    await SystemChrome.setPreferredOrientations(<DeviceOrientation>[
      DeviceOrientation.portraitUp,
    ]);
  });

  // MPV 初始化（Q2/P01）——黑屏首要怀疑点。
  // MediaKit.ensureInitialized() 是同步 void 方法（内部自行 try/catch + rethrow），
  // 用 runSync 保护：失败只记录绝不阻塞首帧；真正播放时 PlayerPage 会再试一次。
  guard.runSync('MediaKit.ensureInitialized', () {
    MediaKit.ensureInitialized();
  });

  // R34：我的页持久化存储（SharedPreferences）在首帧前加载完成，
  // load() 内部已 try/catch，读不到只留空内存表，绝不阻塞启动。
  await guard.run('UserLibrary.load', () => UserLibrary.instance.load());

  // R36：Trakt 登录态（SharedPreferences）在首帧前加载完成，
  // load() 内部已 try/catch，读不到只留空态，绝不阻塞启动。
  await guard.run('TraktService.load', () => TraktService.instance.load());

  // R41：播放器设置与 TMDB 配置（SharedPreferences）在首帧前加载完成，
  // load() 内部已 try/catch，读不到只留默认值，绝不阻塞启动。
  await guard.run('PlaySettings.load', () => PlaySettings.instance.load());
  // R46：通用设置（外观/字号/液态玻璃/首页轮播/搜索历史记录）在
  // 首帧前加载完成，app.dart 首帧即按偏好选主题与字号；load()
  // 内部已 try/catch，读不到只留默认值（深色等），绝不阻塞启动。
  await guard.run('AppSettings.load', () => AppSettings.instance.load());
  await guard.run('TmdbConfig.load', () => TmdbConfig.instance.load());
  // R43：媒体徽章开关/徽章包选择在首帧前加载，播放页与资源卡片
  // 直接读单例；load() 内部 try/catch，读不到只留默认值。
  await guard.run(
      'MediaBadgeSettings.load', () => MediaBadgeSettings.instance.load());
  // R43：下载任务清单恢复（进程被杀时进行中的任务恢复为已暂停，
  // 不假装还在下载）；load() 内部 try/catch，不阻塞启动。
  await guard.run(
      'DownloadManager.load', () => DownloadManager.instance.load());
  // R54：直播构成（SharedPreferences）在首帧前恢复，首页直播
  // 胶囊冷启动立即可见，不等源恢复；load() 内部 try/catch。
  await guard.run('LiveRegistry.load', () => LiveRegistry.instance.load());

  // R41：首页磁盘快照缓存——SharedPreferences 适配器在启动期构造一次，
  // 经 CatFlixApp → MainShell → HomePage 注入。之前 HomePage 用
  // MemoryPrefs 占位，冷启动/回 tab 每次都重新拉栏目。
  late final CacheStore homeCacheStore;
  try {
    homeCacheStore = CacheStore(
        SharedPreferencesPrefs(await SharedPreferences.getInstance()));
  } catch (_) {
    homeCacheStore = CacheStore(MemoryPrefs());
  }

  // 关键：无论上面发生什么，runApp 一定执行，把启动报告交给 UI 显示。
  runApp(CatFlixApp(
    store: store,
    manager: manager,
    controlPort: AppConfig.controlPort,
    bootReport: guard.report,
    cacheStore: homeCacheStore,
  ));
  // R34 §九.1：当前订阅名同步进 Store（首页源胶囊显示「唐三」用），
  // 启动时读一次；换源后的名字由 SourceSwapper 直接同步（R41，见
  // _wireActiveSourceName 的注释——旧版每次换源重读会读到旧名）。
  unawaited(_wireActiveSourceName(store));
  // 远程日志上报：runApp 之后 fire-and-forget，绝不阻塞首帧与触控。
  unawaited(LogReporter.instance.start());
  // 冷启动恢复上次 active 源（v64-R9）：runApp 之后 fire-and-forget，
  // 不阻塞首帧；sourceChanged 监听已就绪，恢复成功会自动填充 sites。
  unawaited(_restoreLastActiveSource());
}
