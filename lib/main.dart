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
import 'danmu/danmu_settings.dart';
import 'danmu/danmu_store.dart';
import 'core/channels/cat_bridge.dart';
import 'core/config/app_config.dart';
import 'core/http_client.dart';
import 'core/logging/app_logger.dart';
import 'core/logging/log_reporter.dart';
import 'core/models/live_source.dart';
import 'data/cache_store.dart';
import 'data/download_manager.dart';
import 'core/app_toast.dart';
import 'core/root_messenger.dart';
import 'data/live_registry.dart';
import 'data/service_registry.dart';
import 'data/local_source_importer.dart';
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
import 'player/proxy_segment_monitor.dart';
import 'services/trakt/trakt_service.dart';
import 'ui/subscribe/source_swapper.dart';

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

/// 冷启动恢复上次激活的源（v64-R9，R55 按形态分发重写）。
///
/// 全程 fire-and-forget，不阻塞首帧；任何失败只记 stage 日志，
/// 不影响 UI（用户点卡片/sheet 行可手动重试，见
/// source_switch_sheet 未激活行）。sourceChanged 监听已在
/// main() 中注册，loadFirst 成功后会自动 Store.setSites /
/// setActiveSource。
///
/// 联网口径（R55 变更，明示）：旧版「冷启动绝不联网」只对
/// 脚本缓存形态成立。子集/JSON 配置形态的构成（站点清单、
/// 直播构成、JS 子集 Worker 端口）是进程内状态且此前不落
/// 脚本缓存——R54 真机 xiaobai jar 子集源冷启动日志「无本地
/// 缓存」、媒体页无直播胶囊即此因。故 R55 起按形态分发：
/// - live 直给源：恢复单源直播构成 + setActiveSource（不拉
///   频道列表验活，进直播页时拉取、失败诚实报错）；
/// - 远程/本地 JSON：拉/读配置后按 spider 分发（jar/无 →
///   子集恢复；远程 .py spider → PY 激活允许下载缓存；JS
///   spider → 脚本缓存链、miss 联网部署），见
///   [SourceSwapper.restoreConfigSubset]——此形态必须联网
///   重建构成（本地 JSON 读主副本不联网）；
/// - 本地 PY / 本地 JSON 的 .py spider / 直给远程 .py：既有
///   PY 链（远程直给只用已缓存文件，不联网，行为不变）；
/// - 直给 JS/MD5：既有脚本缓存链，miss 跳过不联网；
/// - 本地 JS：脚本缓存链优先，miss 读 localsources 主副本
///   字节 loadFirst（R55 新增，此前 miss 直接跳过）。
/// 全程用户已操作守卫：手动换源后恢复链在提交前中止，
/// 绝不覆盖用户选择（见 shouldAbort 判定）。
Future<void> _restoreLastActiveSource() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final subscriptions = SubscriptionManager(prefs);
    final SubscriptionEntry? entry = subscriptions.active;
    // R85/R135：网页音乐与 LX 音源永不成为当前源，冷启动
    // 不恢复它（active 已在 SubscriptionManager 归一化，
    // 这里兜底）。
    if (entry == null || entry.id.isEmpty || entry.isStandaloneMusic) {
      AppLogger.instance.info(
        '冷启动恢复跳过：无 active 订阅',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }

    // R55：构成与 active 条目不一致先失效清空（首帧前已在
    // main() 校验过一次，这里兜底 prefs 在此期间变化的情况），
    // 胶囊不误显旧源直播。
    await LiveRegistry.instance.invalidateIfMismatch(entry.id);

    final manager = AppRuntime.instance.manager;
    bool userAlreadySwapped() =>
        manager.hasActive ||
        manager.isSwapping ||
        AppRuntime.instance.store.activeSourceId.isNotEmpty;
    if (userAlreadySwapped()) {
      AppLogger.instance.info(
        '冷启动恢复跳过：用户已操作源 '
        '${AppRuntime.instance.store.activeSourceId}',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }

    // R57：HTML 网页源冷启动恢复——登记为当前源，媒体页
    // 直接整页显示网页（不跑 Node/PY 链）。本地文件丢失
    // 时只记日志不登记，媒体页保持普通首页，用户点卡片
    // 会看到真实错误。
    if (entry.isHtml) {
      await _restoreHtmlDirect(entry, userAlreadySwapped);
      return;
    }

    // R55：live 直给源（.m3u/.txt）恢复单源直播构成。此前落
    // 脚本缓存链永远 miss，杀进程后直播胶囊/当前源全丢。
    // R104：本地导入的直播列表文件同路恢复（列表源指向
    // 主副本绝对路径，见 _restoreLiveDirect）。
    if (entry.effectiveKind == SubscriptionKind.live) {
      await _restoreLiveDirect(entry, userAlreadySwapped);
      return;
    }

    // R48：PY 源冷启动恢复（本地 .py 主副本 / 本地配置的 .py
    // spider / 已缓存的远程 .py），不走下面的 JS 脚本缓存链——
    // 那条链对 .py 地址永远 cache miss，R47 前本地 PY 源杀
    // 进程后不恢复。PY 条目无论恢复成败都到此为止，不落回
    // JS 链误报。
    if (await _restorePythonSourceIfNeeded(entry)) return;

    // R55：JSON 配置（远程/本地）走无 UI 恢复入口：拉/读配置
    // 后按 spider 分发（子集/PY/JS/直播嗅探），提交前
    // shouldAbort 判定。失败只记 stage 日志，不崩首页。
    final isJsonConfig = entry.isLocal
        ? entry.localKind == 'json'
        : entry.effectiveKind == SubscriptionKind.json;
    if (isJsonConfig) {
      try {
        final ok = await SourceSwapper(store: AppRuntime.instance.store)
            .restoreConfigSubset(
          entry: entry,
          subscriptions: subscriptions,
          shouldAbort: userAlreadySwapped,
        );
        AppLogger.instance.info(
          '冷启动恢复${ok ? '成功' : '未完成'}[stage=config-restore]：'
          '${entry.id}（${entry.name}）',
          screen: '启动',
          operation: 'restoreSource',
        );
      } catch (e) {
        AppLogger.instance.error(
          '冷启动恢复失败[stage=config-restore]：${entry.id} $e',
          screen: '启动',
          operation: 'restoreSource',
        );
      }
      return;
    }

    final cache = SubscriptionScriptCache();
    final Uint8List? bytes = await cache.read(entry.address);
    if (bytes == null || bytes.isEmpty) {
      // R55：本地 JS 缓存 miss 不再直接跳过——读 localsources
      // 主副本字节 loadFirst（主副本是真相源，脚本缓存只是
      // 部署缓存，可能被清缓存/淘汰删掉）。
      if (entry.isLocal && entry.localKind == 'js') {
        await _restoreLocalJsFromMainCopy(entry, userAlreadySwapped);
        return;
      }
      // 直给 JS/MD5 缓存缺失就跳过：启动期不联网下载（既有
      // 口径不变），用户点卡片可走手动全链下载。
      AppLogger.instance.info(
        '冷启动恢复跳过[stage=cache-miss]：${entry.id} 无本地缓存',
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

/// R57：冷启动恢复 HTML 网页源。与手动换源
/// （SourceSwapper._swapToHtml）同一登记语义：站点清空、
/// 直播构成整体替换为空构成、Store 标 HTML 条目，媒体页
/// 整页显示网页。本地主副本丢失/为空时不登记（只记
/// stage 日志），不把用户困在错误页里。日志只记 host。
Future<void> _restoreHtmlDirect(
  SubscriptionEntry entry,
  bool Function() shouldAbort,
) async {
  if (shouldAbort()) {
    AppLogger.instance.info(
      '冷启动恢复跳过[stage=html-restore]：用户已手动换源',
      screen: '启动',
      operation: 'restoreSource',
    );
    return;
  }
  if (entry.isLocal) {
    final abs = await LocalSourceStore.entryFileAbs(entry);
    if (abs == null ||
        !await File(abs).exists() ||
        await File(abs).length() == 0) {
      AppLogger.instance.error(
        '冷启动恢复失败[stage=html-restore]：本地 HTML 主副本不存在或为空'
        '（${entry.name}）',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
  } else {
    final uri = Uri.tryParse(entry.address.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      AppLogger.instance.error(
        '冷启动恢复失败[stage=html-restore]：HTML 网页地址无效（${entry.name}）',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
  }
  if (shouldAbort()) {
    AppLogger.instance.info(
      '冷启动恢复跳过[stage=html-restore]：校验后检测到用户操作',
      screen: '启动',
      operation: 'restoreSource',
    );
    return;
  }
  final store = AppRuntime.instance.store;
  store.setSites(const []);
  store.setActiveSource(entry.id);
  store.setActiveSourceName(entry.name);
  store.setActiveHtmlEntry(entry);
  await LiveRegistry.instance.replaceForEntry(
    entryId: entry.id,
    entryName: entry.name,
    extract: const LiveExtract(),
    composition: SourceComposition(
      total: 0,
      py: 0,
      js: 0,
      live: 0,
      jar: 0,
      api: 0,
      other: 0,
      fetchedAt: DateTime.now().millisecondsSinceEpoch,
    ),
  );
  AppLogger.instance.info(
    '冷启动恢复成功[stage=html-restore]：${entry.id}（${entry.name}）'
    'host=${entry.isLocal ? 'local' : Uri.tryParse(entry.address)?.host ?? ''}',
    screen: '启动',
    operation: 'restoreSource',
  );
}

/// R55：冷启动恢复 live 直给源（.m3u/.txt 地址）：恢复单源
/// 直播构成 + 标 active。registry 已是同条目且有直播构成时
/// 原样保留（构成缓存/来源名不重写）；否则按条目地址重建
/// 单源构成并落构成快照。不拉频道列表验活——地址是否可用
/// 进直播页拉取时诚实报错，恢复期不为验活联网拖慢启动。
Future<void> _restoreLiveDirect(
  SubscriptionEntry entry,
  bool Function() shouldAbort,
) async {
  if (shouldAbort()) {
    AppLogger.instance.info(
      '冷启动恢复跳过[stage=live-restore]：用户已手动换源',
      screen: '启动',
      operation: 'restoreSource',
    );
    return;
  }
  // R104：本地直播文件列表源指向主副本绝对路径（容器路径
  // 每次安装可能变，不能用持久化构成里的旧绝对路径重建）；
  // 主副本丢失只记日志不登记，用户点卡片看真实错误。
  var sourceUrl = entry.address;
  if (entry.isLocal) {
    final abs = await LocalSourceStore.entryFileAbs(entry);
    if (abs == null || !await File(abs).exists()) {
      AppLogger.instance.error(
        '冷启动恢复失败[stage=live-restore]：本地直播列表主副本不存在'
        '（${entry.name}）',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    sourceUrl = abs;
  }
  final registry = LiveRegistry.instance;
  // 本地文件路径可能已变（重装/容器迁移），构成里的旧路径
  // 不可信，本地条目一律按新路径重建构成。
  if (entry.isLocal || registry.entryId != entry.id || !registry.hasLive) {
    await registry.replaceForEntry(
      entryId: entry.id,
      entryName: entry.name,
      extract: LiveExtract(
        sources: <LiveSourceEntry>[
          LiveSourceEntry(
            name: entry.name,
            url: sourceUrl,
            origin: 'direct',
          ),
        ],
      ),
      composition: SourceComposition(
        total: 0,
        py: 0,
        js: 0,
        live: 1,
        jar: 0,
        api: 0,
        other: 0,
        fetchedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }
  // replaceForEntry 期间用户可能已手动换源，标 active 前再判。
  if (shouldAbort()) {
    AppLogger.instance.info(
      '冷启动恢复跳过[stage=live-restore]：构成恢复后检测到用户操作',
      screen: '启动',
      operation: 'restoreSource',
    );
    return;
  }
  final store = AppRuntime.instance.store;
  store.setSites(const []);
  store.setActiveSource(entry.id);
  store.setActiveSourceName(entry.name);
  AppLogger.instance.info(
    '冷启动恢复成功[stage=live-restore]：${entry.id}（${entry.name}）'
    '直播构成已恢复（未验活，进直播页拉取频道）',
    screen: '启动',
    operation: 'restoreSource',
  );
}

/// R55：本地 JS 脚本缓存 miss 时读 localsources 主副本字节
/// loadFirst。伴生 config 按与换源本地分支同一候选顺序读
/// （index.config.js 优先，其次 <名>.config.js）；成功后把
/// 字节补写脚本缓存，下次冷启动直接走缓存链。失败只记
/// stage 日志，用户点卡片可走手动全链（会报真实错误）。
Future<void> _restoreLocalJsFromMainCopy(
  SubscriptionEntry entry,
  bool Function() shouldAbort,
) async {
  try {
    final fileAbs = await LocalSourceStore.entryFileAbs(entry);
    if (fileAbs == null) {
      AppLogger.instance.error(
        '冷启动恢复失败[stage=local-js]：本地 JS 入口路径损坏'
        '（${entry.address}）',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    final file = File(fileAbs);
    if (!await file.exists()) {
      AppLogger.instance.error(
        '冷启动恢复失败[stage=local-js]：本地 JS 主副本不存在（$fileAbs）',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) {
      AppLogger.instance.error(
        '冷启动恢复失败[stage=local-js]：本地 JS 主副本是空的',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    Uint8List? configBytes;
    final dir = file.parent.path;
    final candidates = <String>[
      '$dir/index.config.js',
      if (fileAbs.toLowerCase().endsWith('.js'))
        '${fileAbs.substring(0, fileAbs.length - 3)}.config.js',
    ];
    for (final path in candidates) {
      try {
        final configFile = File(path);
        if (!await configFile.exists()) continue;
        final data = await configFile.readAsBytes();
        if (data.isNotEmpty) {
          configBytes = data;
          break;
        }
      } catch (_) {}
    }
    if (shouldAbort()) {
      AppLogger.instance.info(
        '冷启动恢复跳过[stage=local-js]：用户已手动换源',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    final tmpDir = await AppRuntime.instance.bootstrap.ensureReady();
    if (tmpDir == null) {
      AppLogger.instance.error(
        '冷启动恢复失败[stage=local-js]：引擎未就绪',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    if (shouldAbort()) {
      AppLogger.instance.info(
        '冷启动恢复跳过[stage=local-js]：引擎就绪后检测到用户操作',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    final result = await AppRuntime.instance.manager
        .loadFirst(entry.id, bytes, configBytes: configBytes);
    if (!result.ok) {
      AppLogger.instance.error(
        '冷启动恢复失败[stage=local-js]：${entry.id} ${result.error}',
        screen: '启动',
        operation: 'restoreSource',
      );
      return;
    }
    // 补写脚本缓存（失败不影响已恢复的源，只记日志）。
    try {
      await SubscriptionScriptCache().store(
        data: bytes,
        address: entry.address,
        configBytes: configBytes,
      );
    } catch (e) {
      AppLogger.instance.warn(
        '本地 JS 脚本缓存补写失败[stage=local-js-cache]: $e',
        screen: '启动',
        operation: 'restoreSource',
      );
    }
    AppLogger.instance.info(
      '冷启动恢复成功[stage=local-js]：${entry.id} @ ${result.newPort}'
      '（主副本字节 loadFirst）',
      screen: '启动',
      operation: 'restoreSource',
    );
  } catch (e, stack) {
    AppLogger.instance.error(
      '冷启动恢复异常[stage=local-js]: $e\n$stack',
      screen: '启动',
      operation: 'restoreSource',
    );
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
  } else if (entry.effectiveKind == SubscriptionKind.py) {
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
    final result = await activatePythonSource(
      entry: entry,
      pyRef: ref,
      requireCachedFile: !entry.isLocal,
      shouldAbort: userAlreadySwapped,
    );
    if (result.isService) {
      // R75：服务型冷启动自动拉起（激活链已启动服务并验活
      // 频道）。端口每次重选，必须用新端口 URL 重新登记
      // 直播构成，覆盖持久化构成里的旧端口地址，否则直播
      // 页拉的是上个进程的死端口。
      final prefs = await SharedPreferences.getInstance();
      SubscriptionManager(prefs).setEntryPyShape(entry.id, 'service');
      await LiveRegistry.instance.replaceForEntry(
        entryId: entry.id,
        entryName: entry.name,
        extract:
            LiveExtract(sources: <LiveSourceEntry>[result.liveSource!]),
        composition: SourceComposition(
          total: 0,
          py: 1,
          js: 0,
          live: 1,
          jar: 0,
          api: 0,
          other: 0,
          enabledNames: <String>[entry.name],
          fetchedAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      AppLogger.instance.info(
        '冷启动恢复成功[stage=py-service]：${entry.id} '
        '服务已拉起 channels=${result.channelCount} '
        'playlist=${result.liveSource!.url}',
        screen: '启动',
        operation: 'restoreSource',
      );
    } else {
      AppLogger.instance.info(
        '冷启动恢复成功[stage=python]：${entry.id} '
        '站点 ${result.site!.key}（${result.site!.name}）',
        screen: '启动',
        operation: 'restoreSource',
      );
    }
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

/// R104：分享/「打开方式」文件导入接线。原生把文件复制进
/// 沙盒 shared-inbox 后：热启动经 document_picker channel
/// 推送 sharedFiles；冷启动 Dart handler 未注册时暂存队列，
/// 这里注册 handler 后再 getPendingSharedFiles 拉取，两路
/// 按 path 去重合并导入。导入走 LocalSourceImporter 现有
/// 归并/注册链（py/js/html/json/zip/m3u 直播），结果 toast
/// 明示成功/判重/失败，绝不静默。重复分享同一文件由导入
/// md5 判重跳过并提示，不崩、不重复建卡。
final Set<String> _sharedImportSeenPaths = <String>{};
bool _sharedImportBusy = false;
final List<({String name, String path})> _sharedImportQueue =
    <({String name, String path})>[];

List<({String name, String path})> _parseSharedFiles(dynamic raw) {
  final files = <({String name, String path})>[];
  if (raw is List) {
    for (final item in raw) {
      if (item is Map) {
        final name = (item['name'] ?? '').toString();
        final path = (item['path'] ?? '').toString();
        if (name.isNotEmpty &&
            path.isNotEmpty &&
            _sharedImportSeenPaths.add(path)) {
          files.add((name: name, path: path));
        }
      }
    }
  }
  return files;
}

Future<void> _handleSharedFiles(
    List<({String name, String path})> files) async {
  if (files.isEmpty) return;
  _sharedImportQueue.addAll(files);
  if (_sharedImportBusy) return;
  _sharedImportBusy = true;
  try {
    while (_sharedImportQueue.isNotEmpty) {
      final batch = List<({String name, String path})>.of(_sharedImportQueue);
      _sharedImportQueue.clear();
      try {
        final prefs = await SharedPreferences.getInstance();
        final result = await LocalSourceImporter.importSharedFiles(
          manager: SubscriptionManager(prefs),
          files: batch,
        );
        final parts = <String>[
          if (result.added.length == 1)
            '已导入「${result.added.first.name}」，去资源页点卡片即可使用'
          else if (result.added.isNotEmpty)
            '已导入 ${result.added.length} 条本地源，去资源页点卡片即可使用',
          if (result.pendingConfigEntry != null)
            '该 JS 源未配伴生 config，如需配对请在资源页导入时选择',
          ...result.notes,
        ];
        _toastSharedImport(
          parts.isEmpty ? '导入未完成[stage=import-shared]：没有可导入的文件' : parts.join('；'),
          isError: result.added.isEmpty,
        );
      } catch (e) {
        AppLogger.instance.error(
          '分享文件导入失败[stage=import-shared]: $e',
          screen: '订阅',
          operation: 'localImport',
        );
        _toastSharedImport('导入失败[stage=import-shared]：$e', isError: true);
      }
    }
  } finally {
    _sharedImportBusy = false;
  }
}

/// toast 挂根 messenger；首帧未就绪（冷启动极早期）时短暂
/// 重试等 context，不丢提示。
void _toastSharedImport(String message, {required bool isError}) {
  final context = rootMessengerKey.currentContext;
  if (context != null) {
    showAppToast(context, message, isError: isError);
    return;
  }
  Future<void>.delayed(const Duration(milliseconds: 800), () {
    final retryContext = rootMessengerKey.currentContext;
    if (retryContext != null) {
      showAppToast(retryContext, message, isError: isError);
    }
  });
}

void _wireSharedFileImport() {
  final channel = LocalSourceImporter.documentPickerChannel;
  channel.setMethodCallHandler((call) async {
    if (call.method == 'sharedFiles') {
      await _handleSharedFiles(_parseSharedFiles(call.arguments));
    }
    return null;
  });
  // 冷启动暂存拉取（热启动推送已处理过的 path 在
  // _parseSharedFiles 按 path 去重，不重复导入）。
  unawaited(() async {
    try {
      final raw =
          await channel.invokeMethod<dynamic>('getPendingSharedFiles');
      await _handleSharedFiles(_parseSharedFiles(raw));
    } catch (e) {
      AppLogger.instance.warn(
        '分享暂存拉取失败[stage=import-shared-pending]: $e',
        screen: '订阅',
        operation: 'localImport',
      );
    }
  }());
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
    // R166：图片内存缓存封顶。默认上限约 100MB/1000 张，
    // 海报大图 + 搜索结果 + 资源页毛玻璃叠加时内存峰值高，
    // 2026-12-28 10:46 真机无日志闪退（重启 boot）疑似
    // 系统内存回收。封顶 48MB/300 张，超限自动淘汰旧图。
    PaintingBinding.instance.imageCache.maximumSizeBytes = 48 << 20;
    PaintingBinding.instance.imageCache.maximumSize = 300;
  });

  // R64：日志会话落盘——main() 内尽早初始化（binding 之后、其余
  // 启动阶段之前），之后所有启动日志（含冷启动恢复）都写入本次
  // 会话文件 ApplicationSupport/logs/<启动时间>.txt；init 之前已
  // 产生的日志由 AppLogger 内部缓存并在 init 时刷入文件，不丢。
  // init 内部已 try/catch：落盘失败只记内存，绝不阻塞启动。
  await guard.run(
      'AppLogger.initSession', () => AppLogger.instance.initSession());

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
            // R55：构成快照（JS 引擎源口径与 _finishSwap 一致），
            // 冷启动 loadFirst 恢复的源也有构成缓存保底胶囊。
            composition: SourceComposition(
              total: snapshot.sites.length,
              py: 0,
              js: snapshot.sites.length,
              live: snapshot.liveExtract.sources.length,
              jar: 0,
              api: 0,
              other: 0,
              jarLive: snapshot.liveExtract.jarLiveCount,
              enabledNames:
                  snapshot.sites.map((s) => s.name).take(100).toList(),
              fetchedAt: DateTime.now().millisecondsSinceEpoch,
            ),
          );
        }());
      }
    });
  });

  // 引擎事件流（L02），早于 runApp 建立监听。
  guard.runSync('CatBridge.initEventStream', () {
    // R44：Swift 流式代理的脱敏日志（stage=proxy*）进 Dart
    // 日志页；回调注入避开 app_logger <-> cat_bridge 循环 import。
    // R70：先过分片 404 熔断计数（读原行，AppLogger 限频之前），
    // 再记日志（见 proxy_segment_monitor.dart）。
    CatBridge.instance.onPlayLog = (line) {
      ProxySegmentMonitor.noteProxyLine(line);
      AppLogger.instance.info(line, screen: '播放', operation: 'proxy');
    };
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
  // R73：弹幕源与默认显示弹幕（SharedPreferences）在首帧前加载完成，
  // 设置页个数/播放页默认开关直接读单例；load() 内部 try/catch。
  await guard.run('DanmuStore.load', () => DanmuStore.instance.load());
  // R74：视频页弹幕面板设置（自动匹配/不透明度/字号等）
  // 同样首帧前加载，播放页弹幕层直接读单例。
  await guard.run(
      'DanmuSettings.load', () => DanmuSettings.instance.load());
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
  // R126：独立服务列表恢复（只恢复列表不自动启动，保存后
  // 保持关闭由用户启动）；load 内部 try/catch。
  await guard.run(
      'ServiceRegistry.load', () => ServiceRegistry.instance.load());
  // R55：首帧前校验直播构成所属条目与持久化 active 条目一致，
  // 不一致整体失效清空——首页直播胶囊不误显旧源直播（恢复链
  // 里还会再兜底校验一次）。读不到 active 时不清空（宁可保留
  // 构成等恢复链判定，不误删）。
  await guard.run('LiveRegistry.validate', () async {
    final prefs = await SharedPreferences.getInstance();
    final activeId = SubscriptionManager(prefs).active?.id ?? '';
    if (activeId.isNotEmpty) {
      await LiveRegistry.instance.invalidateIfMismatch(activeId);
    }
  });
  // R65：retained 猫源池冷启动恢复（SharedPreferences，见
  // store.dart）——杀进程后直接进 HTML 源，点盘搜结果仍有
  // 候选解析站。只恢复池子不恢复 sites（搜索池仍为空），
  // load() 内部已 try/catch，读不到只留空，绝不阻塞启动。
  await guard.run('Store.restoreLastCatSites', () async {
    final s = store;
    if (s == null) return;
    final count = await s.restoreLastCatSites();
    if (count > 0) {
      AppLogger.instance.info(
        'retained 猫源池已恢复[stage=store-restore] sites=$count '
        'srcId=${s.lastCatSourceId}',
        screen: '启动',
        operation: 'restoreSource',
      );
    }
  });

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
  // R104：分享/「打开方式」文件导入监听（冷启动暂存拉取 +
  // 热启动推送），runApp 后接线不阻塞首帧。
  _wireSharedFileImport();
  // 远程日志上报：runApp 之后 fire-and-forget，绝不阻塞首帧与触控。
  unawaited(LogReporter.instance.start());
  // 冷启动恢复上次 active 源（v64-R9）：runApp 之后 fire-and-forget，
  // 不阻塞首帧；sourceChanged 监听已就绪，恢复成功会自动填充 sites。
  unawaited(_restoreLastActiveSource());
}
