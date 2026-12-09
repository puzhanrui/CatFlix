import 'dart:convert';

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
  static const String _kHwdec = 'play.hwdec.v1';
  static const String _kFitMode = 'play.fit_mode.v1';
  static const String _kBrightness = 'play.picture.brightness.v1';
  static const String _kContrast = 'play.picture.contrast.v1';
  static const String _kSaturation = 'play.picture.saturation.v1';
  static const String _kSkipMarks = 'play.skip_marks.v1';
  static const String _kGravityRotation = 'play.gravity_rotation.v1';
  static const String _kDefaultRate = 'play.default_rate.v1';

  /// 默认内核：MPV（现有行为不变）。
  PlayKernel kernel = PlayKernel.mpv;

  /// 播放失败自动切换内核：默认开（与 biecuile 截图一致）。
  /// 只影响本次播放（切换后不改默认内核偏好本身），下次播放仍从
  /// 默认内核起。
  bool autoSwitchKernel = true;

  /// 播放失败自动换线路：默认关（与 biecuile 截图一致）。
  /// 只换同一站点的下一条线路；跨站换源不在本轮。
  bool autoSwitchLine = false;

  /// R43：MPV 硬件解码开关（mpv hwdec 属性 auto/no）。
  /// 默认开（auto）：与此前不设 hwdec 时 mpv 的默认行为一致，
  /// 老用户升级后解码路径不变。仅 MPV 内核可调；AVPlayer 走系统
  /// 硬解，无此开关（播放页/设置页均会说明，不做死开关）。
  bool hwdec = true;

  /// R43：画面比例模式（contain 适应 / cover 填充 / fill 拉伸），
  /// 播放页「比例」按钮切换并持久化，下次播放沿用。
  String fitMode = 'contain';

  /// R43：MPV 画面调节（mpv brightness/contrast/saturation 属性，
  /// 取值 -100..100，0 为原始画面）。仅 MPV；持久化后每次打开
  /// MPV 时重新下发，AVPlayer 不受影响。
  int brightness = 0;
  int contrast = 0;
  int saturation = 0;

  /// R43：片头/片尾标记，key = 历史条目 key（站点::id，即
  /// sessionKey 前两段），value = {'intro': 秒, 'outro': 秒}。
  /// 语义（播放页顶栏按钮）：点「片头」把当前进度记为本剧片头
  /// 结束点，之后每集打开时若断点在片头点之前自动跳过；点
  /// 「片尾」记片尾开始点，播放到达时自动下一集（无下一集则
  /// 暂停）；点「跳过」立即跳到片头点（无记录快进 85 秒）；
  /// 长按「片头」/「片尾」清除对应记录。按剧持久化，换线路/
  /// 换集不失效。
  final Map<String, Map<String, double>> _skipMarks =
      <String, Map<String, double>>{};

  /// R44：重力旋转（播放页画面跟随手机重力方向横竖切换）。
  /// 默认开：进播放页即跟随重力（传感器不可用时降级系统自动
  /// 旋转）；关则冻结进入/关闭时的方向，播放页旋转按钮长按可
  /// 手动横竖翻转（翻转同时关重力）。设置页「播放」同源开关。
  bool gravityRotation = true;

  /// R46：默认倍速（设置 → 播放 → 默认倍速）。新播放会话开始时
  /// session.rate 取此值（见 player_session.dart start），开播后
  /// 两内核均按 rate!=1.0 下发；播放中临时改倍速不回写此偏好。
  /// 默认 1.0（原行为），可选 0.5/0.75/1.0/1.25/1.5/2.0。
  double defaultRate = 1.0;

  double? introEndFor(String libraryKey) => _skipMarks[libraryKey]?['intro'];
  double? outroStartFor(String libraryKey) =>
      _skipMarks[libraryKey]?['outro'];

  /// 启动期预读（main() 调用）；读不到只留默认值，绝不抛错。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      kernel = PlayKernel.fromStored(prefs.getString(_kKernel));
      autoSwitchKernel = prefs.getBool(_kAutoSwitchKernel) ?? true;
      autoSwitchLine = prefs.getBool(_kAutoSwitchLine) ?? false;
      hwdec = prefs.getBool(_kHwdec) ?? true;
      fitMode = prefs.getString(_kFitMode) ?? 'contain';
      brightness = prefs.getInt(_kBrightness) ?? 0;
      contrast = prefs.getInt(_kContrast) ?? 0;
      saturation = prefs.getInt(_kSaturation) ?? 0;
      gravityRotation = prefs.getBool(_kGravityRotation) ?? true;
      defaultRate =
          (prefs.getDouble(_kDefaultRate) ?? 1.0).clamp(0.5, 2.0).toDouble();
      final rawMarks = prefs.getString(_kSkipMarks);
      if (rawMarks != null && rawMarks.isNotEmpty) {
        final decoded = jsonDecode(rawMarks);
        if (decoded is Map) {
          decoded.forEach((key, value) {
            if (value is Map) {
              final marks = <String, double>{};
              value.forEach((k, v) {
                if (v is num) marks[k.toString()] = v.toDouble();
              });
              if (marks.isNotEmpty) _skipMarks[key.toString()] = marks;
            }
          });
        }
      }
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

  Future<void> setHwdec(bool value) async {
    if (hwdec == value) return;
    hwdec = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kHwdec, value);
    notifyListeners();
  }

  Future<void> setGravityRotation(bool value) async {
    if (gravityRotation == value) return;
    gravityRotation = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kGravityRotation, value);
    notifyListeners();
  }

  Future<void> setDefaultRate(double value) async {
    final clamped = value.clamp(0.5, 2.0).toDouble();
    if (defaultRate == clamped) return;
    defaultRate = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kDefaultRate, clamped);
    notifyListeners();
  }

  Future<void> setFitMode(String value) async {
    if (fitMode == value) return;
    fitMode = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kFitMode, value);
    notifyListeners();
  }

  /// 画面调节三项一起写（滑杆拖动时节流由调用方负责，松手落盘）。
  Future<void> setPicture({
    required int brightness,
    required int contrast,
    required int saturation,
  }) async {
    this.brightness = brightness;
    this.contrast = contrast;
    this.saturation = saturation;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kBrightness, brightness);
    await prefs.setInt(_kContrast, contrast);
    await prefs.setInt(_kSaturation, saturation);
    notifyListeners();
  }

  /// 记录/清除片头结束点（seconds 为 null 表示清除）。
  Future<void> setIntroEnd(String libraryKey, double? seconds) =>
      _setSkipMark(libraryKey, 'intro', seconds);

  /// 记录/清除片尾开始点（seconds 为 null 表示清除）。
  Future<void> setOutroStart(String libraryKey, double? seconds) =>
      _setSkipMark(libraryKey, 'outro', seconds);

  Future<void> _setSkipMark(
      String libraryKey, String kind, double? seconds) async {
    final marks = _skipMarks.putIfAbsent(libraryKey, () => <String, double>{});
    if (seconds == null) {
      marks.remove(kind);
    } else {
      marks[kind] = seconds;
    }
    if (marks.isEmpty) _skipMarks.remove(libraryKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSkipMarks, jsonEncode(_skipMarks));
    notifyListeners();
  }
}
