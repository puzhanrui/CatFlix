import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import '../../api/python_spider_client.dart';
import '../../core/app_toast.dart';
import '../../core/config/app_config.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/live_source.dart';
import '../../core/models/site.dart';
import '../../data/live_registry.dart';
import '../../data/local_source_store.dart';
import '../../data/match_collector.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import '../../data/subscription_script_cache.dart';
import '../../engine/python_bridge.dart';
import '../../engine/python_source_activation.dart';
import '../../engine/runtime.dart';
import '../../engine/source_manager.dart';
import '../../engine/subset_js_deployer.dart';

/// 切源成功提示（对标 biecuile 资源页底部的黑药丸「已切换到 唐三」）。
/// R41 版是 floating SnackBar + 左右各 24pt margin，真机上几乎通栏
/// 成一条宽黑框，用户明确不要；R42 起走全 App 统一的 [showAppToast]
/// （贴合文字宽度的小黑 pill，见 lib/core/app_toast.dart），本函数
/// 只保留切源文案的薄封装。缓存命中信息只留日志（见 _tryCachedSwap
/// 的 stage=cache-hit 日志），不进 UI 文案。
/// 调用位置必须在弹层 pop 之前（见 source_switch_sheet.dart 的注释）：
/// sheet 自身 context 一旦 pop 即失活；根 ScaffoldMessenger 会让提示
/// 在弹层关闭后仍留满时长。
void showSourceSwitchedToast(BuildContext context, String name) {
  showAppToast(context, '已切换到 $name');
}

/// 换源全链（Y05）：下载 md5→校验→部署→SourceManager.swap（含最小回滚）。
///
/// R35修正：从 SourcesPage 整段移出、一字未改逻辑——首页「切换资源」
/// 弹层（source_switch_sheet.dart）与「资源」Tab 共用同一条链：
/// 同一 stage 标签、同一回滚语义、同一成功标记（订阅侧与 Store 侧
/// 同时标 active）。调用方只负责自己的转圈 UI（卡片转圈 / 弹层行
/// 内转圈），换源本体永远走这里，绝不各自复制一份。
///
/// R38 合并：抽链时丢了用户 R36/R37 的 config 伴生供应侧
/// （_tryFetchSourceConfig + configBytes 全链路），本版补回
/// （见 [_tryFetchSourceConfig]、[_finishSwap]）；另加 O1 缓存短路
/// 与 O2 三路并发（见 [swap]、[_swapToJsonConfig] 内注释）。
///
/// 唯一与旧版不同的三处（均为调用方适配，不改链行为）：
/// 1. `mounted` 改为 `context.mounted`：调用方传自己的 BuildContext，
///    弹层/页面中途被关掉时只跳过 SnackBar，不中断已在跑的换源；
/// 2. 返回 bool：true = 换源成功（调用方据此关弹层），false = 失败
///    或重复点击被忽略（调用方保持现状，SnackBar 已由本链弹出）；
/// 3. `_swapping` 锁是本实例的（每调用方一个实例，与旧版「每页一个
///    _swapping」一致）；跨页并发仍由 SourceManager.isSwapping 兜底。
///
/// R81 非模态换源：旧版资源页全页黑幕遮罩 + 卡片/菜单全禁用、媒体页
/// 弹层 PopScope 锁死关闭，用户原话「有圈在的时候不能进行任何操作」。
/// 现改为共享静态队列（每页一个实例，队列必须是静态的才能跨页）：
/// - 同时只跑一个换源（串行，绝不双开引擎；SourceManager 内部事务链
///   仍是第二道串行保证）；
/// - 进行中点别的源 = 进入单排队位，当前完成后自动接着切；再点第三
///   个源覆盖排队位（被覆盖的排队请求取消、其 Future 以 false 完成）；
/// - 再点排队中的源 = 取消排队；点正在切换的源 = 忽略并提示；
/// - 正在跑的换源不可取消（下载/引擎事务无中止通道，不假装能取消）。
/// 页面只读 [runningEntryId]/[queuedEntryId]/[runningStageLabel] 画
/// 卡内转圈与阶段文案，监听 [swapStateRevision] 刷新；切 tab / 关弹层
/// 不影响换源提交（见 [_finishSwap] 的 R81 修正）。
/// R140：换源失败提示说人话——原始引擎错误串（如正则解析
/// 英文报错）对用户没意义，翻译成原因类别；日志仍记原文。
String _friendlySwapError(String raw) {
  if (raw.contains('Invalid regular expression')) {
    return '源脚本与引擎不兼容（正则语法），已尝试兼容处理仍失败';
  }
  if (raw.contains('HandshakeException') ||
      raw.contains('CERTIFICATE') ||
      raw.contains('TlsException')) {
    return '源站证书/加密连接失败，检查网络或稍后再试';
  }
  if (raw.contains('TimeoutException') || raw.contains('超时')) {
    return '连接源站超时，源站太慢或网络不通';
  }
  if (raw.contains('SocketException') ||
      raw.contains('Connection refused') ||
      raw.contains('Failed host lookup')) {
    return '连不上源站，检查网络后重试';
  }
  return raw;
}

class SourceSwapper {
  SourceSwapper({required this.store}) : _cache = SubscriptionScriptCache();

  final Store? store;
  final SubscriptionScriptCache _cache;

  bool _swapping = false;

  /// R81：跨页共享的换源 UI 状态（静态，见类注释）。revision 每次
  /// 状态变化 +1，资源页/切换弹层监听后 setState 重画卡内进度。
  static final ValueNotifier<int> swapStateRevision = ValueNotifier<int>(0);
  static bool _swapRunning = false;
  static String? _runningEntryId;
  static String? _runningEntryName;
  static String? _runningStageLabel;
  static _PendingSwap? _pendingSwap;

  static bool get isSwapRunning => _swapRunning;
  static String? get runningEntryId => _runningEntryId;
  static String? get runningEntryName => _runningEntryName;
  static String? get runningStageLabel => _runningStageLabel;
  static String? get queuedEntryId => _pendingSwap?.entryId;
  static String? get queuedEntryName => _pendingSwap?.entryName;

  static void _bumpSwapState() => swapStateRevision.value++;

  /// R81：非模态队列 stage 日志（进入/排队/取消/忽略重复点）。
  static void _logSwapUi(String action, String detail) {
    AppLogger.instance.info(
      '换源非模态[stage=swap-ui-nonmodal] action=$action $detail',
      screen: '订阅',
      operation: 'swapUiNonmodal',
    );
  }

  /// R81：取消排队中的换源（再点排队卡、点当前源保持现状、删除
  /// 排队条目时调用）。只取消排队位，正在跑的换源不受影响。
  /// 返回被取消的源名，无排队或 id 不符返回 null。
  static String? cancelQueuedSwap(String entryId, {String reason = 'tap'}) {
    final pending = _pendingSwap;
    if (pending == null || pending.entryId != entryId) return null;
    _pendingSwap = null;
    _logSwapUi('cancel',
        'entryId=${pending.entryId} name=${pending.entryName} reason=$reason');
    if (!pending.completer.isCompleted) pending.completer.complete(false);
    _bumpSwapState();
    return pending.entryName;
  }

  /// R28 重写要点（逐项对应 R28 诊断）：
  /// 1. classify 已修 query/大小写，.md5/.js 不再误落 JSON 分支；
  /// 2. 期望 md5 走 SubscriptionScriptCache.extractMd5 归一化（小写），
  ///    大写 hex 的 .md5 文件不再必然 mismatch；
  /// 3. 用户直给 .md5 地址时，.md5 文件下载失败 = 校验链断裂，直接中止
  ///    （旧版静默跳过校验）；.js 地址的伴随 .md5 仍是尽力校验；
  /// 4. PY 源走独立登记流程（见 [_swapToPython]），失败原因直达提示。
  ///
  /// R30 追加（真机 R29 仍失败后的深挖，逐项对应 R30 说明）：
  /// 5. 下载超时从 detailTimeout(8s) 改为 sourceDownloadTimeout(30s)：
  ///    index.js 常达数 MB，慢源 8s 必断；
  /// 6. JSON 配置订阅新增 spider 部署路径（见 [_swapToJsonConfig]）：
  ///    配置里的 spider 若指向 JS（可带 ;md5; 校验段），提取后走与
  ///    .js/.md5 完全相同的部署链；无可用 spider 时明确报 config 阶段错误；
  /// 7. 全程阶段标签 stage（download/md5/cache/engine/deploy/load/
  ///    verify/config/python）：失败时 SnackBar 与 AppLogger 都带
  ///    「[stage=…]」，用户回传原文即可定位，不再只有一句笼统失败。
  /// R79：stage → 转圈旁阶段文案。资源页卡片与媒体页
  /// 「切换资源」弹层行共用（两处都走本链 onProgress）。
  static String progressLabelForStage(String stage) {
    switch (stage) {
      case 'cache':
        return '读取缓存…';
      case 'download':
        return '下载源脚本…';
      case 'md5':
        return '校验脚本…';
      case 'engine':
        return '启动引擎…';
      case 'deploy':
        return '部署源文件…';
      case 'config':
        return '读取配置…';
      case 'local':
        return '读取本地源…';
      case 'python':
        return '启动 Python 源…';
      case 'live':
        return '拉取直播列表…';
      case 'html':
        return '打开网页源…';
      default:
        return '切换中…';
    }
  }

  /// R81 非模态入口：空闲直接跑；忙时按类注释的队列语义排队 /
  /// 覆盖 / 取消 / 忽略，返回的 Future 在该请求真正跑完（或被
  /// 取消）时以结果完成，调用方 await 它不阻塞任何 UI 操作。
  Future<bool> swap(
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions, {
    // R79：阶段文案回调（转圈旁显示当前步骤）；不传则
    // 行为与旧版一致（冷启动恢复等无 UI 入口）。
    void Function(String)? onProgress,
  }) async {
    // R135 兜底：独立音乐资源（网页音乐/LX 音源）永不进
    // 换源链。各入口已分流，这里防未来新入口漏判把 LX
    // 脚本当猫源部署。
    if (entry.isStandaloneMusic) {
      _logSwapUi('ignore-standalone-music',
          'entryId=${entry.id} kind=${entry.effectiveKind.name}');
      return false;
    }
    if (_swapRunning) {
      // 点正在切换的源：忽略（不可取消，见类注释）。
      if (entry.id == _runningEntryId) {
        _logSwapUi('ignore-running',
            'entryId=${entry.id} name=${entry.name}');
        if (context.mounted) {
          showAppToast(context, '正在切换到「${entry.name}」，请稍候');
        }
        return false;
      }
      // 再点排队中的源：取消排队。
      if (entry.id == _pendingSwap?.entryId) {
        cancelQueuedSwap(entry.id);
        if (context.mounted) {
          showAppToast(context, '已取消排队切换到「${entry.name}」');
        }
        return false;
      }
      // 点别的源：进单排队位，覆盖此前排队的请求（后点覆盖）。
      final replaced = _pendingSwap;
      if (replaced != null) {
        _logSwapUi('cancel',
            'entryId=${replaced.entryId} name=${replaced.entryName} '
            'reason=replaced-by entryId=${entry.id} name=${entry.name}');
        if (!replaced.completer.isCompleted) {
          replaced.completer.complete(false);
        }
      }
      final completer = Completer<bool>();
      _pendingSwap = _PendingSwap(
        entryId: entry.id,
        entryName: entry.name,
        completer: completer,
        run: () async {
          try {
            final ok = await swap(context, entry, subscriptions,
                onProgress: onProgress);
            if (!completer.isCompleted) completer.complete(ok);
          } catch (_) {
            if (!completer.isCompleted) completer.complete(false);
          }
        },
      );
      _logSwapUi('queue',
          'entryId=${entry.id} name=${entry.name} '
          'runningEntryId=$_runningEntryId runningName=$_runningEntryName');
      _bumpSwapState();
      if (context.mounted) {
        showAppToast(context,
            '正在切换到「$_runningEntryName」，完成后自动切换到「${entry.name}」');
      }
      return completer.future;
    }
    return _runSwapNow(context, entry, subscriptions,
        onProgress: onProgress);
  }

  /// R81：占用串行槽位跑一次换源本体，跑完同步接力排队位
  /// （接力在 finally 内同步启动，槽位不出现空窗，不会双开）。
  Future<bool> _runSwapNow(
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions, {
    void Function(String)? onProgress,
  }) async {
    _swapRunning = true;
    _runningEntryId = entry.id;
    _runningEntryName = entry.name;
    _runningStageLabel = '切换中…';
    _logSwapUi('enter', 'entryId=${entry.id} name=${entry.name}');
    _bumpSwapState();
    try {
      return await _swapBody(context, entry, subscriptions,
          onProgress: (label) {
        if (_runningStageLabel != label) {
          _runningStageLabel = label;
          _bumpSwapState();
        }
        onProgress?.call(label);
      });
    } finally {
      _swapRunning = false;
      _runningEntryId = null;
      _runningEntryName = null;
      _runningStageLabel = null;
      final pending = _pendingSwap;
      _pendingSwap = null;
      _bumpSwapState();
      if (pending != null) {
        _logSwapUi('dequeue',
            'entryId=${pending.entryId} name=${pending.entryName}');
        unawaited(pending.run());
      }
    }
  }

  Future<bool> _swapBody(
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions, {
    void Function(String)? onProgress,
  }) async {
    // R81：串行由 swap() 的静态队列保证；SourceManager.isSwapping
    // 单独为真只可能是宿主自愈重载，下载阶段可与之并行、引擎事务
    // 仍由 manager 内部链串行，不再整单丢弃用户点选。
    _swapping = true;
    var stage = 'classify';
    final totalSw = Stopwatch()..start();
    // R79：setStage 同时驱动 stage 标签与 UI 阶段文案，
    // 下游各分支拿到的都是这一个闭包，文案全链一致。
    void setStage(String s) {
      stage = s;
      onProgress?.call(progressLabelForStage(s));
    }

    onProgress?.call(progressLabelForStage(stage));
    try {
      // R57：远程 HTML 网页源（显式 kind 或 .html/.htm
      // 地址）不跑 Node/PY 换源链，登记为当前源后媒体页
      // 整页显示网页。本地 HTML 走下方本地分支校验主副本
      // 后同样登记。
      if (!entry.isLocal && entry.isHtml) {
        setStage('html');
        return await _swapToHtml(context, entry, subscriptions);
      }
      // R47：本地导入源走本地分支（读主副本字节部署，不联网
      // 下载、不走缓存短路的远程 md5 探针）。
      if (entry.isLocal) {
        setStage('local');
        return await _swapLocal(context, entry, subscriptions, setStage);
      }
      final descriptor = SubscriptionDescriptor.classify(entry.address);

      if (descriptor.kind == SubscriptionKind.py) {
        setStage('python');
        return await _swapToPython(context, entry, descriptor, subscriptions);
      }
      // R54：m3u/txt 直播列表直加源，换源即登记为直播源。
      if (descriptor.kind == SubscriptionKind.live) {
        setStage('live');
        return await _swapToLive(context, entry, subscriptions);
      }
      if (descriptor.kind == SubscriptionKind.json) {
        setStage('config');
        return await _swapToJsonConfig(
            context, entry, descriptor, subscriptions, setStage);
      }

      // R38 O1：缓存短路——该地址之前换成功过，缓存里已有 md5 自证的字节，
      // 直接复用，跳过 JS 下载（deploy/load/verify 照常跑）。
      // R38 追加（用户要求「缓存要真的生效」）：短路先取一次远程 .md5
      // 文件（32 字节，6s 超时）再按该 md5 读缓存自证——服务端原地更新
      // 了 JS 时 md5 变化即命中失败，不会继续用旧字节（O1 初版 .js 订阅
      // 不比对服务端的陈旧 trade-off 由此消除）；远程 .md5 取不到时
      // js/md5 订阅都退回按地址读最新一份自证缓存（R124，旧版
      // .md5 订阅硬走完整链、远程 TLS 坏时有缓存也失败）。
      // 见 [_tryCachedSwap]。
      // R79：宿主已死闩锁时先快速判定——ensureReady 内只
      // 做 500ms /ping 复检（活着则解闩继续换源），仍死
      // 立即抛明确文案，不再先等远程 .md5 探针/下载才
      // 在引擎阶段失败（日志里重试 5 次每次 13–15s）。
      if (AppRuntime.instance.manager.hostDeadLatched) {
        setStage('engine');
        final ready = await AppRuntime.instance.bootstrap.ensureReady();
        if (ready == null &&
            AppRuntime.instance.manager.hostDeadLatched) {
          throw SourceManager.hostDeadMessage;
        }
      }
      setStage('cache');
      final cached = await _tryCachedSwap(
        context,
        entry,
        descriptor,
        subscriptions,
        setStage,
        onProgress: onProgress,
      );
      if (cached != null) return cached;

      setStage('download');
      final jsUrl = descriptor.jsUrl ?? entry.address;
      // R124：下载/md5 段失败先退回本地自证缓存（见
      // _tryCacheFallbackSwap），无缓存才把原错误抛给外层。
      // _finishSwap 不在此 try 内：部署/引擎失败换缓存字节
      // 重跑同一后半段没有意义。
      Uint8List bytes;
      String? expectedMd5;
      Uint8List? configBytes;
      try {
        // R38 O2：JS、.md5、伴生 config 三路并发取（只比较 md5 时才需要
        // JS 字节，取本身互不依赖）；三路取完再进 _finishSwap。最坏下载
        // 阶段 90s（30+30+30 串行）→ 30s（取最慢一路）。
        // R167：有本地缓存时下载短等 8s，超时退缓存（下方
        // catch），不再等满 30s（路也整链 36.8s 实测）。
        final hasLocalCache =
            await _cache.readEntry(entry.address) != null;
        final downloadTimeout = hasLocalCache
            ? AppConfig.sourceDownloadFastTimeout
            : AppConfig.sourceDownloadTimeout;
        final jsFuture = http
            .get(Uri.parse(jsUrl))
            .timeout(downloadTimeout);
        final md5Future = descriptor.md5Url != null
            ? _fetchMd5File(descriptor.md5Url!,
                timeout: downloadTimeout)
            : null;
        final configFuture = _tryFetchSourceConfig(jsUrl);
        final resp = await jsFuture;
        if (resp.statusCode != 200) {
          throw 'JS 脚本下载失败 HTTP ${resp.statusCode}';
        }
        bytes = Uint8List.fromList(resp.bodyBytes);

        if (md5Future != null) {
          setStage('md5');
          final md5Result = await md5Future;
          if (descriptor.kind == SubscriptionKind.md5) {
            // 直给 .md5 地址：校验文件拿不到/内容无效 = 本轮新字节
            // 不可信，抛错走下方缓存兜底（无缓存才中止换源）。
            if (!md5Result.ok) {
              throw 'MD5 校验文件下载失败${md5Result.statusCode != null ? ' HTTP ${md5Result.statusCode}' : '（网络错误）'}，已中止换源';
            }
            expectedMd5 = md5Result.md5;
            if (expectedMd5 == null) {
              throw 'MD5 校验文件内容无效（未找到 32 位 md5），已中止换源';
            }
          } else {
            // .js 的伴随 .md5 是尽力校验，失败不阻断。
            expectedMd5 = md5Result.md5;
          }
        }
        // 伴生 config 全程 fail-soft（见 _tryFetchSourceConfig），永不抛错。
        configBytes = await configFuture;
      } catch (e) {
        final fallback = await _tryCacheFallbackSwap(
            context, entry, subscriptions, setStage,
            reason: stage, onProgress: onProgress);
        if (fallback != null) {
          // R167：短等退缓存后后台把新版下载落缓存，下次
          // 换源直接命中新版，不再每轮短等+退旧版。
          if (descriptor.md5Url != null) {
            final local = await _cache.readEntry(entry.address);
            if (local != null) {
              _backgroundCacheUpdate(entry, descriptor,
                  _fetchMd5File(descriptor.md5Url!), local.md5);
            }
          }
          return fallback;
        }
        rethrow;
      }
      return await _finishSwap(context, entry, bytes, subscriptions,
          expectedMd5: expectedMd5,
          configBytes: configBytes,
          setStage: setStage,
          onProgress: onProgress);
    } catch (e) {
      // R81：非模态下用户可能已切 tab / 关弹层，失败日志照记、
      // 只跳过 toast（旧版 context 失活直接 return，连日志都吞）。
      AppLogger.instance.error('换源失败[stage=$stage]: $e',
          screen: '订阅', operation: 'swap');
      if (context.mounted) {
        showAppToast(
            context, '换源失败[$stage]，已保持当前源：${_friendlySwapError('$e')}',
            isError: true);
      }
      return false;
    } finally {
      _swapping = false;
      // R79：换源全链总耗时（点选到成功/失败提示），与
      // manager 的 swap-timing 分段日志对照读。
      AppLogger.instance.info(
        '阶段耗时[stage=swap-timing] swap-chain '
        '${totalSw.elapsedMilliseconds}ms entryId=${entry.id} stage=$stage',
        screen: '订阅',
        operation: 'swapTiming',
      );
    }
  }

  /// R30：JSON 配置订阅的 spider 部署路径。
  ///
  /// TVBox 形态的配置 JSON 顶层常带 `spider` 字段指向真正的 JS 猫源，
  /// 形态为 `<url>` 或 `<url>;md5;<hex>`（url 可为相对地址，按配置
  /// 地址 resolve）。R28 前这类订阅在换源时只有一句「不能直接换源」，
  /// 但用户手里大量猫源正是这形态。现提取 spider：
  /// - spider 是 .py → 转 [_swapToPython] 登记（resolved 后的地址）；
  /// - spider 是 .js / .js.md5 → 下载并按 ;md5; 段或伴随 .md5 校验，
  ///   之后与直给 .js/.md5 走同一条 [_finishSwap] 部署链；
  /// - 其余（jar spider、无 spider、顶层不是对象）→ 明确报 config
  ///   阶段错误并保持当前源，不假装成功。
  /// 注意：部署的是 spider JS 本身，其 /config 返回的站点为准；
  /// 配置 JSON 里 sites[] 各自独立 api 的形态不在此路径内（见说明）。
  Future<bool> _swapToJsonConfig(
    BuildContext? context,
    SubscriptionEntry entry,
    SubscriptionDescriptor descriptor,
    SubscriptionManager subscriptions,
    void Function(String) setStage, {
    bool Function()? shouldAbort,
  }) async {
    setStage('config');
    final configUrl = descriptor.jsonUrl ?? entry.address;
    // R140：配置 JSON 下载/解析失败时退回本地缓存构成
    // （此前这条链无兜底，远程挂了有缓存也换不过去）。
    // 缓存按订阅地址索引 spider 字节，站点以引擎 /config
    // 为准；直播构成提取随配置缺失而清空，不残留旧源。
    bool? configFallbackResult;
    final resp = await () async {
      try {
        final r = await http
            .get(Uri.parse(configUrl))
            .timeout(AppConfig.sourceDownloadTimeout);
        if (r.statusCode != 200) {
          throw '配置 JSON 下载失败 HTTP ${r.statusCode}';
        }
        return r;
      } catch (e) {
        configFallbackResult = await _tryCacheFallbackSwap(
            context, entry, subscriptions, setStage,
            reason: 'config-download', shouldAbort: shouldAbort);
        if (configFallbackResult != null) return null;
        rethrow;
      }
    }();
    if (resp == null) return configFallbackResult ?? false;
    Object? decoded;
    try {
      decoded = jsonDecode(resp.body);
    } catch (_) {
      // R54 内容嗅探：无 .m3u/.txt 后缀的直播列表地址添加时落
      // json 分支，内容确为频道列表则按直播源登记，不误报。
      if (looksLikeLivePlaylist(resp.body)) {
        setStage('live');
        return await _swapToLive(context, entry, subscriptions,
            prefetchedText: resp.body, shouldAbort: shouldAbort);
      }
      final fallback = await _tryCacheFallbackSwap(
          context, entry, subscriptions, setStage,
          reason: 'config-parse', shouldAbort: shouldAbort);
      if (fallback != null) return fallback;
      throw '配置内容不是合法 JSON';
    }
    if (decoded is! Map<String, dynamic>) {
      throw '配置 JSON 顶层不是对象（可能是订阅列表地址），无法从中提取 spider';
    }
    final spiderRaw = (decoded['spider'] ?? '').toString().trim();
    if (spiderRaw.isEmpty) {
      // R53：无 spider 时不再直接拒绝，先看 sites[] 有无可用子集。
      return await _activateConfigSubset(context, entry, subscriptions,
          setStage,
          configJson: decoded,
          configUrl: configUrl,
          spiderDesc: '无 spider',
          shouldAbort: shouldAbort);
    }
    return await _deploySpider(context, entry, subscriptions, setStage,
        spiderRaw: spiderRaw,
        configUrl: configUrl,
        configJson: decoded,
        shouldAbort: shouldAbort);
  }

  /// R47：spider 部署段（远程 JSON 配置与本地 JSON 配置共用，
  /// 从 _swapToJsonConfig 原样抽出，远程行为一字不变）。
  /// [configUrl] 非空 = 远程配置，spider 相对地址按它 resolve
  /// 后下载；[localBaseDir] 非空 = 本地配置，spider 相对路径
  /// resolve 到配置所在目录的兄弟文件直接读字节，spider 是
  /// http(s) 地址时仍走远程下载。
  Future<bool> _deploySpider(
    BuildContext? context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions,
    void Function(String) setStage, {
    required String spiderRaw,
    String? configUrl,
    String? localBaseDir,
    Map<String, dynamic>? configJson,
    bool Function()? shouldAbort,
  }) async {
    final segments = spiderRaw
        .split(';')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (segments.isEmpty) throw '配置 spider 字段为空';
    String? expectedMd5;
    for (var i = 0; i + 1 < segments.length; i++) {
      if (segments[i].toLowerCase() == 'md5') {
        expectedMd5 = SubscriptionScriptCache.extractMd5(segments[i + 1]);
      }
    }
    final first = segments.first;
    final isRemoteRef =
        first.startsWith('http://') || first.startsWith('https://');
    if (localBaseDir != null && !isRemoteRef) {
      return await _deployLocalSpider(context, entry, subscriptions, setStage,
          spiderRef: first,
          localBaseDir: localBaseDir,
          expectedMd5: expectedMd5,
          configJson: configJson,
          shouldAbort: shouldAbort);
    }
    final resolved = configUrl != null
        ? Uri.parse(configUrl).resolve(first).toString()
        : first;
    final spiderDesc = SubscriptionDescriptor.classify(resolved);
    if (spiderDesc.kind == SubscriptionKind.py) {
      setStage('python');
      return await _swapToPython(context, entry, spiderDesc, subscriptions,
          liveExtract: configJson == null
              ? null
              : extractLiveFromConfig(configJson, baseUrl: configUrl),
          shouldAbort: shouldAbort);
    }
    if (spiderDesc.kind != SubscriptionKind.js &&
        spiderDesc.kind != SubscriptionKind.md5) {
      // R53：spider 是 jar 等形态时不再整源拒绝，过滤 sites[]
      // 里 iOS 可跑的 PY 站启用，其余计数明示。
      if (configJson != null) {
        return await _activateConfigSubset(context, entry, subscriptions,
            setStage,
            configJson: configJson,
            configUrl: configUrl,
            spiderDesc: 'spider 为 jar 等形态',
            shouldAbort: shouldAbort);
      }
      throw '配置 spider 不是 JS 地址，暂不支持（jar 等形态）';
    }
    // R55 冷启动恢复（shouldAbort 非空即无 UI 恢复入口）：JS
    // spider 先走现有脚本缓存链——上次换源成功时 _finishSwap
    // 已按 entry.address（配置地址）落盘 spider 字节，命中即
    // 复用不联网；;md5; 段给了期望 md5 时缓存字节必须自证
    // 一致才用，不一致视为服务端已更新、落回下方联网下载。
    // 手动换源（shouldAbort 为空）行为不变，仍重新下载 spider。
    if (shouldAbort != null) {
      final cachedBytes = await _cache.read(entry.address);
      if (cachedBytes != null && cachedBytes.isNotEmpty) {
        final cachedMd5 = SubscriptionScriptCache.md5Hex(cachedBytes);
        if (expectedMd5 == null || expectedMd5 == cachedMd5) {
          final cachedConfig = await _cache.readConfig(cachedMd5);
          AppLogger.instance.info(
            '冷启动恢复 JS spider 缓存命中[stage=cache-hit] '
            'entryId=${entry.id} md5=$cachedMd5，跳过 spider 下载',
            screen: '启动',
            operation: 'restoreSource',
          );
          return await _finishSwap(context, entry, cachedBytes, subscriptions,
              expectedMd5: cachedMd5,
              configBytes: cachedConfig,
              setStage: setStage,
              shouldAbort: shouldAbort,
              configLiveExtract: configJson == null
                  ? null
                  : extractLiveFromConfig(configJson, baseUrl: configUrl));
        }
        AppLogger.instance.info(
          '冷启动恢复 JS spider 缓存 md5 与配置期望不一致'
          '[stage=cache-miss] entryId=${entry.id}，联网重新下载',
          screen: '启动',
          operation: 'restoreSource',
        );
      }
    }
    setStage('download');
    final jsUrl = spiderDesc.jsUrl ?? resolved;
    // R124：与订阅主路径同规，下载/md5 段失败退回按
    // entry.address 落盘的本地自证缓存，无缓存才抛原错误。
    Uint8List bytes;
    Uint8List? configBytes;
    var failStage = 'download';
    try {
      // R38 O2：spider JS、伴随 .md5、伴生 config 三路并发（与主路径同理）；
      // ;md5; 段已给期望 md5 时不再取 .md5 文件。
      final jsFuture = http
          .get(Uri.parse(jsUrl))
          .timeout(AppConfig.sourceDownloadTimeout);
      final md5Future = (expectedMd5 == null && spiderDesc.md5Url != null)
          ? _fetchMd5File(spiderDesc.md5Url!)
          : null;
      final configFuture = _tryFetchSourceConfig(jsUrl);
      final jsResp = await jsFuture;
      if (jsResp.statusCode != 200) {
        throw 'spider JS 下载失败 HTTP ${jsResp.statusCode}';
      }
      bytes = Uint8List.fromList(jsResp.bodyBytes);
      if (md5Future != null) {
        failStage = 'md5';
        setStage('md5');
        final md5Result = await md5Future;
        if (spiderDesc.kind == SubscriptionKind.md5) {
          // spider 直给 .md5：与订阅直给 .md5 同规，本轮新字节
          // 不可信则抛错走缓存兜底（无缓存才中止）。
          if (!md5Result.ok) {
            throw 'spider 的 MD5 校验文件下载失败${md5Result.statusCode != null ? ' HTTP ${md5Result.statusCode}' : '（网络错误）'}，已中止换源';
          }
          expectedMd5 = md5Result.md5;
          if (expectedMd5 == null) {
            throw 'spider 的 MD5 校验文件内容无效（未找到 32 位 md5），已中止换源';
          }
        } else {
          // .js 的伴随 .md5 是尽力校验，失败不阻断（与订阅主路径一致）。
          expectedMd5 = md5Result.md5;
        }
      }
      // 伴生 config 全程 fail-soft（见 _tryFetchSourceConfig），永不抛错。
      configBytes = await configFuture;
    } catch (e) {
      final fallback = await _tryCacheFallbackSwap(
          context, entry, subscriptions, setStage,
          reason: 'spider-$failStage',
          shouldAbort: shouldAbort,
          configLiveExtract: configJson == null
              ? null
              : extractLiveFromConfig(configJson, baseUrl: configUrl));
      if (fallback != null) return fallback;
      rethrow;
    }
    return await _finishSwap(context, entry, bytes, subscriptions,
        expectedMd5: expectedMd5,
        configBytes: configBytes,
        setStage: setStage,
        shouldAbort: shouldAbort,
        // R54：TVBox 配置里的 lives 随 spider 部署一并登记。
        configLiveExtract: configJson == null
            ? null
            : extractLiveFromConfig(configJson, baseUrl: configUrl));
  }

  /// R47：本地导入源换源。读主副本（localsources/<id>/）部署，
  /// 不联网下载 JS 本体：
  /// - js：读入口字节 + 同目录伴生 config + .md5 校验文件，
  ///   走 [_finishSwap]（scriptcache 以合成 address 落盘，
  ///   冷启动恢复靠它，与远程 JS 同路径）；
  /// - json：读本地配置，spider 相对路径 resolve 到兄弟文件、
  ///   远程 spider 走既有下载（见 [_deploySpider]）；
  /// - py：本地绝对路径走既有 PY 路（Site.api 为本地路径，
  ///   PyFileStore 对非 http 字符串原样当路径）。
  /// 文件丢失/损坏抛带 stage=local 的真实错误，保持当前源。
  Future<bool> _swapLocal(
    BuildContext? context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions,
    void Function(String) setStage, {
    bool Function()? shouldAbort,
  }) async {
    setStage('local');
    AppLogger.instance.info(
      '本地源换源开始[stage=local] name=${entry.name} '
      'kind=${entry.localKind} address=${entry.address}',
      screen: '订阅',
      operation: 'swap',
    );
    final rel = LocalSourceStore.entryRelPath(entry);
    if (rel == null) {
      throw '本地源入口路径损坏（${entry.address}），请删除后重新导入';
    }
    final dirAbs = await LocalSourceStore.entryDirAbs(entry);
    final file = File('$dirAbs/$rel');
    if (!await file.exists()) {
      throw '本地源文件不存在（可能已被清理），请删除后重新导入';
    }
    // R57：本地 HTML（localKind 或显式 kind 任一判 html，
    // 与 effectiveKind 同口径）主副本已在上方校验存在；
    // 非空校验后登记为当前源，媒体页 loadFile 整页显示。
    if (entry.isHtml) {
      if (await file.length() == 0) {
        throw '本地 HTML 文件是空的，请删除后重新导入';
      }
      setStage('html');
      return await _swapToHtml(context, entry, subscriptions,
          shouldAbort: shouldAbort);
    }
    switch (entry.localKind) {
      case 'live':
        // R104：本地直播列表文件，列表源指向主副本绝对路径
        // （LiveRegistry.fetchChannels 对非 http 路径读文件，
        // 与本地配置兄弟列表文件同一路径），其余登记语义与
        // m3u URL 直给源一致。
        setStage('live');
        return await _swapToLive(context, entry, subscriptions,
            sourceUrl: file.path, shouldAbort: shouldAbort);
      case 'js':
        final bytes = await file.readAsBytes();
        if (bytes.isEmpty) throw '本地 JS 文件是空的，请删除后重新导入';
        final expectedMd5 = await _readLocalMd5(file.path);
        final configBytes = await _readSiblingConfig(file.path);
        return await _finishSwap(context, entry, bytes, subscriptions,
            expectedMd5: expectedMd5,
            configBytes: configBytes,
            setStage: setStage,
            shouldAbort: shouldAbort);
      case 'py':
        setStage('python');
        return await _swapToPython(
          context,
          entry,
          SubscriptionDescriptor(
              kind: SubscriptionKind.py, pyUrl: file.path),
          subscriptions,
          shouldAbort: shouldAbort,
        );
      case 'json':
        setStage('config');
        Object? decoded;
        try {
          decoded = jsonDecode(await file.readAsString());
        } catch (_) {
          throw '本地配置内容不是合法 JSON';
        }
        if (decoded is! Map<String, dynamic>) {
          throw '本地配置 JSON 顶层不是对象，无法从中提取 spider';
        }
        final spiderRaw = (decoded['spider'] ?? '').toString().trim();
        if (spiderRaw.isEmpty) {
          return await _activateConfigSubset(context, entry, subscriptions,
              setStage,
              configJson: decoded,
              localBaseDir: file.parent.path,
              spiderDesc: '无 spider',
              shouldAbort: shouldAbort);
        }
        return await _deploySpider(context, entry, subscriptions, setStage,
            spiderRaw: spiderRaw,
            localBaseDir: file.parent.path,
            configJson: decoded,
            shouldAbort: shouldAbort);
      default:
        throw '本地源类型未知（${entry.localKind}），请删除后重新导入';
    }
  }

  /// R47：本地配置的 spider 兄弟文件部署（相对路径已在
  /// [_deploySpider] 分流到这里）。路径穿越拒绝；.py 转 PY 路，
  /// .js/.md5 读字节 + 伴生 config 走 [_finishSwap]。
  Future<bool> _deployLocalSpider(
    BuildContext? context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions,
    void Function(String) setStage, {
    required String spiderRef,
    required String localBaseDir,
    String? expectedMd5,
    Map<String, dynamic>? configJson,
    bool Function()? shouldAbort,
  }) async {
    setStage('local');
    var rel = spiderRef.replaceAll('\\', '/');
    while (rel.startsWith('./')) {
      rel = rel.substring(2);
    }
    if (rel.isEmpty ||
        rel.startsWith('/') ||
        rel.split('/').any((seg) => seg == '..' || seg == '.' || seg.isEmpty)) {
      throw '本地配置 spider 路径不安全：$spiderRef';
    }
    final absPath = '$localBaseDir/$rel';
    final descriptor = SubscriptionDescriptor.classify(absPath);
    if (descriptor.kind == SubscriptionKind.py) {
      if (!await File(absPath).exists()) {
        throw '本地配置 spider 文件不存在：$rel（导入时未带上该文件）';
      }
      setStage('python');
      return await _swapToPython(
        context,
        entry,
        SubscriptionDescriptor(kind: SubscriptionKind.py, pyUrl: absPath),
        subscriptions,
        liveExtract: configJson == null
            ? null
            : extractLiveFromConfig(configJson, localBaseDir: localBaseDir),
        shouldAbort: shouldAbort,
      );
    }
    if (descriptor.kind != SubscriptionKind.js &&
        descriptor.kind != SubscriptionKind.md5) {
      if (configJson != null) {
        return await _activateConfigSubset(context, entry, subscriptions,
            setStage,
            configJson: configJson,
            localBaseDir: localBaseDir,
            spiderDesc: 'spider 为 jar 等形态',
            shouldAbort: shouldAbort);
      }
      throw '本地配置 spider 不是 JS 文件（$rel），暂不支持（jar 等形态）';
    }
    final jsPath = descriptor.kind == SubscriptionKind.md5
        ? absPath.substring(0, absPath.length - 4)
        : absPath;
    final jsFile = File(jsPath);
    if (!await jsFile.exists()) {
      throw '本地配置 spider 文件不存在：$rel（导入时未带上该文件）';
    }
    final bytes = await jsFile.readAsBytes();
    if (bytes.isEmpty) throw '本地配置 spider 文件是空的：$rel';
    expectedMd5 ??= await _readLocalMd5(jsPath,
        md5Required: descriptor.kind == SubscriptionKind.md5);
    final configBytes = await _readSiblingConfig(jsPath);
    return await _finishSwap(context, entry, bytes, subscriptions,
        expectedMd5: expectedMd5,
        configBytes: configBytes,
        setStage: setStage,
        shouldAbort: shouldAbort,
        configLiveExtract: configJson == null
            ? null
            : extractLiveFromConfig(configJson, localBaseDir: localBaseDir));
  }

  /// R47：读本地 JS 的 .md5 校验文件（<js>.md5，或 index.js 的
  /// index.md5）。无文件返回 null（尽力校验，与远程 .js 一致）；
  /// [md5Required] 时文件缺失/内容无效直接抛错（spider 直给
  /// .md5 时校验链断裂，与远程同规）。
  Future<String?> _readLocalMd5(String jsPath,
      {bool md5Required = false}) async {
    final candidates = <String>['$jsPath.md5'];
    if (jsPath.toLowerCase().endsWith('/index.js')) {
      candidates.add('${jsPath.substring(0, jsPath.length - 3)}.md5');
    }
    for (final path in candidates) {
      final file = File(path);
      if (!await file.exists()) continue;
      final md5 = SubscriptionScriptCache.extractMd5(
          await file.readAsString());
      if (md5 == null && md5Required) {
        throw '本地 MD5 校验文件内容无效（未找到 32 位 md5），已中止换源';
      }
      return md5;
    }
    if (md5Required) {
      throw '本地 MD5 校验文件不存在，已中止换源';
    }
    return null;
  }

  /// R47：读本地 JS 同目录伴生 config（index.config.js 优先，
  /// 其次 <名>.config.js）。无伴生返回 null，fail-soft 与远程
  /// [_tryFetchSourceConfig] 一致。
  Future<Uint8List?> _readSiblingConfig(String jsPath) async {
    final dir = File(jsPath).parent.path;
    final candidates = <String>['$dir/index.config.js'];
    if (jsPath.toLowerCase().endsWith('.js')) {
      candidates
          .add('${jsPath.substring(0, jsPath.length - 3)}.config.js');
    }
    for (final path in candidates) {
      try {
        final file = File(path);
        if (!await file.exists()) continue;
        final bytes = await file.readAsBytes();
        if (bytes.isNotEmpty) return bytes;
      } catch (_) {}
    }
    return null;
  }

  /// 换源后半段（JS 路径共用）：缓存落盘 → 引擎就绪 → SourceManager.swap。
  ///
  /// 成功才标 active（订阅侧与 Store 侧同时），失败一律不标——保证
  /// 「当前使用」标记永远与实际部署的源一致（R30 一致性要求）。
  /// SourceManager 返回的 error 已带 deploy/load/verify 阶段前缀，
  /// 这里原样透出并记日志（旧版此分支不记日志，日志中心查不到）。
  Future<bool> _finishSwap(
    BuildContext? context,
    SubscriptionEntry entry,
    Uint8List bytes,
    SubscriptionManager subscriptions, {
    String? expectedMd5,
    Uint8List? configBytes,
    void Function(String)? setStage,
    LiveExtract? configLiveExtract,
    bool Function()? shouldAbort,
    // R79：manager 内部阶段文案（部署/启动/拉取站点）回调；
    // 与 setStage 的粗阶段文案互补，manager 文案更细、优先显示。
    void Function(String)? onProgress,
    // R79：调用方已自证的字节 md5（缓存命中），store 不重算。
    String? knownMd5,
    // R41：cacheHit 参数已删——成功提示不再区分缓存命中与否（统一黑药丸
    // 「已切换到 X」）；缓存命中只留日志（见 _tryCachedSwap 的
    // stage=cache-hit 日志）。
  }) async {
    setStage?.call('engine');
    // R79：缓存落盘与引擎就绪互不依赖，并行跑——旧版串行
    // store（md5 + 写文件 + 索引）后才探活/启动引擎，命中
    // 路径白等一段 IO。ensureReady 永不抛错（失败回 null），
    // store 抛错时它仍在后台跑完，无未处理异常。
    // 校验后落盘（Y02：坏数据不落盘）。md5 mismatch 在此抛错。
    // R38 合并（用户 R36/R37 修复，供应侧）：伴存 index.config.js，
    // 冷启动恢复时按同一 md5 读出；R36 抽链时丢了这一路，R38 补回。
    final finishSw = Stopwatch()..start();
    final storeFuture = _cache.store(
        data: bytes,
        address: entry.address,
        expectedMd5: expectedMd5,
        configBytes: configBytes,
        knownMd5: knownMd5);
    // 首次换源前启动引擎（H05：仅此刻触碰 Node，非启动期）。
    final readyFuture = AppRuntime.instance.bootstrap.ensureReady();
    await storeFuture;
    final ready = await readyFuture;
    AppLogger.instance.info(
      '阶段耗时[stage=swap-timing] finish-store-engine '
      '${finishSw.elapsedMilliseconds}ms entryId=${entry.id} '
      'ready=${ready != null}',
      screen: '订阅',
      operation: 'swapTiming',
    );
    if (ready == null) {
      // R79：宿主已死闩锁时文案直说杀 App 重开，不再给
      // 「详情见日志」让用户反复点换源重试。
      if (AppRuntime.instance.manager.hostDeadLatched) {
        throw SourceManager.hostDeadMessage;
      }
      throw '引擎启动失败（Node 宿主未就绪，详情见日志中心 bootstrap 条目）';
    }

    // R55：冷启动恢复提交前判定——下载/缓存落盘期间用户已手动
    // 换源则中止，绝不覆盖用户选择（缓存已落盘无害，下次可用）。
    if (shouldAbort != null && shouldAbort()) {
      throw '用户已手动换源，跳过冷启动恢复[stage=restore-abort]';
    }
    setStage?.call('deploy');
    final manager = AppRuntime.instance.manager;
    // R38 合并：把伴生 config 作为 start(config) 入参传给引擎，
    // 修 smdl 缺 config 崩溃（用户 R36/R37 修复，供应侧）。
    final result = await manager.swap(entry.id, bytes,
        configBytes: configBytes, onProgress: onProgress);
    // R81：引擎已切到新源就必须提交标记，context 是否还活着只
    // 决定弹不弹 toast。旧版此处 context 失活（关弹层/切 tab，
    // 资源页切 tab 即重建、context 必失活）直接 return false：
    // 引擎已换、active 标记没跟上，正是弹层 PopScope 锁关闭与
    // 资源页全页遮罩存在的根源。PY/直播/HTML/子集分支早已是
    // 「先提交、toast 看 mounted」，本分支对齐。
    if (result.ok) {
      subscriptions.setActive(entry.id);
      AppRuntime.instance.store.setActiveSource(entry.id);
      // R41：名字直接同步进 Store（entry.name 是本次换源已知值，不读
      // prefs）。旧链路只靠 main.dart 的 _wireActiveSourceName 在
      // manager.swap 的 _changed 事件里重读 prefs，但该事件在
      // setActive 落盘之前就发出，读到的是旧源名，药丸从此卡住；
      // 且之后再无第二次同步。见 R41 说明 §1。
      AppRuntime.instance.store.setActiveSourceName(entry.name);
      // R31：把本次部署成功的站点计数记回条目（manager.sites 在
      // swap 返回前已同步更新），卡片可显示站点数 / 可搜索数。
      _recordSiteCounts(subscriptions, entry.id, manager.sites);
      // R54：直播构成整体替换——TVBox 配置提取优先，JS /config
      // 提取兜底；两者皆无则清空，绝不残留上一个源的直播入口。
      // R55：构成快照一并落盘（JS 引擎源：站点全为 JS 站，
      // live 为最终直播构成数；jar/api/other 无从得知记 0，
      // 不编造分类）。
      final liveExtract =
          _mergeLiveExtract(configLiveExtract, manager.liveExtract);
      await LiveRegistry.instance.replaceForEntry(
        entryId: entry.id,
        entryName: entry.name,
        extract: liveExtract,
        composition: SourceComposition(
          total: manager.sites.length,
          py: 0,
          js: manager.sites.length,
          live: liveExtract.sources.length,
          jar: 0,
          api: 0,
          other: 0,
          jarLive: liveExtract.jarLiveCount,
          enabledNames: _capNames(manager.sites.map((s) => s.name)),
          fetchedAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      // R41：成功提示改成 biecuile 黑药丸（见 showSourceSwitchedToast）；
      // 缓存命中只留日志（_tryCachedSwap 的 stage=cache-hit 日志不动）。
      // R55：无 UI 恢复（context 为空）不弹提示，只留日志。
      // R81：await 构成替换期间页面可能已关，toast 前再查 mounted。
      if (context != null && context.mounted) {
        showSourceSwitchedToast(context, entry.name);
      }
      return true;
    } else {
      AppLogger.instance.error(
        '换源失败[stage=manager]: ${result.error}',
        screen: '订阅',
        operation: 'swap',
      );
      // R35：verify 失败的 SnackBar 直接透出探针诊断（带 [verify] 标签），
      // 如「换源失败[verify]：/config 返回 0 站点（原始 12 条，解析后 0 条）」；
      // 其它阶段保持旧格式。error 的 'verify: ' 前缀是 manager 与日志
      // 共用的阶段约定，这里只换显示形态，不改约定本身。
      const verifyPrefix = 'verify: ';
      final snackText = result.error.startsWith(verifyPrefix)
          ? '换源失败[verify]：${result.error.substring(verifyPrefix.length)}'
          : '换源失败，已保持当前源：${_friendlySwapError(result.error)}';
      if (context != null && context.mounted) {
        showAppToast(context, snackText, isError: true);
      }
      return false;
    }
  }

  /// R38 O1：缓存短路（只用于 js/md5 订阅；json 订阅要先下载配置找
  /// spider，短路不了；py 订阅不走脚本缓存）。
  ///
  /// R38 追加（用户要求「缓存要真的生效」）：按「先取远程 .md5 → 再按
  /// 该 md5 读缓存自证」走，不再只按地址读最新一份。
  /// R79：远程探针与本地缓存读取并行（语义不变，见函数体），
  /// 探针超时 6s → 3s（[AppConfig.cacheProbeTimeout]）。
  /// 1. 先取远程 .md5 文件（32 字节，[AppConfig.cacheProbeTimeout] 3s，
  ///    超时即认为取不到；js/md5 两种订阅的 classify 都给出 md5Url，
  ///    .js 的是派生的 `<js>.md5`）。
  /// 2. 取到 md5 → `readVerified(md5)`：命中即服务端没变，直接进
  ///    _finishSwap，跳过 JS 下载；未命中即服务端换了新版，走完整链
  ///    下载新版，绝不部署缓存里的旧版本字节。
  /// 3. 远程 .md5 取不到（R124）：js/md5 两种订阅都退回按地址读
  ///    最新一份自证字节部署——缓存字节落盘时已按其 md5 自证，
  ///    远程只是探活/查更新，取不到不等于缓存不可信。旧版 .md5
  ///    订阅在此硬走完整链，远程 TLS 坏时明明有缓存也换源失败
  ///    （2026-12-16 唐三/新的实测）。无缓存才返回 null 走完整链。
  /// 4. 伴生 config：缓存里有伴存（`readConfig`）直接用；没有才远程
  ///    取一次 `_tryFetchSourceConfig`（fail-soft，6s），不再像 O1 初版
  ///    那样缺伴存就直接以 configBytes=null 部署——smdl 类源缺 config
  ///    会 /load 500。
  /// 5. 缓存命中记一条 stage=cache-hit 日志（screen 订阅 / operation
  ///    swap，日志中心可见），成功提示也写「缓存命中，未重新下载」，
  ///    用户能直接看到缓存生效。缓存缺失/坏数据/未命中一律返回 null，
  ///    不抛错；deploy/load/verify 照常跑，空清单回滚不变。
  Future<bool?> _tryCachedSwap(
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionDescriptor descriptor,
    SubscriptionManager subscriptions,
    void Function(String) setStage, {
    void Function(String)? onProgress,
  }) async {
    final probeSw = Stopwatch()..start();
    // R79 并行：远程 .md5 探针（网络，旧版串行等它等满
    // 才开始读本地缓存，点选到命中日志约 3s）与本地按
    // 地址读缓存自证同时跑；判定语义与 R38 完全一致——
    // 远程 md5 已知时只有与它一致的字节才部署，服务端
    // 换了新版（md5 不同且缓存无此版）仍走完整链。
    // R80 分段计时：cache-probe 总耗时拆 remote-md5 /
    // local-read 两段记日志，真机可定性 501–1450ms 是
    // 网络 RTT 还是本地 IO（swap-load 引擎段不动）。
    final remoteSw = Stopwatch()..start();
    var remoteMs = -1;
    final remoteFuture = (descriptor.md5Url != null
            ? _fetchMd5File(
                descriptor.md5Url!,
                timeout: AppConfig.cacheProbeTimeout,
              )
            : Future<_Md5Fetch?>.value(null))
        .then((value) {
      remoteMs = remoteSw.elapsedMilliseconds;
      return value;
    });
    final localSw = Stopwatch()..start();
    final local = await _cache.readEntry(entry.address);
    // 伴生 config 伴存读取也与远程探针并行（本地 IO 先行）。
    final localConfigFuture = local != null
        ? _cache.readConfig(local.md5)
        : Future<Uint8List?>.value(null);
    final localConfig = await localConfigFuture;
    final localMs = localSw.elapsedMilliseconds;
    // R80：无伴存且本地有缓存（大概率命中）时，伴生
    // config 远程取与 md5 探针剩余等待并行投机启动，
    // 不再等命中判定后串行多一个 RTT（旧版最坏再等
    // configCompanionTimeout 6s）。未命中时这次投机
    // GET 作废，完整链照常自取（小文件，fail-soft）。
    final speculativeConfigFuture = (local != null && localConfig == null)
        ? _tryFetchSourceConfig(descriptor.jsUrl ?? entry.address)
        : null;
    // R140 提速：有本地自证缓存时探针只短等 0.7s。短等内
    // 回来走原判定（服务端换新版仍下新版）；超时先用缓存
    // 切，探针后台继续、发现新版下载落缓存供下次。无缓存
    // 等满 3s 走完整链，语义不变。
    var probeFastTimeout = false;
    _Md5Fetch? remote;
    if (local != null && local.bytes.isNotEmpty) {
      remote = await remoteFuture.timeout(
        AppConfig.cacheProbeFastWait,
        onTimeout: () {
          probeFastTimeout = true;
          return null;
        },
      );
      if (probeFastTimeout) {
        _backgroundCacheUpdate(entry, descriptor, remoteFuture, local.md5);
      }
    } else {
      remote = await remoteFuture;
    }
    final remoteMd5 = (remote != null && remote.ok) ? remote.md5 : null;
    // R124：远程 md5 取不到/内容无效不再按 kind 分流——有本地
    // 自证缓存就直接部署（下方 else 分支），无缓存才走完整链。
    Uint8List? bytes;
    String? cachedMd5;
    Future<Uint8List?>? configFuture;
    var md5UnreachableFallback = false;
    if (remoteMd5 != null) {
      if (local != null && local.md5 == remoteMd5 && local.bytes.isNotEmpty) {
        bytes = local.bytes;
        cachedMd5 = local.md5;
        configFuture =
            Future<Uint8List?>.value(localConfig);
      } else {
        // 本地最新一份不是远程版本：再按远程 md5 直查缓存
        // 文件（索引 address 与订阅地址不一致时仍可能命中）。
        final verified = await _cache.readVerified(remoteMd5);
        if (verified == null || verified.isEmpty) {
          // 服务端换了新版，走完整链下载，不部署旧字节。
          _logCacheProbe(probeSw, entry, 'miss-server-updated',
            detail: 'remoteMd5Ms=$remoteMs localReadMs=$localMs');
          return null;
        }
        bytes = verified;
        cachedMd5 = remoteMd5;
        configFuture = _cache.readConfig(remoteMd5);
      }
    } else {
      // 远程 .md5 根本取不到（R124 起 js/md5 同规）：退回按
      // 地址读最新一份自证字节（已并行读好）。
      if (local == null || local.bytes.isEmpty) {
        _logCacheProbe(
            probeSw,
            entry,
            descriptor.kind == SubscriptionKind.md5
                ? 'miss-md5-unreachable'
                : 'miss-no-cache',
            detail: 'remoteMd5Ms=$remoteMs localReadMs=$localMs');
        return null;
      }
      md5UnreachableFallback = true;
      bytes = local.bytes;
      cachedMd5 = local.md5;
      configFuture = Future<Uint8List?>.value(localConfig);
    }
    // 伴生 config：有伴存直接用；没有用投机并行取的结果
    // （R80，已与 md5 探针并行在飞）；投机未启动才串行取。
    var configBytes = await configFuture;
    configBytes ??= speculativeConfigFuture != null
        ? await speculativeConfigFuture
        : await _tryFetchSourceConfig(
            descriptor.jsUrl ?? entry.address,
          );
    _logCacheProbe(
        probeSw,
        entry,
        probeFastTimeout
            ? 'hit-probe-fast-timeout'
            : md5UnreachableFallback
                ? 'hit-md5-unreachable-fallback'
                : 'hit',
        detail: 'remoteMd5Ms=$remoteMs localReadMs=$localMs');
    AppLogger.instance.info(
      '换源缓存命中[stage=cache-hit]：md5=$cachedMd5，跳过 JS 下载'
      '${md5UnreachableFallback ? '（远程 md5 取不到，本地缓存兜底）' : ''}'
      '${configBytes != null ? '，伴生 config 已就绪' : '，无伴生 config'}',
      screen: '订阅',
      operation: 'swap',
    );
    return await _finishSwap(context, entry, bytes, subscriptions,
        expectedMd5: cachedMd5,
        configBytes: configBytes,
        setStage: setStage,
        onProgress: onProgress,
        knownMd5: cachedMd5);
  }

  /// R79：缓存探针耗时日志（点选到命中/未命中判定）。
  void _logCacheProbe(Stopwatch sw, SubscriptionEntry entry, String result,
      {String detail = ''}) {
    AppLogger.instance.info(
      '阶段耗时[stage=swap-timing] cache-probe ${sw.elapsedMilliseconds}ms '
      'entryId=${entry.id} result=$result $detail',
      screen: '订阅',
      operation: 'swapTiming',
    );
  }

  /// R140：探针短等超时先用缓存切后，后台等探针真回来；
  /// 服务端已换新版则把新版 JS+伴生 config 下载落缓存，
  /// 下次换源直接命中新版。fire-and-forget，全程 fail-soft，
  /// 只记 stage 日志（不记地址）。下载字节按远程 md5 自证
  /// （store expectedMd5），坏字节不落盘。
  void _backgroundCacheUpdate(
    SubscriptionEntry entry,
    SubscriptionDescriptor descriptor,
    Future<_Md5Fetch?> remoteFuture,
    String localMd5,
  ) {
    () async {
      try {
        final remote = await remoteFuture;
        final remoteMd5 =
            (remote != null && remote.ok) ? remote.md5 : null;
        if (remoteMd5 == null || remoteMd5 == localMd5) {
          AppLogger.instance.info(
            '换源后台查更新[stage=swap-bg-update] entryId=${entry.id} '
            'result=${remoteMd5 == null ? 'md5-unreachable' : 'up-to-date'}',
            screen: '订阅',
            operation: 'swap',
          );
          return;
        }
        final jsUrl = descriptor.jsUrl ?? entry.address;
        final resp = await http
            .get(Uri.parse(jsUrl))
            .timeout(AppConfig.sourceDownloadTimeout);
        if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) {
          AppLogger.instance.info(
            '换源后台查更新[stage=swap-bg-update] entryId=${entry.id} '
            'result=download-http-${resp.statusCode}',
            screen: '订阅',
            operation: 'swap',
          );
          return;
        }
        final configBytes = await _tryFetchSourceConfig(jsUrl);
        await _cache.store(
          data: Uint8List.fromList(resp.bodyBytes),
          address: entry.address,
          expectedMd5: remoteMd5,
          configBytes: configBytes,
        );
        AppLogger.instance.info(
          '换源后台查更新[stage=swap-bg-update] entryId=${entry.id} '
          'result=cached-new-version md5=$remoteMd5',
          screen: '订阅',
          operation: 'swap',
        );
      } catch (e) {
        AppLogger.instance.info(
          '换源后台查更新[stage=swap-bg-update] entryId=${entry.id} '
          'result=failed',
          screen: '订阅',
          operation: 'swap',
        );
      }
    }();
  }

  /// R124：完整下载链失败（JS 下载抛错/非 200、.md5 校验文件
  /// 取不到）时的本地缓存兜底。探针已判定服务端换了新版时
  /// 本会优先下新版，下不下来退回旧缓存总比整单换源失败强；
  /// 缓存字节落盘时已按 md5 自证，readEntry 再自证一次。
  /// 无缓存返回 null，调用方原样抛原错误。reason 只记阶段
  /// 类别，不记原始错误串（可能带订阅地址）。
  Future<bool?> _tryCacheFallbackSwap(
    BuildContext? context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions,
    void Function(String) setStage, {
    required String reason,
    void Function(String)? onProgress,
    bool Function()? shouldAbort,
    LiveExtract? configLiveExtract,
  }) async {
    final local = await _cache.readEntry(entry.address);
    if (local == null || local.bytes.isEmpty) return null;
    final configBytes = await _cache.readConfig(local.md5);
    AppLogger.instance.info(
      '换源下载失败退回本地缓存[stage=swap-cache-fallback] '
      'entryId=${entry.id} reason=$reason md5=${local.md5} '
      'config=${configBytes != null}',
      screen: '订阅',
      operation: 'swap',
    );
    return await _finishSwap(context, entry, local.bytes, subscriptions,
        expectedMd5: local.md5,
        configBytes: configBytes,
        setStage: setStage,
        onProgress: onProgress,
        shouldAbort: shouldAbort,
        configLiveExtract: configLiveExtract,
        knownMd5: local.md5);
  }

  /// .md5 文件一次取回的结果（R38 O2 并行取用）：ok=false 表示网络错/
  /// 超时/非 200；ok=true 时 md5 可能仍为 null（内容里无 32 位 hex）。
  /// 本方法永不抛错，调用方按订阅 kind 决定硬失败还是尽力而为。
  /// [timeout] 默认 [AppConfig.sourceDownloadTimeout]（O2 并行取用）；
  /// 缓存探针（_tryCachedSwap）传 [AppConfig.cacheProbeTimeout]（3s），
  /// 32 字节小文件不应等 30s。
  Future<_Md5Fetch> _fetchMd5File(String url, {Duration? timeout}) async {
    try {
      final resp = await http
          .get(Uri.parse(url))
          .timeout(timeout ?? AppConfig.sourceDownloadTimeout);
      if (resp.statusCode != 200) {
        return _Md5Fetch(ok: false, statusCode: resp.statusCode);
      }
      return _Md5Fetch(
        ok: true,
        statusCode: 200,
        md5: SubscriptionScriptCache.extractMd5(
          String.fromCharCodes(resp.bodyBytes),
        ),
      );
    } catch (_) {
      return const _Md5Fetch(ok: false);
    }
  }

  /// R38 合并（用户 R36/R37 修复，供应侧）：尽力下载 UZN 源的伴生
  /// index.config.js。
  ///
  /// 写源规范中一个源由 index.js + 可选 index.config.js 组成，cat_host.js
  /// 把 config 作为 start(config) 入参；smdl 这类源 start() 直接读
  /// config.pans.list，缺 config 会 /load 500。派生规则：把 jsUrl 结尾的
  /// `index.js`（或通用 `.js`）换成 `index.config.js`，保留 query/fragment。
  /// 全程 fail-soft：404/网络错/超时都返回 null，绝不阻断主 js 换源。
  /// R38 O6：超时改用 AppConfig.configCompanionTimeout（6s），不再复用
  /// 30s 下载超时——config 只是可选入参，挂起时不应拖后换源 30s。
  static Future<Uint8List?> _tryFetchSourceConfig(String jsUrl) async {
    try {
      var pathPart = jsUrl;
      var suffix = '';
      for (final sep in const ['?', '#']) {
        final i = pathPart.indexOf(sep);
        if (i >= 0) {
          suffix = pathPart.substring(i);
          pathPart = pathPart.substring(0, i);
          break;
        }
      }
      final lowered = pathPart.toLowerCase();
      String configPath;
      if (lowered.endsWith('index.js')) {
        configPath =
            pathPart.substring(0, pathPart.length - 8) + 'index.config.js';
      } else if (lowered.endsWith('.js')) {
        configPath = pathPart.substring(0, pathPart.length - 3) + '.config.js';
      } else {
        return null;
      }
      final resp = await http
          .get(Uri.parse(configPath + suffix))
          .timeout(AppConfig.configCompanionTimeout);
      if (resp.statusCode != 200 || resp.bodyBytes.isEmpty) return null;
      return Uint8List.fromList(resp.bodyBytes);
    } catch (_) {
      return null;
    }
  }

  /// R28：PY 源登记流程（对齐 biecuile 的 PY 源用法：源文件先落地，
  /// 再由 serious_python 宿主按路径加载）。R48 起本体抽到
  /// [activatePythonSource] 与冷启动恢复共用：落地 → 文件校验 →
  /// 运行时 probe → init 验活 → 单站点清单写 Store；任一步失败
  /// 抛带 stage 的 [PythonSourceActivationException]，由 [swap]
  /// 的 catch 统一 toast「换源失败[python]…」并保持当前源，
  /// 不再只 ping 就报已切换（坏 .py 要到搜索才暴露）。
  /// 本地导入的 .py 传的是主副本绝对路径（见 [_swapLocal]），
  /// 远程 .py 传 URL、激活层负责下载落地。
  Future<bool> _swapToPython(
    BuildContext? context,
    SubscriptionEntry entry,
    SubscriptionDescriptor descriptor,
    SubscriptionManager subscriptions, {
    LiveExtract? liveExtract,
    bool Function()? shouldAbort,
  }) async {
    final pyRef = descriptor.pyUrl ?? entry.address;
    // R55：shouldAbort 透传激活层（写 Store 前最后一刻判定）；
    // 远程 .py spider 冷启动恢复时 requireCachedFile 保持
    // false——允许下载落地缓存（配置形态必须联网重建构成，
    // 见 restoreConfigSubset 口径注释）。
    // R75：激活层按形态分流——蜘蛛型单站点，服务型启动脚本
    // 服务并验活 /all.m3u（见 python_service_source）。
    final result = await activatePythonSource(
        entry: entry, pyRef: pyRef, shouldAbort: shouldAbort);
    subscriptions.setActive(entry.id);
    // R75：形态落盘供资源卡片标注（服务型显示「PY 直播」）。
    subscriptions.setEntryPyShape(
        entry.id, result.isService ? 'service' : 'spider');
    // R54：直播构成整体替换（配置提取或清空，见 _finishSwap 同口径）。
    // R55：构成快照（单 PY 站 + 配置直播数）。
    // R75：服务型把本机 /all.m3u 并入构成（配置 spider 为
    // 服务脚本时配置提取的直播一并保留，不互相覆盖）。
    final baseExtract = liveExtract ?? const LiveExtract();
    final extract = result.isService
        ? LiveExtract(
            sources: <LiveSourceEntry>[
              result.liveSource!,
              ...baseExtract.sources
                  .where((s) => s.url != result.liveSource!.url),
            ],
            jarLiveCount: baseExtract.jarLiveCount,
            jarLiveNames: baseExtract.jarLiveNames,
          )
        : baseExtract;
    await LiveRegistry.instance.replaceForEntry(
      entryId: entry.id,
      entryName: entry.name,
      extract: extract,
      composition: SourceComposition(
        total: result.isService ? 0 : 1,
        py: 1,
        js: 0,
        live: extract.sources.length,
        jar: 0,
        api: 0,
        other: 0,
        jarLive: extract.jarLiveCount,
        enabledNames: <String>[result.site?.name ?? entry.name],
        fetchedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    // R31：PY 源同样记站点计数（单站点），与 JS 路径一致；
    // R75 服务型无点播站点，记 0 诚实呈现。
    _recordSiteCounts(subscriptions, entry.id,
        result.site == null ? const <Site>[] : <Site>[result.site!]);
    // R41：Python 版本只留日志，不进 UI 文案；成功提示走黑药丸。
    AppLogger.instance.info(
      'PY 源已启用 Python ${PythonBridge.instance.pythonVersion}',
      screen: '订阅',
      operation: 'swap',
    );
    // 换源已经成功，页面中途被关只跳过提示，不再像旧版那样
    // 站点已切换却返回 false 让调用方以为失败。
    // R55：无 UI 恢复（context 为空）不弹提示。
    if (context != null && context.mounted) {
      if (result.isService) {
        // R75：与直播直给源同文案口径（频道数为验活实测）。
        showAppToast(
            context, '已切换到 ${entry.name}（直播 ${result.channelCount} 个频道）');
      } else {
        showSourceSwitchedToast(context, entry.name);
      }
    }
    return true;
  }

  /// R54：直播构成合并——TVBox 配置提取（lives/sites 直播条目）
  /// 有可用源或 jar 计数时优先，否则用 JS /config 提取结果。
  LiveExtract _mergeLiveExtract(LiveExtract? config, LiveExtract fromEngine) {
    if (config != null && !config.isEmpty) return config;
    return fromEngine;
  }

  /// R54：直加直播列表源（.m3u/.txt 地址或内容嗅探命中）换源。
  /// 先拉列表验活（解析出频道才算成功，失败保持当前源），成功后
  /// 登记为当前源：无点播站点（sites 清空诚实呈现），直播构成
  /// 为该单一列表源，首页直播胶囊随即出现。
  Future<bool> _swapToLive(
    BuildContext? context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions, {
    String? prefetchedText,
    String? sourceUrl,
    bool Function()? shouldAbort,
  }) async {
    final source = LiveSourceEntry(
      name: entry.name,
      // R104：本地直播文件传主副本绝对路径；远程直给用条目地址。
      url: sourceUrl ?? entry.address,
      origin: 'direct',
    );
    final int channelCount;
    if (prefetchedText != null) {
      channelCount = parseLivePlaylist(prefetchedText).length;
      if (channelCount == 0) {
        throw '直播列表没有解析出频道[stage=live-parse]';
      }
    } else {
      // 经注册表拉取验活；验活失败抛错，此时尚未替换构成，
      // 当前源直播入口不变。
      final channels =
          await LiveRegistry.instance.fetchChannels(source, force: true);
      channelCount = channels.length;
    }
    // R55：验活（拉列表）期间用户已手动换源则中止提交。
    if (shouldAbort != null && shouldAbort()) {
      throw '用户已手动换源，跳过冷启动恢复[stage=restore-abort]';
    }
    AppRuntime.instance.store.setSites(const <Site>[]);
    AppRuntime.instance.store.setActiveSource(entry.id);
    AppRuntime.instance.store.setActiveSourceName(entry.name);
    subscriptions.setActive(entry.id);
    _recordSiteCounts(subscriptions, entry.id, const <Site>[]);
    await LiveRegistry.instance.replaceForEntry(
      entryId: entry.id,
      entryName: entry.name,
      extract: LiveExtract(sources: <LiveSourceEntry>[source]),
      // R55：构成快照（无点播站、单直播源；total 为站点数=0）。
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
    AppLogger.instance.info(
      '直播源已启用[stage=live-ok] name=${entry.name} '
      'channels=$channelCount',
      screen: '订阅',
      operation: 'swap',
    );
    if (context != null && context.mounted) {
      showAppToast(
          context, '已切换到 ${entry.name}（直播 $channelCount 个频道）');
    }
    return true;
  }

  /// R57：HTML 网页源换源。语义与直播直给源一致（审计
  /// [_swapToLive] 后对齐）：不跑 Node/PY 链；成功即登记
  /// 为当前源——站点清单清空（网页源无点播站点，诚实
  /// 呈现）、直播构成整体替换为空构成（不残留上一个源的
  /// 直播胶囊）、构成快照落盘。媒体页随 Store.activeHtmlEntry
  /// 整页显示网页。远程地址只校验 http/https 不预拉验活
  ///（网页在媒体页加载，失败有整页错误态+重试）；本地
  /// 文件存在/非空已由 [_swapLocal] 校验。失败抛错保持
  /// 当前源（校验都在提交前）。日志只记 host。
  Future<bool> _swapToHtml(
    BuildContext? context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions, {
    bool Function()? shouldAbort,
  }) async {
    if (!entry.isLocal) {
      final uri = Uri.tryParse(entry.address.trim());
      if (uri == null ||
          (uri.scheme != 'http' && uri.scheme != 'https') ||
          uri.host.isEmpty) {
        throw 'HTML 网页地址无效，应为 http(s):// 开头的完整地址[stage=html-url]';
      }
    }
    if (shouldAbort != null && shouldAbort()) {
      throw '用户已手动换源，跳过冷启动恢复[stage=restore-abort]';
    }
    final store = AppRuntime.instance.store;
    store.setSites(const <Site>[]);
    store.setActiveSource(entry.id);
    store.setActiveSourceName(entry.name);
    // 顺序要点：setActiveSource 会清掉非本条目的 HTML 态，
    // 故先标 active 再写 HTML 条目（见 store.dart）。
    store.setActiveHtmlEntry(entry);
    subscriptions.setActive(entry.id);
    _recordSiteCounts(subscriptions, entry.id, const <Site>[]);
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
      'HTML 网页源已启用[stage=html-ok] name=${entry.name} '
      'host=${entry.isLocal ? 'local' : Uri.tryParse(entry.address)?.host ?? ''}',
      screen: '订阅',
      operation: 'swap',
    );
    if (context != null && context.mounted) {
      showSourceSwitchedToast(context, entry.name);
    }
    return true;
  }

  /// R53：jar spider / 无 spider 的 TVBox 配置可用子集激活。
  ///
  /// 这类配置的 spider 是 Android jar（Java 插件），iOS 跑不了
  /// （biecuile 同样跑不了），旧版整源拒绝。但 sites[] 里可能混
  /// 有 iOS 可跑的部分，R54 起三路过滤启用：
  /// - PY 站（api 以 .py 结尾）：逐个下载+init 验活；
  /// - 单站 JS（api 以 .js 结尾）：形态嗅探后逐个部署额外
  ///   Worker 验活（猫源 bundle 形态可启用；drpy 规则无引擎
  ///   计数过滤，见 subset_js_deployer）。秒看4K/红果短剧究竟
  ///   是 PY/JS/jar 哪种未经真机日志证实，R56 起点名日志
  ///   （stage=config-subset-watch）逐站定性，不预设形态；
  /// - 直播（lives[] + sites 直播条目）：登记直播构成，首页
  ///   直播胶囊进入频道列表；csp_ 直播 spider 计数过滤。
  /// csp_/jar 站、type 0/1 采集 API 站计数明示（无对应引擎，
  /// 不假装可用）。三路皆无可用时抛带构成数字的明确错误并
  /// 保持当前源；任一路有可用即切换成功，toast 明示构成。
  Future<bool> _activateConfigSubset(
    BuildContext? context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions,
    void Function(String) setStage, {
    required Map<String, dynamic> configJson,
    String? configUrl,
    String? localBaseDir,
    required String spiderDesc,
    bool Function()? shouldAbort,
  }) async {
    setStage('config');
    final rawSites = configJson['sites'];
    final siteMaps = <Map<String, dynamic>>[
      if (rawSites is List)
        for (final s in rawSites)
          if (s is Map) Map<String, dynamic>.from(s),
    ];
    var jarCount = 0;
    var apiCount = 0;
    var otherCount = 0;
    var liveSiteCount = 0;
    // R56：与 PY/JS 候选完全重复（同 key 同 api）的条目单独计数，
    // 使 total = jar+live+py+js+api+other+dup 恒成立（旧口径
    // 重复站会重复验活、重复启用，计数也对不上）。
    var dupCount = 0;
    final pySites = <Site>[];
    final jsCandidates = <SubsetJsSite>[];
    // R56：jar/api/other 只抽样站名进日志（107 站全列会刷屏）；
    // 用户点名的站（秒看/红果）无论落哪一类都单独点名一行，
    // 真机日志即可定性其形态，不靠猜。
    final jarNames = <String>[];
    final watchLines = <String>[];
    final seenKeyApi = <String>{};
    final seenKeys = <String>{};
    // R54：直播构成与站点分类同源提取（lives + sites 直播条目）。
    final liveExtract = extractLiveFromConfig(configJson,
        baseUrl: configUrl, localBaseDir: localBaseDir);
    for (final m in siteMaps) {
      final rawApi = (m['api'] ?? '').toString().trim();
      final type = int.tryParse((m['type'] ?? '').toString());
      final typeText = (m['type'] ?? '').toString().toLowerCase();
      final site0 = Site.fromJson(m);
      // R56：site api 也可能带 TVBox 的 `;md5;<hex>` 尾段
      // （spider 字段同形态），旧版 pathPart 以 hex 结尾落
      // other、整站漏掉；首段以 .py/.js 结尾时剥尾段再分类。
      var api = rawApi;
      final semi = rawApi.indexOf(';');
      if (semi > 0) {
        final head = rawApi.substring(0, semi).trim();
        final headPath =
            head.toLowerCase().split('?').first.split('#').first;
        if (headPath.endsWith('.py') || headPath.endsWith('.js')) {
          api = head;
        }
      }
      final pathPart =
          api.toLowerCase().split('?').first.split('#').first;
      // 先定类再分发，点名日志与计数共用同一判定，杜绝两处漂移。
      final String cls;
      if (api.startsWith('csp_') || pathPart.endsWith('.jar')) {
        cls = 'jar/csp';
      } else if (typeText.contains('live') || isLiveListUrl(api)) {
        cls = 'live';
      } else if (pathPart.endsWith('.py')) {
        cls = 'py';
      } else if (pathPart.endsWith('.js')) {
        cls = 'js';
      } else if ((api.startsWith('http://') || api.startsWith('https://')) &&
          (type == 0 || type == 1)) {
        cls = 'api';
      } else {
        cls = 'other';
      }
      if (site0.name.contains('秒看') ||
          site0.name.contains('红果') ||
          site0.key.contains('秒看') ||
          site0.key.contains('红果')) {
        watchLines.add('name=${site0.name} key=${site0.key} class=$cls '
            'type=${m['type']} apiForm=${_apiForm(api)} '
            'ext=${site0.ext.isEmpty ? '无' : '有(${site0.ext.length}字符)'}');
      }
      switch (cls) {
        case 'jar/csp':
          jarCount++;
          if (jarNames.length < 15) jarNames.add(site0.name);
          break;
        case 'live':
          // 直播条目已进 liveExtract，这里只计数不重复登记站点。
          liveSiteCount++;
          break;
        case 'py':
          var resolved = api;
          if (!api.startsWith('http://') && !api.startsWith('https://')) {
            if (configUrl != null) {
              resolved = Uri.parse(configUrl).resolve(api).toString();
            } else if (localBaseDir != null) {
              resolved = '$localBaseDir/${api.replaceAll('\\', '/')}';
            }
          }
          var key = site0.key.isEmpty
              ? 'py_${SubscriptionScriptCache.md5Hex(utf8.encode(resolved)).substring(0, 12)}'
              : site0.key;
          if (!seenKeyApi.add('$key|$resolved')) {
            dupCount++;
            break;
          }
          // 同 key 不同 api：runner 按 key 缓存实例，不改名会
          // 串站（后 init 的覆盖先的）；加 md5 后缀保两站都可用。
          if (!seenKeys.add(key)) {
            key =
                '${key}_${SubscriptionScriptCache.md5Hex(utf8.encode(resolved)).substring(0, 6)}';
            seenKeys.add(key);
          }
          pySites.add(Site(
            key: key,
            name: site0.name.isEmpty ? entry.name : site0.name,
            api: resolved,
            searchable: site0.searchable ?? 1,
            type: 3,
            // R56：ext 相对路径（./x.json 等）按配置地址 resolve
            // 后再透传 init；JSON/纯文本 ext 原样不动（见 helper）。
            ext: _resolveSubsetExt(site0.ext,
                configUrl: configUrl, localBaseDir: localBaseDir),
            jar: site0.jar,
            homeUrl: site0.homeUrl,
          ));
          break;
        case 'js':
          // R54：单站 JS 收集待部署验活（远程相对地址先 resolve，
          // 本地相对路径留给部署器按 localBaseDir 读兄弟文件）。
          var ref = api;
          if (!api.startsWith('http://') &&
              !api.startsWith('https://') &&
              configUrl != null) {
            ref = Uri.parse(configUrl).resolve(api).toString();
          }
          var jsKey = site0.key.isEmpty
              ? 'js_${SubscriptionScriptCache.md5Hex(utf8.encode(ref)).substring(0, 12)}'
              : site0.key;
          if (!seenKeyApi.add('$jsKey|$ref')) {
            dupCount++;
            break;
          }
          if (!seenKeys.add(jsKey)) {
            jsKey =
                '${jsKey}_${SubscriptionScriptCache.md5Hex(utf8.encode(ref)).substring(0, 6)}';
            seenKeys.add(jsKey);
          }
          jsCandidates.add(SubsetJsSite(
            site: Site(
              key: jsKey,
              name: site0.name.isEmpty ? entry.name : site0.name,
              api: ref,
              searchable: site0.searchable ?? 1,
              type: 3,
              ext: _resolveSubsetExt(site0.ext,
                  configUrl: configUrl, localBaseDir: localBaseDir),
              jar: site0.jar,
            homeUrl: site0.homeUrl,
            ),
            ref: ref,
          ));
          break;
        case 'api':
          apiCount++;
          break;
        default:
          otherCount++;
      }
    }
    final jsCount = jsCandidates.length;
    final total = siteMaps.length;
    // R55：统计日志补 entryId 与 PY/JS 候选站名（秒看4K/
    // 红果短剧是否在候选内一眼可确认）；启用结果看下方
    // config-subset-ok 的 enabledNames。
    AppLogger.instance.info(
      '配置子集统计[stage=config-subset] name=${entry.name} '
      'entryId=${entry.id} $spiderDesc '
      'total=$total py=${pySites.length} jar/csp=$jarCount js=$jsCount '
      'api=$apiCount other=$otherCount liveSites=$liveSiteCount '
      'dup=$dupCount '
      'liveSources=${liveExtract.sources.length} '
      'liveNames=${liveExtract.sources.map((s) => s.name).join('/')} '
      'jarLive=${liveExtract.jarLiveCount}'
      '${liveExtract.jarLiveNames.isEmpty ? '' : '(${liveExtract.jarLiveNames.join('/')})'} '
      'pyNames=${pySites.map((s) => s.name).join('/')} '
      'jsNames=${jsCandidates.map((c) => c.site.name).join('/')} '
      // R56：PY 逐站形态（站名|key|host/文件名|ext 有无），
      // api 全文可能带签名 query，只记 host+文件名。
      'pyDetail=[${pySites.map((s) => '${s.name}|${s.key}|${_apiForm(s.api)}|ext=${s.ext.isEmpty ? '无' : '${s.ext.length}字符'}').join('; ')}] '
      'jarNamesSample=${jarNames.join('/')}'
      '${jarCount > jarNames.length ? '…(共$jarCount)' : ''}',
      screen: '订阅',
      operation: 'swap',
    );
    // R56：点名站逐行日志——秒看4K/红果短剧落 py/js/jar 哪类
    // 一眼定性；配置里根本没有这两站时明说没有，不留悬念。
    if (watchLines.isEmpty) {
      AppLogger.instance.info(
        '配置子集点名[stage=config-subset-watch] name=${entry.name} '
        '未找到含「秒看/红果」的站点（sites 共 $total 站）',
        screen: '订阅',
        operation: 'swap',
      );
    } else {
      for (final line in watchLines) {
        AppLogger.instance.info(
          '配置子集点名[stage=config-subset-watch] $line',
          screen: '订阅',
          operation: 'swap',
        );
      }
    }
    // R55：验活（下载/init/部署 Worker）耗时较长，开始前先判
    // 一次用户是否已手动换源，省掉无谓工作；提交前再判一次。
    if (shouldAbort != null && shouldAbort()) {
      throw '用户已手动换源，跳过冷启动恢复[stage=restore-abort]';
    }
    if (pySites.isEmpty && jsCandidates.isEmpty && !liveExtract.hasLive) {
      throw '该配置 $spiderDesc：jar 是 Android Java 插件，iOS 跑不了'
          '（biecuile 同样不支持）。配置内共 $total 站'
          '（jar/csp $jarCount、JS $jsCount、采集API $apiCount、'
          '其它 $otherCount、jar直播 ${liveExtract.jarLiveCount}），'
          '没有可在 iOS 启用的 PY/JS 站或直播源';
    }
    final okSites = <Site>[];
    final failures = <String>[];
    // R56：PY 失败单独计数（旧版 failures 混 PY 失败+JS drpy
    // 过滤，出现 py=3、启用 2、验活失败 2 的对不上账）。
    var pyFailedCount = 0;
    if (pySites.isNotEmpty) {
      setStage('python');
      final bridge = PythonBridge.instance;
      if (!await bridge.probe()) {
        // PY 运行时起不来只废 PY 一路，JS/直播照常尝试；
        // 三路全无可用时在下方统一抛错明示。失败计数按全部
        // PY 站计（pyOk+pyFailed=py 恒成立），摘要只记一条。
        pyFailedCount = pySites.length;
        failures.add('PY 运行时启动失败：${bridge.lastProbeDetail}');
        AppLogger.instance.error(
          'PY 子集验活跳过[stage=config-subset-py-failed] '
          'category=运行时不可用 pyTotal=${pySites.length} '
          'pyNames=${pySites.map((s) => s.name).join('/')} '
          '${bridge.lastProbeDetail}',
          screen: '订阅',
          operation: 'swap',
        );
      } else {
        final files = PyFileStore();
        try {
          for (final site in pySites) {
            // 分阶段验活，失败分类进日志：下载失败/形态不对/
            // init超时/init抛错，真机一行定位，不再只有 $e。
            var phase = '下载失败';
            try {
              final path = await files.localPathForUrl(site.api);
              final f = File(path);
              if (!await f.exists() || await f.length() == 0) {
                phase = '形态不对';
                // 空文件多半是下载落了坏缓存且永不重下；删掉
                // pysources 缓存文件，下次换源重新下载。本地
                // 导入文件（不在缓存目录）绝不删。
                if (path.contains('/pysources/')) {
                  try {
                    await f.delete();
                  } catch (_) {}
                }
                throw 'PY 文件不存在或为空（${_apiForm(site.api)}）';
              }
              // 200 返回 HTML（WAF/登录页）会被当 .py 缓存，
              // init 必然语法错且永不重下；先嗅探形态并清缓存。
              final head = await f.openRead(0, 1024).first;
              final headText =
                  String.fromCharCodes(head).trimLeft().toLowerCase();
              if (headText.startsWith('<!doctype html') ||
                  headText.startsWith('<html')) {
                phase = '形态不对';
                if (path.contains('/pysources/')) {
                  try {
                    await f.delete();
                  } catch (_) {}
                }
                throw '下载到的不是 Python 源码而是 HTML 页'
                    '（疑 WAF/登录拦截，${_apiForm(site.api)}）';
              }
              phase = 'init抛错';
              try {
                await bridge.releaseSpider(site.key);
              } catch (_) {}
              // ext 透传：Site.fromJson 已把字符串/JSON 对象 ext
              // 统一成串，runner 以 init(ext) 调用蜘蛛（R28 起
              // 即如此，R56 审计确认无丢失）。init 常联网，
              // 桥默认 20s 对慢站偏紧，验活放宽到 40s。
              await bridge.callSpider(
                key: site.key,
                path: path,
                method: 'init',
                ext: site.ext,
                args: const <dynamic>[],
                timeout: const Duration(seconds: 40),
              );
              okSites.add(site);
            } catch (e) {
              pyFailedCount++;
              final category =
                  (e is TimeoutException || '$e'.contains('timeout'))
                      ? 'init超时'
                      : phase;
              failures.add('${site.name}: [$category] $e');
              AppLogger.instance.error(
                'PY 子集验活失败[stage=config-subset-py-failed] '
                'name=${site.name} key=${site.key} '
                'category=$category apiForm=${_apiForm(site.api)} '
                'ext=${site.ext.isEmpty ? '无' : '${site.ext.length}字符'} '
                '${_truncateLog('$e')}',
                screen: '订阅',
                operation: 'swap',
              );
            }
          }
        } finally {
          files.dispose();
        }
      }
    }
    final pyOkCount = okSites.length;
    // R54 JS 一路：逐个部署验活，drpy/失败/超限分别计数。
    var jsOutcome = const SubsetJsOutcome(
      enabled: <Site>[],
      workerIds: <String>[],
      drpyCount: 0,
      failedCount: 0,
      skippedCount: 0,
      failures: <String>[],
    );
    if (jsCandidates.isNotEmpty) {
      setStage('js-subset');
      jsOutcome = await deploySubsetJsSites(
        entryId: entry.id,
        candidates: jsCandidates,
        localBaseDir: localBaseDir,
      );
      okSites.addAll(jsOutcome.enabled);
      failures.addAll(jsOutcome.failures);
    }
    if (okSites.isEmpty && !liveExtract.hasLive) {
      throw '配置内可用子集全部启用失败（PY ${pySites.length} 站、'
          'JS $jsCount 站、jar直播 ${liveExtract.jarLiveCount} 个）：'
          '${failures.take(3).join('；')}';
    }
    final filtered = total - okSites.length - liveSiteCount;
    // R55：提交前最后一刻判定——验活期间用户已手动换源则中止
    // 提交并卸载刚部署的子集 Worker，绝不覆盖用户选择
    //（PY spider 已 init 的实例留在 runner 缓存无害）。
    if (shouldAbort != null && shouldAbort()) {
      for (final id in jsOutcome.workerIds) {
        await AppRuntime.instance.manager.unloadExtraWorker(id);
      }
      throw '用户已手动换源，跳过冷启动恢复[stage=restore-abort]';
    }
    AppRuntime.instance.store.setSites(okSites);
    AppRuntime.instance.store.setActiveSource(entry.id);
    AppRuntime.instance.store.setActiveSourceName(entry.name);
    subscriptions.setActive(entry.id);
    _recordSiteCounts(subscriptions, entry.id, okSites);
    // R55：构成快照随直播构成同 JSON 落盘——此前子集成功不写
    // 任何缓存，冷启动无从恢复、胶囊无从保底（R54 真机证据）。
    final composition = SourceComposition(
      total: total,
      py: pyOkCount,
      js: jsOutcome.enabled.length,
      live: liveExtract.sources.length,
      jar: jarCount,
      api: apiCount,
      other: otherCount,
      jarLive: liveExtract.jarLiveCount,
      enabledNames: _capNames(okSites.map((s) => s.name)),
      fetchedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await LiveRegistry.instance.replaceForEntry(
      entryId: entry.id,
      entryName: entry.name,
      extract: liveExtract,
      extraWorkerIds: jsOutcome.workerIds,
      composition: composition,
    );
    // R56 计数对账（日志字段自洽，逐项可验）：
    // pyTotal=pyOk+pyFailed；jsTotal=jsOk+jsDrpy+jsFailed+jsSkipped；
    // total=启用+liveSites+过滤。验活失败=pyFailed+jsFailed+jsDrpy
    // （drpy 是形态过滤而非部署失败，单列 jsDrpy 不再混进
    // failures 条数——旧版 py=3/启用2/验活失败2 即由此而来：
    // 1 个 PY 真失败 + 1 个 drpy 被算成验活失败）。
    AppLogger.instance.info(
      '配置子集已启用[stage=config-subset-ok] name=${entry.name} '
      'entryId=${entry.id} total=$total '
      '启用=${okSites.length} '
      'pyTotal=${pySites.length} pyOk=$pyOkCount pyFailed=$pyFailedCount '
      'jsTotal=$jsCount jsOk=${jsOutcome.enabled.length} '
      'jsDrpy=${jsOutcome.drpyCount} '
      'jsFailed=${jsOutcome.failedCount} jsSkipped=${jsOutcome.skippedCount} '
      'liveSources=${liveExtract.sources.length} liveSites=$liveSiteCount '
      'jarLive=${liveExtract.jarLiveCount} dup=$dupCount 过滤=$filtered '
      '验活失败=${pyFailedCount + jsOutcome.failedCount + jsOutcome.drpyCount} '
      'pyOkNames=${okSites.where((s) => s.isPython).map((s) => s.name).join('/')} '
      'enabledNames=${composition.enabledNames.join('/')}',
      screen: '订阅',
      operation: 'swap',
    );
    if (context != null && context.mounted) {
      final parts = <String>[
        if (pyOkCount > 0) '$pyOkCount 个 PY 站',
        if (jsOutcome.enabled.isNotEmpty)
          '${jsOutcome.enabled.length} 个 JS 站',
        if (liveExtract.hasLive) '${liveExtract.sources.length} 个直播源',
        if (jsOutcome.drpyCount > 0)
          '${jsOutcome.drpyCount} 个 drpy 站不支持',
        if (liveExtract.jarLiveCount > 0)
          '${liveExtract.jarLiveCount} 个 jar 直播不支持',
        '过滤 $filtered 个不支持站',
      ];
      showAppToast(
          context, '已切换到 ${entry.name}（启用 ${parts.join('，')}）');
    }
    return true;
  }

  /// R55：冷启动恢复的无 UI 入口（main.dart 调用，fire-and-
  /// forget，不阻塞首帧）。与手动换源共用同一条链、同一 stage
  /// 标签与回滚语义，只是 context 为空（不弹 toast、失败由
  /// 调用方记 stage 日志）且提交前经 [shouldAbort] 判定用户
  /// 是否已手动换源——已操作则中止，绝不覆盖用户选择。
  ///
  /// 适用形态（JSON 配置类，含子集）：
  /// - 远程 JSON：联网拉配置（[AppConfig.sourceDownloadTimeout]
  ///   30s；请求头与手动 [_swapToJsonConfig] 完全一致——不显式
  ///   带 UA，靠 main() 的 HttpOverrides 全局 iPhone UA），再按
  ///   spider 分发：jar/无 spider → 子集核心；远程 .py spider →
  ///   PY 激活（requireCachedFile=false，允许下载落地缓存）；
  ///   JS spider → 先脚本缓存链、miss 联网下载部署（见
  ///   [_deploySpider]）；内容嗅探为直播列表 → 直播登记。
  /// - 本地 JSON：读 localsources 主副本，spider 兄弟文件/
  ///   子集同理（见 [_swapLocal]）。
  ///
  /// 联网口径变更（R55 明示）：子集/JSON 形态的构成（站点
  /// 清单、直播构成、JS 子集 Worker 端口）都是进程内状态，
  /// 杀进程即失效且此前不落脚本缓存，冷启动必须联网重拉
  /// 配置重建——旧版「冷启动绝不联网」口径只保留给直给
  /// JS/MD5（脚本缓存链）与直给远程 PY（缓存文件链）。
  /// 失败抛带 stage 的字符串错误，调用方只记日志不崩首页；
  /// 用户随后点卡片/sheet 行可走手动全链重试并看到真实 toast。
  Future<bool> restoreConfigSubset({
    required SubscriptionEntry entry,
    required SubscriptionManager subscriptions,
    bool Function()? shouldAbort,
  }) async {
    // R81：用户换源在跑或已排队时恢复直接让路（不进队列覆盖
    // 用户选择）；manager.isSwapping 为宿主自愈时同样让路。
    if (_swapping ||
        _swapRunning ||
        _pendingSwap != null ||
        AppRuntime.instance.manager.isSwapping) {
      throw '已有换源进行中，跳过冷启动恢复[stage=restore-abort]';
    }
    if (shouldAbort != null && shouldAbort()) {
      throw '用户已手动换源，跳过冷启动恢复[stage=restore-abort]';
    }
    _swapping = true;
    var stage = 'config';
    try {
      AppLogger.instance.info(
        '冷启动恢复 JSON 配置开始[stage=config-restore] '
        'name=${entry.name} entryId=${entry.id} local=${entry.isLocal}',
        screen: '启动',
        operation: 'restoreSource',
      );
      if (entry.isLocal) {
        stage = 'local';
        return await _swapLocal(null, entry, subscriptions, (s) {
          stage = s;
        }, shouldAbort: shouldAbort);
      }
      final descriptor = SubscriptionDescriptor.classify(entry.address);
      if (descriptor.kind != SubscriptionKind.json) {
        throw '条目不是 JSON 配置形态（${descriptor.kind}），'
            '不走子集恢复[stage=config-restore]';
      }
      return await _swapToJsonConfig(null, entry, descriptor, subscriptions,
          (s) {
        stage = s;
      }, shouldAbort: shouldAbort);
    } catch (e) {
      AppLogger.instance.error(
        '冷启动恢复 JSON 配置失败[stage=$stage] entryId=${entry.id}: $e',
        screen: '启动',
        operation: 'restoreSource',
      );
      rethrow;
    } finally {
      _swapping = false;
    }
  }

  /// R55：构成快照的启用站名封顶保存（防大源把 prefs 撑大）；
  /// 截断只影响日志/缓存展示，不影响计数本身。
  static List<String> _capNames(Iterable<String> names) =>
      names.take(100).toList();

  /// R56：api 形态摘要（日志用）：远程只记 host+文件名，
  /// query 可能带签名绝不进日志；csp_ 类名原样；本地路径
  /// 只记文件名。
  static String _apiForm(String api) {
    final a = api.trim();
    if (a.startsWith('csp_')) return a;
    final uri = Uri.tryParse(a);
    if (uri != null && uri.host.isNotEmpty) {
      final last = uri.pathSegments.isEmpty ? '' : uri.pathSegments.last;
      return '${uri.host}/$last';
    }
    final parts = a.replaceAll('\\', '/').split('/');
    return parts.isEmpty ? a : parts.last;
  }

  /// R56：子集站 ext 的相对路径 resolve。TVBox ext 形态多样：
  /// JSON 对象串、纯文本 token、绝对 URL 都必须原样透传给
  /// init(ext)；只有明确的相对路径引用（./ ../ / 开头）才按
  /// 配置地址/本地目录 resolve，否则蜘蛛拿到相对路径无从
  /// 定位。无参照（两者皆空）时原样返回。
  static String _resolveSubsetExt(
    String ext, {
    String? configUrl,
    String? localBaseDir,
  }) {
    final e = ext.trim();
    if (!e.startsWith('./') && !e.startsWith('../') && !e.startsWith('/')) {
      return ext;
    }
    if (configUrl != null) {
      return Uri.parse(configUrl).resolve(e).toString();
    }
    if (localBaseDir != null && !e.startsWith('/')) {
      return '$localBaseDir/${e.replaceAll('\\', '/')}';
    }
    return ext;
  }

  /// R56：日志长文本截断（init traceback 可能数 KB）。
  static String _truncateLog(String s, [int max = 300]) =>
      s.length <= max ? s : '${s.substring(0, max)}…';

  /// R31：把一份站点清单的计数（总数 / 可搜索数，与站点总览同
  /// 口径）记回订阅条目并持久化，供卡片在非激活态显示上次已知值。
  void _recordSiteCounts(
      SubscriptionManager subscriptions, String entryId, List<Site> sites) {
    final pool = MatchCollector().buildSearchPool(sites);
    subscriptions.recordSiteCounts(entryId, sites.length, pool.length);
  }
}

/// R81：排队中的一次换源请求（单排队位，后点覆盖，见
/// [SourceSwapper] 类注释）。[run] 在当前换源完成后被接力调用，
/// 内部重新走 [SourceSwapper.swap] 占用串行槽位；被取消/覆盖时
/// [run] 永不调用、[completer] 直接以 false 完成。
class _PendingSwap {
  const _PendingSwap({
    required this.entryId,
    required this.entryName,
    required this.completer,
    required this.run,
  });

  final String entryId;
  final String entryName;
  final Completer<bool> completer;
  final Future<void> Function() run;
}

/// .md5 文件一次取回的结果（R38 O2 并行取用）。
class _Md5Fetch {
  const _Md5Fetch({required this.ok, this.statusCode, this.md5});

  /// 取到 200 才为 true；网络错/超时/非 200 均为 false。
  final bool ok;

  /// HTTP 状态；网络错/超时时为 null。
  final int? statusCode;

  /// 200 正文里提取的 32 位 md5（小写归一化）；内容无效时为 null。
  final String? md5;
}
