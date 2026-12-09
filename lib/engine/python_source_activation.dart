import 'dart:convert';
import 'dart:io';

import '../api/python_spider_client.dart';
import '../core/logging/app_logger.dart';
import '../core/models/site.dart';
import '../data/subscription_manager.dart';
import '../data/subscription_script_cache.dart';
import 'python_bridge.dart';
import 'runtime.dart';

/// R48：PY 源激活失败（带 stage，调用方 toast/日志原样带出，
/// 不静默、不假装换源成功）。
class PythonSourceActivationException implements Exception {
  const PythonSourceActivationException(this.stage, this.message);

  /// python-download / python-file / python-runtime / python-init
  final String stage;
  final String message;

  @override
  String toString() => '[$stage] $message';
}

/// R48：PY 源激活共用链（资源页换源与冷启动恢复共用一份，
/// 此前换源逻辑埋在 SourceSwapper 里、冷启动恢复根本没有 PY
/// 分支，本地 PY 源杀进程后不恢复）。
///
/// 步骤，每步失败抛 [PythonSourceActivationException] 且不改
/// 当前站点清单（保持当前源）：
/// 1. 落地：远程 .py 下载到 pysources 缓存（[requireCachedFile]
///    时只查缓存、绝不联网，冷启动恢复用）；本地路径原样用；
/// 2. 文件存在且非空（本地主副本被清理时在这里明确报错）；
/// 3. serious_python 运行时 probe（ping 回版本串）；
/// 4. 验活：release 旧实例后 callSpider(method='init')——
///    runner 会真正加载 .py 模块并执行蜘蛛 init(ext)，语法错/
///    依赖缺失/init 抛错都在这一步暴露（与 JS 换源的 verify
///    同口径；R47 前只 ping 就报「已切换」，坏源要到搜索时才
///    失败）。init 成功后实例留在 runner 缓存，搜索直接复用，
///    不重复 init；
/// 5. 生成单站点清单（key/name/api/searchable=1/type=3）写入
///    Store 并标 active（名字同步，防首页药丸卡旧名，R41）。
///
/// 站点 key：本地源按 entry.id 派生（容器绝对路径会变、条目
/// id 不变，冷启动/重装后 key 稳定，历史/收藏不脱钩）；远程
/// 源保持 R28 的按 URL md5 派生，不改老 key。
/// 调用方负责订阅侧 setActive / 站点计数 / toast（换源）或
/// 日志（冷启动恢复）。
Future<Site> activatePythonSource({
  required SubscriptionEntry entry,
  required String pyRef,
  bool requireCachedFile = false,
  bool Function()? shouldAbort,
}) async {
  final ref = pyRef.trim();
  AppLogger.instance.info(
    'PY 激活开始[stage=python-activate] name=${entry.name} '
    'local=${entry.isLocal} requireCached=$requireCachedFile ref=$ref',
    screen: '订阅',
    operation: 'pythonActivate',
  );
  final files = PyFileStore();
  var path = '';
  try {
    if (requireCachedFile) {
      final cached = await files.cachedLocalPathForUrl(ref);
      if (cached == null) {
        throw const PythonSourceActivationException(
          'python-file',
          'PY 源文件不在本地缓存，冷启动不联网下载，请点卡片重新换源',
        );
      }
      path = cached;
    } else {
      path = await files.localPathForUrl(ref);
    }
  } on PythonSourceActivationException {
    rethrow;
  } catch (e) {
    throw PythonSourceActivationException(
        'python-download', 'PY 源文件落地失败：$e');
  } finally {
    files.dispose();
  }

  final file = File(path);
  if (!await file.exists()) {
    throw PythonSourceActivationException(
        'python-file', 'PY 源文件不存在（$path），请删除后重新导入');
  }
  if (await file.length() == 0) {
    throw const PythonSourceActivationException(
        'python-file', 'PY 源文件是空的，请删除后重新导入');
  }

  final bridge = PythonBridge.instance;
  if (!await bridge.probe()) {
    throw const PythonSourceActivationException(
      'python-runtime',
      'PY 运行时启动失败：serious_python 解释器未能就绪，暂时无法启用',
    );
  }

  final keySeed = entry.isLocal ? 'local:${entry.id}' : ref;
  final site = Site(
    key:
        'py_${SubscriptionScriptCache.md5Hex(utf8.encode(keySeed)).substring(0, 12)}',
    name: entry.name,
    api: ref,
    searchable: 1,
    type: 3,
  );

  // 先释放同 key 旧实例，文件更新后重新换源能加载新代码
  // （runner 按 key+路径缓存实例，不 release 会跑旧蜘蛛）。
  // release 失败不阻断：随后的 init 验活才是判定标准。
  try {
    await bridge.releaseSpider(site.key);
  } catch (_) {}
  try {
    await bridge.callSpider(
      key: site.key,
      path: path,
      method: 'init',
      args: const <dynamic>[],
    );
  } catch (e) {
    AppLogger.instance.error(
      'PY 加载/init 验活失败[stage=python-init] name=${entry.name} $e',
      screen: '订阅',
      operation: 'pythonActivate',
    );
    throw PythonSourceActivationException(
        'python-init', 'PY 源加载/init 失败：$e');
  }
  AppLogger.instance.info(
    'PY init 验活通过[stage=python-init-ok] name=${entry.name} '
    'siteKey=${site.key} path=$path',
    screen: '订阅',
    operation: 'pythonActivate',
  );

  // 冷启动恢复用：init 验活期间用户可能已手动换源，写 Store
  // 前最后一刻再判，不覆盖用户的选择。
  if (shouldAbort != null && shouldAbort()) {
    throw const PythonSourceActivationException(
        'python-restore', '用户已手动换源，跳过 PY 冷启动恢复');
  }
  AppRuntime.instance.store.setSites(<Site>[site]);
  AppRuntime.instance.store.setActiveSource(entry.id);
  AppRuntime.instance.store.setActiveSourceName(entry.name);
  return site;
}
