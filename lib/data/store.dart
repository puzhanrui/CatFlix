import 'package:flutter/foundation.dart';

import '../core/models/site.dart';
import 'subscription_manager.dart';

/// 全局状态：当前源、站点清单、续播进度、选中 Tab（架构类图 Store）。
/// 续播进度（P02）由 MPV 与 Swift 回退播放器共同写入此真相源。
class Store extends ChangeNotifier {
  List<Site> _sites = <Site>[];
  List<Site> get sites => List.unmodifiable(_sites);

  /// R59：最近一次非空的猫源站点清单（换到 HTML/直播源时
  /// [sites] 被清空，但旧 JS/PY 引擎 worker 并未卸载——
  /// _swapToHtml/_swapToLive 都不 unload，见 source_swapper）。
  /// push:// 网盘分享链接解析靠它找推送/网盘站走
  /// detail→play；搜索池仍只读 [sites]，HTML 源下保持为空，
  /// 不假装可搜。冷启动直接进 HTML 源时为空（引擎未加载
  /// 任何猫源），push 解析诚实提示先切一次猫源。
  List<Site> _lastCatSites = <Site>[];
  List<Site> get lastCatSites => List.unmodifiable(_lastCatSites);

  /// key = sessionID（片名+站点+id 归一），value = 已播秒数。
  final Map<String, double> _progress = <String, double>{};
  double progressOf(String key) => _progress[key] ?? 0;

  String _selectedTab = 'video';
  String get selectedTab => _selectedTab;

  String _activeSourceId = '';
  String get activeSourceId => _activeSourceId;

  /// R34 §九.1：当前订阅的显示名（如「唐三」），由 main() 的
  /// _wireActiveSourceName 从 SubscriptionManager 同步；无订阅时为空，
  /// 首页源胶囊回退显示数据源名（豆瓣首页 / TMDB 首页）。
  String _activeSourceName = '';
  String get activeSourceName => _activeSourceName;

  void setActiveSourceName(String name) {
    if (_activeSourceName == name) return;
    _activeSourceName = name;
    notifyListeners();
  }

  /// R57：当前源是 HTML 网页源时的条目（媒体页整页显示该
  /// 网页，见 html_home_page.dart）；非 HTML 当前源为 null。
  /// 由换源链（SourceSwapper._swapToHtml）/ 冷启动恢复写入。
  SubscriptionEntry? _activeHtmlEntry;
  SubscriptionEntry? get activeHtmlEntry => _activeHtmlEntry;

  void setActiveHtmlEntry(SubscriptionEntry? entry) {
    if (_activeHtmlEntry?.id == entry?.id &&
        _activeHtmlEntry?.address == entry?.address) {
      return;
    }
    _activeHtmlEntry = entry;
    notifyListeners();
  }

  void setSites(List<Site> sites) {
    _sites = sites;
    // R59：非空清单即当前猫源构成，同步留存供 push 解析；
    // 清空（HTML/直播/删除回退）不抹留存，理由见 lastCatSites。
    if (sites.isNotEmpty) _lastCatSites = List<Site>.of(sites);
    notifyListeners();
  }

  void setActiveSource(String id) {
    _activeSourceId = id;
    // R57：切到任何非该 HTML 条目的源（JS/PY/子集/直播/
    // 删除回退的空 id）都清掉 HTML 整页态——各既有换源路径
    // 只调 setActiveSource 即可自动退出网页首页，不必逐处
    // 补清理。HTML 换源的顺序是先 setActiveSource 再
    // setActiveHtmlEntry，不受此清影响。
    if (_activeHtmlEntry != null && _activeHtmlEntry!.id != id) {
      _activeHtmlEntry = null;
    }
    notifyListeners();
  }

  void setSelectedTab(String tab) {
    if (_selectedTab == tab) return;
    _selectedTab = tab;
    notifyListeners();
  }

  void updateProgress(String key, double value) {
    if (value <= 0) return;
    _progress[key] = value;
    notifyListeners();
  }

  void removeProgress(String key) {
    _progress.remove(key);
    notifyListeners();
  }

  /// 恢复续播位置（秒），无记录返回 0。
  double resumePosition(String key) => _progress[key] ?? 0;
}
