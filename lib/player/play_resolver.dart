import '../api/node_cat_client.dart';
import '../core/logging/app_logger.dart';
import '../core/models/play_result.dart';
import '../core/models/site.dart';

/// 播放线路解析（P04：多线路 / 二次解析）。
/// 输出线路列表，每条由 UI 经 prepare() 前置后再喂 MPV。
class PlayResolver {
  PlayResolver(this._client);

  final NodeCatClient _client;

  /// 解析某站点某片的所有播放线路。
  Future<List<PlayResult>> resolve(String siteKey, String id, {String flag = ''}) async {
    final sites = _allSites;
    Site? target;
    for (final s in sites) {
      if (s.key == siteKey) {
        target = s;
        break;
      }
    }
    if (target == null) {
      AppLogger.instance.warn('未找到站点 $siteKey', screen: '播放', operation: 'resolve');
      return const [];
    }
    try {
      var lines = await _client.play(target, flag, id);
      // 二次解析：若源返回单条但带 parse 标记，可在此扩展；首版直接透传全部线路。
      if (lines.isEmpty) {
        AppLogger.instance.warn('站点 $siteKey 无播放线路', screen: '播放', operation: 'resolve');
      }
      return lines;
    } catch (e) {
      AppLogger.instance.error('解析失败: $e', screen: '播放', operation: 'resolve');
      return const [];
    }
  }

  /// 从全局 Store 读取站点清单（由 App 注入 sourceChanged 后更新）。
  List<Site> get _allSites => _siteProvider?.call() ?? const [];
  List<Site> Function()? _siteProvider;
  void bindSites(List<Site> Function() provider) => _siteProvider = provider;
}
