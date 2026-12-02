import 'package:flutter/foundation.dart';

import '../core/models/site.dart';

/// 全局状态：当前源、站点清单、续播进度、选中 Tab（架构类图 Store）。
/// 续播进度（P02）由 MPV 与 Swift 回退播放器共同写入此真相源。
class Store extends ChangeNotifier {
  List<Site> _sites = <Site>[];
  List<Site> get sites => List.unmodifiable(_sites);

  /// key = sessionID（片名+站点+id 归一），value = 已播秒数。
  final Map<String, double> _progress = <String, double>{};
  double progressOf(String key) => _progress[key] ?? 0;

  String _selectedTab = 'video';
  String get selectedTab => _selectedTab;

  String _activeSourceId = '';
  String get activeSourceId => _activeSourceId;

  void setSites(List<Site> sites) {
    _sites = sites;
    notifyListeners();
  }

  void setActiveSource(String id) {
    _activeSourceId = id;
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
