import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// R41：播放内核偏好（设置 → 播放）。
///
/// 真实可用的内核只有两个：MPV（media_kit，现有）与 AVPlayer
/// （video_player，走 AVFoundation，R41 新增）。KSPlayer/MDK 不在
/// 选择器里：二者无官方 Flutter 插件，需手写原生插件 + 原生 View
/// 嵌套，是独立的大任务，见 R41 说明 §4。
enum PlayKernel {
  mpv,
  avplayer;

  String get label => switch (this) {
        PlayKernel.mpv => 'MPV',
        PlayKernel.avplayer => 'AVPlayer',
      };

  /// 另一个内核（失败自动切换的目标）。
  PlayKernel get other =>
      this == PlayKernel.mpv ? PlayKernel.avplayer : PlayKernel.mpv;

  static PlayKernel fromStored(String? value) =>
      value == 'avplayer' ? PlayKernel.avplayer : PlayKernel.mpv;
}

class PlaySettings extends ChangeNotifier {
  PlaySettings._();

  static final PlaySettings instance = PlaySettings._();

  static const String _kKernel = 'play.kernel.v1';
  static const String _kAutoSwitchKernel = 'play.auto_switch_kernel.v1';
  static const String _kAutoSwitchLine = 'play.auto_switch_line.v1';

  /// 默认内核：MPV（现有行为不变）。
  PlayKernel kernel = PlayKernel.mpv;

  /// 播放失败自动切换内核：默认开（与 biecuile 截图一致）。
  /// 只影响本次播放（切换后不改默认内核偏好本身），下次播放仍从
  /// 默认内核起。
  bool autoSwitchKernel = true;

  /// 播放失败自动换线路：默认关（与 biecuile 截图一致）。
  /// 只换同一站点的下一条线路；跨站换源不在本轮。
  bool autoSwitchLine = false;

  /// 启动期预读（main() 调用）；读不到只留默认值，绝不抛错。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      kernel = PlayKernel.fromStored(prefs.getString(_kKernel));
      autoSwitchKernel = prefs.getBool(_kAutoSwitchKernel) ?? true;
      autoSwitchLine = prefs.getBool(_kAutoSwitchLine) ?? false;
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setKernel(PlayKernel value) async {
    if (kernel == value) return;
    kernel = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kKernel, value.name);
    notifyListeners();
  }

  Future<void> setAutoSwitchKernel(bool value) async {
    if (autoSwitchKernel == value) return;
    autoSwitchKernel = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoSwitchKernel, value);
    notifyListeners();
  }

  Future<void> setAutoSwitchLine(bool value) async {
    if (autoSwitchLine == value) return;
    autoSwitchLine = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kAutoSwitchLine, value);
    notifyListeners();
  }
}
