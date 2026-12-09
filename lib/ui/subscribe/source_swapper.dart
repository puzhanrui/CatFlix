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
import '../../core/models/site.dart';
import '../../data/local_source_store.dart';
import '../../data/match_collector.dart';
import '../../data/store.dart';
import '../../data/subscription_manager.dart';
import '../../data/subscription_script_cache.dart';
import '../../engine/python_bridge.dart';
import '../../engine/runtime.dart';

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
class SourceSwapper {
  SourceSwapper({required this.store}) : _cache = SubscriptionScriptCache();

  final Store? store;
  final SubscriptionScriptCache _cache;

  bool _swapping = false;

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
  Future<bool> swap(
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions,
  ) async {
    // B5：换源进行中忽略重复点击，避免并发事务；真正串行由 SourceManager 保证。
    if (_swapping || AppRuntime.instance.manager.isSwapping) return false;
    _swapping = true;
    var stage = 'classify';
    try {
      // R47：本地导入源走本地分支（读主副本字节部署，不联网
      // 下载、不走缓存短路的远程 md5 探针）。
      if (entry.isLocal) {
        stage = 'local';
        return await _swapLocal(context, entry, subscriptions, (s) {
          stage = s;
        });
      }
      final descriptor = SubscriptionDescriptor.classify(entry.address);

      if (descriptor.kind == SubscriptionKind.py) {
        stage = 'python';
        return await _swapToPython(context, entry, descriptor, subscriptions);
      }
      if (descriptor.kind == SubscriptionKind.json) {
        stage = 'config';
        return await _swapToJsonConfig(
            context, entry, descriptor, subscriptions, (s) {
          stage = s;
        });
      }

      // R38 O1：缓存短路——该地址之前换成功过，缓存里已有 md5 自证的字节，
      // 直接复用，跳过 JS 下载（deploy/load/verify 照常跑）。
      // R38 追加（用户要求「缓存要真的生效」）：短路先取一次远程 .md5
      // 文件（32 字节，6s 超时）再按该 md5 读缓存自证——服务端原地更新
      // 了 JS 时 md5 变化即命中失败，不会继续用旧字节（O1 初版 .js 订阅
      // 不比对服务端的陈旧 trade-off 由此消除）；远程 .md5 取不到时
      // .js 订阅退回按地址读最新一份缓存，.md5 订阅走完整链（完整链里
      // .md5 取不到会硬失败）。见 [_tryCachedSwap]。
      final cached = await _tryCachedSwap(
        context,
        entry,
        descriptor,
        subscriptions,
        (s) {
          stage = s;
        },
      );
      if (cached != null) return cached;

      stage = 'download';
      final jsUrl = descriptor.jsUrl ?? entry.address;
      // R38 O2：JS、.md5、伴生 config 三路并发取（只比较 md5 时才需要
      // JS 字节，取本身互不依赖）；三路取完再进 _finishSwap。最坏下载
      // 阶段 90s（30+30+30 串行）→ 30s（取最慢一路）。
      final jsFuture = http
          .get(Uri.parse(jsUrl))
          .timeout(AppConfig.sourceDownloadTimeout);
      final md5Future =
          descriptor.md5Url != null ? _fetchMd5File(descriptor.md5Url!) : null;
      final configFuture = _tryFetchSourceConfig(jsUrl);
      final resp = await jsFuture;
      if (resp.statusCode != 200) throw 'JS 脚本下载失败 HTTP ${resp.statusCode}';
      final bytes = Uint8List.fromList(resp.bodyBytes);

      String? expectedMd5;
      if (md5Future != null) {
        stage = 'md5';
        final md5Result = await md5Future;
        if (descriptor.kind == SubscriptionKind.md5) {
          // 直给 .md5 地址：校验文件拿不到/内容无效 = 校验链断裂，直接中止。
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
      final configBytes = await configFuture;
      return await _finishSwap(context, entry, bytes, subscriptions,
          expectedMd5: expectedMd5,
          configBytes: configBytes,
          setStage: (s) {
            stage = s;
          });
    } catch (e) {
      if (!context.mounted) return false;
      AppLogger.instance.error('换源失败[stage=$stage]: $e',
          screen: '订阅', operation: 'swap');
      showAppToast(context, '换源失败[$stage]，已保持当前源：$e', isError: true);
      return false;
    } finally {
      _swapping = false;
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
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionDescriptor descriptor,
    SubscriptionManager subscriptions,
    void Function(String) setStage,
  ) async {
    setStage('config');
    final configUrl = descriptor.jsonUrl ?? entry.address;
    final resp = await http
        .get(Uri.parse(configUrl))
        .timeout(AppConfig.sourceDownloadTimeout);
    if (resp.statusCode != 200) throw '配置 JSON 下载失败 HTTP ${resp.statusCode}';
    Object? decoded;
    try {
      decoded = jsonDecode(resp.body);
    } catch (_) {
      throw '配置内容不是合法 JSON';
    }
    if (decoded is! Map<String, dynamic>) {
      throw '配置 JSON 顶层不是对象（可能是订阅列表地址），无法从中提取 spider';
    }
    final spiderRaw = (decoded['spider'] ?? '').toString().trim();
    if (spiderRaw.isEmpty) {
      throw '配置 JSON 中没有 spider 字段，无法部署其 JS 源；'
          '请改用该配置指向的 .js / .md5 地址添加';
    }
    return await _deploySpider(context, entry, subscriptions, setStage,
        spiderRaw: spiderRaw, configUrl: configUrl);
  }

  /// R47：spider 部署段（远程 JSON 配置与本地 JSON 配置共用，
  /// 从 _swapToJsonConfig 原样抽出，远程行为一字不变）。
  /// [configUrl] 非空 = 远程配置，spider 相对地址按它 resolve
  /// 后下载；[localBaseDir] 非空 = 本地配置，spider 相对路径
  /// resolve 到配置所在目录的兄弟文件直接读字节，spider 是
  /// http(s) 地址时仍走远程下载。
  Future<bool> _deploySpider(
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions,
    void Function(String) setStage, {
    required String spiderRaw,
    String? configUrl,
    String? localBaseDir,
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
          expectedMd5: expectedMd5);
    }
    final resolved = configUrl != null
        ? Uri.parse(configUrl).resolve(first).toString()
        : first;
    final spiderDesc = SubscriptionDescriptor.classify(resolved);
    if (spiderDesc.kind == SubscriptionKind.py) {
      setStage('python');
      return await _swapToPython(context, entry, spiderDesc, subscriptions);
    }
    if (spiderDesc.kind != SubscriptionKind.js &&
        spiderDesc.kind != SubscriptionKind.md5) {
      throw '配置 spider 不是 JS 地址（$resolved），暂不支持（jar 等形态）';
    }
    setStage('download');
    final jsUrl = spiderDesc.jsUrl ?? resolved;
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
    if (jsResp.statusCode != 200) throw 'spider JS 下载失败 HTTP ${jsResp.statusCode}';
    final bytes = Uint8List.fromList(jsResp.bodyBytes);
    if (md5Future != null) {
      setStage('md5');
      final md5Result = await md5Future;
      if (spiderDesc.kind == SubscriptionKind.md5) {
        // spider 直给 .md5：与订阅直给 .md5 同规，校验链断裂即中止。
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
    final configBytes = await configFuture;
    return await _finishSwap(context, entry, bytes, subscriptions,
        expectedMd5: expectedMd5, configBytes: configBytes, setStage: setStage);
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
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions,
    void Function(String) setStage,
  ) async {
    setStage('local');
    final rel = LocalSourceStore.entryRelPath(entry);
    if (rel == null) {
      throw '本地源入口路径损坏（${entry.address}），请删除后重新导入';
    }
    final dirAbs = await LocalSourceStore.entryDirAbs(entry);
    final file = File('$dirAbs/$rel');
    if (!await file.exists()) {
      throw '本地源文件不存在（可能已被清理），请删除后重新导入';
    }
    switch (entry.localKind) {
      case 'js':
        final bytes = await file.readAsBytes();
        if (bytes.isEmpty) throw '本地 JS 文件是空的，请删除后重新导入';
        final expectedMd5 = await _readLocalMd5(file.path);
        final configBytes = await _readSiblingConfig(file.path);
        return await _finishSwap(context, entry, bytes, subscriptions,
            expectedMd5: expectedMd5,
            configBytes: configBytes,
            setStage: setStage);
      case 'py':
        setStage('python');
        return await _swapToPython(
          context,
          entry,
          SubscriptionDescriptor(
              kind: SubscriptionKind.py, pyUrl: file.path),
          subscriptions,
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
          throw '本地配置 JSON 中没有 spider 字段，无法部署其 JS 源';
        }
        return await _deploySpider(context, entry, subscriptions, setStage,
            spiderRaw: spiderRaw, localBaseDir: file.parent.path);
      default:
        throw '本地源类型未知（${entry.localKind}），请删除后重新导入';
    }
  }

  /// R47：本地配置的 spider 兄弟文件部署（相对路径已在
  /// [_deploySpider] 分流到这里）。路径穿越拒绝；.py 转 PY 路，
  /// .js/.md5 读字节 + 伴生 config 走 [_finishSwap]。
  Future<bool> _deployLocalSpider(
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionManager subscriptions,
    void Function(String) setStage, {
    required String spiderRef,
    required String localBaseDir,
    String? expectedMd5,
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
      );
    }
    if (descriptor.kind != SubscriptionKind.js &&
        descriptor.kind != SubscriptionKind.md5) {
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
        setStage: setStage);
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
    BuildContext context,
    SubscriptionEntry entry,
    Uint8List bytes,
    SubscriptionManager subscriptions, {
    String? expectedMd5,
    Uint8List? configBytes,
    void Function(String)? setStage,
    // R41：cacheHit 参数已删——成功提示不再区分缓存命中与否（统一黑药丸
    // 「已切换到 X」）；缓存命中只留日志（见 _tryCachedSwap 的
    // stage=cache-hit 日志）。
  }) async {
    setStage?.call('cache');
    // 校验后落盘（Y02：坏数据不落盘）。md5 mismatch 在此抛错，stage=cache。
    // R38 合并（用户 R36/R37 修复，供应侧）：伴存 index.config.js，
    // 冷启动恢复时按同一 md5 读出；R36 抽链时丢了这一路，R38 补回。
    await _cache.store(
        data: bytes,
        address: entry.address,
        expectedMd5: expectedMd5,
        configBytes: configBytes);

    setStage?.call('engine');
    // 首次换源前启动引擎（H05：仅此刻触碰 Node，非启动期）。
    final ready = await AppRuntime.instance.bootstrap.ensureReady();
    if (ready == null) throw '引擎启动失败（Node 宿主未就绪，详情见日志中心 bootstrap 条目）';

    setStage?.call('deploy');
    final manager = AppRuntime.instance.manager;
    // R38 合并：把伴生 config 作为 start(config) 入参传给引擎，
    // 修 smdl 缺 config 崩溃（用户 R36/R37 修复，供应侧）。
    final result = await manager.swap(entry.id, bytes, configBytes: configBytes);
    if (!context.mounted) return false;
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
      // R41：成功提示改成 biecuile 黑药丸（见 showSourceSwitchedToast）；
      // 缓存命中只留日志（_tryCachedSwap 的 stage=cache-hit 日志不动）。
      showSourceSwitchedToast(context, entry.name);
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
          : '换源失败，已保持当前源：${result.error}';
      showAppToast(context, snackText, isError: true);
      return false;
    }
  }

  /// R38 O1：缓存短路（只用于 js/md5 订阅；json 订阅要先下载配置找
  /// spider，短路不了；py 订阅不走脚本缓存）。
  ///
  /// R38 追加（用户要求「缓存要真的生效」）：按「先取远程 .md5 → 再按
  /// 该 md5 读缓存自证」走，不再只按地址读最新一份。
  /// 1. 先取远程 .md5 文件（32 字节，[AppConfig.cacheProbeTimeout] 6s，
  ///    超时即认为取不到；js/md5 两种订阅的 classify 都给出 md5Url，
  ///    .js 的是派生的 `<js>.md5`）。
  /// 2. 取到 md5 → `readVerified(md5)`：命中即服务端没变，直接进
  ///    _finishSwap，跳过 JS 下载；未命中即服务端换了新版，走完整链
  ///    下载新版，绝不部署缓存里的旧版本字节。
  /// 3. 远程 .md5 取不到：.md5 订阅 = 校验链断裂，返回 null 走完整链
  ///    （完整链里 .md5 取不到会硬失败）；.js 订阅 = 伴随 .md5 尽力而
  ///    为，退回 O1 初版的按地址读（`read(address)` 取最新一份自证字节）。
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
    void Function(String) setStage,
  ) async {
    String? remoteMd5;
    if (descriptor.md5Url != null) {
      final remote = await _fetchMd5File(
        descriptor.md5Url!,
        timeout: AppConfig.cacheProbeTimeout,
      );
      if (remote.ok) remoteMd5 = remote.md5;
      // .md5 订阅：远程 md5 取不到/内容无效 = 校验链断裂，走完整链
      // （完整链会硬失败，不在此静默部署缓存字节）。
      if (descriptor.kind == SubscriptionKind.md5 && remoteMd5 == null) {
        return null;
      }
    }
    Uint8List? bytes;
    String? cachedMd5;
    if (remoteMd5 != null) {
      bytes = await _cache.readVerified(remoteMd5);
      if (bytes != null && bytes.isNotEmpty) cachedMd5 = remoteMd5;
    }
    if (bytes == null || bytes.isEmpty) {
      // 远程 md5 已知但缓存无此版本：服务端换了新版，走完整链下载，
      // 不部署缓存里的旧版本字节（O1 初版 .js 订阅的陈旧 trade-off
      // 就堵在这里）。只有远程 .md5 根本取不到时才退回按地址读。
      if (remoteMd5 != null) return null;
      bytes = await _cache.read(entry.address);
      if (bytes == null || bytes.isEmpty) return null;
      cachedMd5 = SubscriptionScriptCache.md5Hex(bytes);
    }
    // 伴生 config：有伴存直接用；没有才远程取一次（fail-soft）。
    var configBytes = await _cache.readConfig(cachedMd5!);
    configBytes ??= await _tryFetchSourceConfig(
      descriptor.jsUrl ?? entry.address,
    );
    AppLogger.instance.info(
      '换源缓存命中[stage=cache-hit]：md5=$cachedMd5，跳过 JS 下载'
      '${configBytes != null ? '，伴生 config 已就绪' : '，无伴生 config'}',
      screen: '订阅',
      operation: 'swap',
    );
    return await _finishSwap(context, entry, bytes, subscriptions,
        expectedMd5: cachedMd5,
        configBytes: configBytes,
        setStage: setStage);
  }

  /// .md5 文件一次取回的结果（R38 O2 并行取用）：ok=false 表示网络错/
  /// 超时/非 200；ok=true 时 md5 可能仍为 null（内容里无 32 位 hex）。
  /// 本方法永不抛错，调用方按订阅 kind 决定硬失败还是尽力而为。
  /// [timeout] 默认 [AppConfig.sourceDownloadTimeout]（O2 并行取用）；
  /// 缓存探针（_tryCachedSwap）传 [AppConfig.cacheProbeTimeout]（6s），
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
  /// 再由 serious_python 宿主按路径加载）。
  ///
  /// Dart 侧能做的都在这里做完：下载 .py 落地缓存 → ping Python 桥确认
  /// 运行时 → 运行时可用时把该源注册为当前站点清单（单个 PY 站点，
  /// 搜索/详情/播放经 NodeCatClient 自动派发到 Python 桥）。
  /// 运行时启动失败时明确失败并保持当前源，绝不假装换源成功——R29 起
  /// serious_python 已接入（见包内 R29-修改说明.md），失败即解释器未就绪。
  Future<bool> _swapToPython(
    BuildContext context,
    SubscriptionEntry entry,
    SubscriptionDescriptor descriptor,
    SubscriptionManager subscriptions,
  ) async {
    final pyUrl = descriptor.pyUrl ?? entry.address;
    final store = PyFileStore();
    try {
      await store.localPathForUrl(pyUrl);
    } finally {
      store.dispose();
    }
    final bridge = PythonBridge.instance;
    final available = await bridge.probe();
    if (!available) {
      throw 'PY 运行时启动失败：serious_python 解释器未能就绪，'
          '暂时无法启用（排查见 R29 说明）';
    }
    final site = Site(
      key: 'py_${SubscriptionScriptCache.md5Hex(utf8.encode(pyUrl)).substring(0, 12)}',
      name: entry.name,
      api: pyUrl,
      searchable: 1,
      type: 3,
    );
    AppRuntime.instance.store.setSites(<Site>[site]);
    subscriptions.setActive(entry.id);
    AppRuntime.instance.store.setActiveSource(entry.id);
    // R41：PY 路径原来完全不走 SourceManager.swap，不发 _changed，
    // _wireActiveSourceName 一次都不会触发，药丸必定卡住；这里与
    // _finishSwap 一样直接同步名字。
    AppRuntime.instance.store.setActiveSourceName(entry.name);
    // R31：PY 源同样记站点计数（单站点），与 JS 路径一致。
    _recordSiteCounts(subscriptions, entry.id, <Site>[site]);
    if (!context.mounted) return false;
    // R41：Python 版本只留日志，不进 UI 文案；成功提示走黑药丸。
    AppLogger.instance.info(
      'PY 源已启用 Python ${bridge.pythonVersion}',
      screen: '订阅',
      operation: 'swap',
    );
    showSourceSwitchedToast(context, entry.name);
    return true;
  }

  /// R31：把一份站点清单的计数（总数 / 可搜索数，与站点总览同
  /// 口径）记回订阅条目并持久化，供卡片在非激活态显示上次已知值。
  void _recordSiteCounts(
      SubscriptionManager subscriptions, String entryId, List<Site> sites) {
    final pool = MatchCollector().buildSearchPool(sites);
    subscriptions.recordSiteCounts(entryId, sites.length, pool.length);
  }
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
