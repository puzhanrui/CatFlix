import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// R74：视频页弹幕设置面板的持久化设置（对标 biecuile
/// 横屏播放页「弹幕」面板，截图 IMG_3837/3838）。
///
/// 覆盖面板 14 项里除两项外的全部：
/// - 「显示弹幕」沿用 R73 的 DanmuStore.defaultShow
///   （设置 → 播放 → 默认显示弹幕同一开关，面板改动写回它）；
/// - 「选择弹幕」是动作行（手动匹配），不存设置；
/// - 「优先用视频自带的弹幕」CatFlix 无源自带弹幕通道
///   （/config 的 danmuSearchUrl 未被保留、Site/PlayResult
///   均无弹幕字段），面板里做不可用态，不在此存假开关。
/// 其余 11 项（自动匹配/覆盖全屏/炫彩/不透明度/字号/粗细/
/// 描边/显示区域/滚动时长/屏蔽顶部/屏蔽底部）都在这里，
/// 默认值照截图：自动匹配开、覆盖关、炫彩关、不透明度
/// 55%、字号 16、粗细中等、描边 1.2、显示区域 16%、
/// 滚动时长 10 秒、屏蔽顶部关、屏蔽底部开。
///
/// 写法对齐 danmu_store.dart：单例 ChangeNotifier，load()
/// 内部 try/catch 绝不抛错；setter 先改内存 + notify
/// （滑杆拖动时弹幕层实时跟随），落盘防抖 300ms 合并
/// （拖动一串 onChanged 不逐个打平台通道）。
class DanmuSettings extends ChangeNotifier {
  DanmuSettings._();

  static final DanmuSettings instance = DanmuSettings._();

  static const String _kAutoMatch = 'danmu.panel.auto_match.v1';
  static const String _kCoverScreen = 'danmu.panel.cover_screen.v1';
  static const String _kColorful = 'danmu.panel.colorful.v1';
  static const String _kOpacity = 'danmu.panel.opacity.v1';
  static const String _kFontSize = 'danmu.panel.font_size.v1';
  static const String _kWeight = 'danmu.panel.weight.v1';
  static const String _kStroke = 'danmu.panel.stroke.v1';
  static const String _kArea = 'danmu.panel.area.v1';
  static const String _kScrollSeconds = 'danmu.panel.scroll_seconds.v1';
  static const String _kBlockTop = 'danmu.panel.block_top.v1';
  static const String _kBlockBottom = 'danmu.panel.block_bottom.v1';

  /// 滑杆范围（面板与 clamp 共用同一真相源）。
  static const double opacityMin = 0;
  static const double opacityMax = 1;
  static const double fontSizeMin = 10;
  static const double fontSizeMax = 32;
  static const double strokeMin = 0;
  static const double strokeMax = 3;
  static const double areaMin = 5;
  static const double areaMax = 100;
  static const double scrollSecondsMin = 4;
  static const double scrollSecondsMax = 20;

  /// 粗细档位：0 细 / 1 中等 / 2 粗（滑杆三档吸附）。
  static const List<String> weightLabels = <String>['细', '中等', '粗'];

  /// 自动匹配弹幕：开 = 进播放页/换集自动按源顺序匹配；
  /// 关 = 不自动请求，手动「选择弹幕」仍可用。
  bool autoMatch = true;

  /// 覆盖整个屏幕（含黑边）：开 = 弹幕层铺满全屏；
  /// 关 = 只铺视频画面矩形（按视频宽高 + 比例模式算）。
  bool coverScreen = false;

  /// 炫彩弹幕：一部分白色弹幕随机彩色 + 渐变描边，
  /// 只对开启后新出现的弹幕生效（已上屏的不变）。
  bool colorful = false;

  /// 不透明度 0–1（面板显示百分比），默认 55%。
  double opacity = 0.55;

  /// 字号（pt），默认 16。
  double fontSize = 16;

  /// 粗细档位 0/1/2，默认 1（中等）。
  int weight = 1;

  String get weightLabel =>
      weightLabels[weight.clamp(0, weightLabels.length - 1)];

  /// 描边宽度（pt），默认 1.2；0 = 无描边。
  double stroke = 1.2;

  /// 显示区域：弹幕轨道占画面高度的百分比，默认 16%。
  double areaPercent = 16;

  /// 滚动时长：滚动弹幕横穿屏幕的片内秒数，默认 10 秒。
  double scrollSeconds = 10;

  /// 屏蔽顶部固定弹幕（mode 5），默认关。
  bool blockTop = false;

  /// 屏蔽底部固定弹幕（mode 4），默认开（照截图）。
  bool blockBottom = true;

  Timer? _saveTimer;

  /// 启动期预读（main() 调用）；读不到只留默认值，绝不抛错。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      autoMatch = prefs.getBool(_kAutoMatch) ?? true;
      coverScreen = prefs.getBool(_kCoverScreen) ?? false;
      colorful = prefs.getBool(_kColorful) ?? false;
      opacity = (prefs.getDouble(_kOpacity) ?? 0.55)
          .clamp(opacityMin, opacityMax)
          .toDouble();
      fontSize = (prefs.getDouble(_kFontSize) ?? 16)
          .clamp(fontSizeMin, fontSizeMax)
          .toDouble();
      weight = (prefs.getInt(_kWeight) ?? 1).clamp(0, 2);
      stroke = (prefs.getDouble(_kStroke) ?? 1.2)
          .clamp(strokeMin, strokeMax)
          .toDouble();
      areaPercent = (prefs.getDouble(_kArea) ?? 16)
          .clamp(areaMin, areaMax)
          .toDouble();
      scrollSeconds = (prefs.getDouble(_kScrollSeconds) ?? 10)
          .clamp(scrollSecondsMin, scrollSecondsMax)
          .toDouble();
      blockTop = prefs.getBool(_kBlockTop) ?? false;
      blockBottom = prefs.getBool(_kBlockBottom) ?? true;
      notifyListeners();
    } catch (_) {}
  }

  void _changed() {
    notifyListeners();
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 300), () {
      unawaited(_save());
    });
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_kAutoMatch, autoMatch);
      await prefs.setBool(_kCoverScreen, coverScreen);
      await prefs.setBool(_kColorful, colorful);
      await prefs.setDouble(_kOpacity, opacity);
      await prefs.setDouble(_kFontSize, fontSize);
      await prefs.setInt(_kWeight, weight);
      await prefs.setDouble(_kStroke, stroke);
      await prefs.setDouble(_kArea, areaPercent);
      await prefs.setDouble(_kScrollSeconds, scrollSeconds);
      await prefs.setBool(_kBlockTop, blockTop);
      await prefs.setBool(_kBlockBottom, blockBottom);
    } catch (_) {}
  }

  void setAutoMatch(bool value) {
    if (autoMatch == value) return;
    autoMatch = value;
    _changed();
  }

  void setCoverScreen(bool value) {
    if (coverScreen == value) return;
    coverScreen = value;
    _changed();
  }

  void setColorful(bool value) {
    if (colorful == value) return;
    colorful = value;
    _changed();
  }

  void setOpacity(double value) {
    final v = value.clamp(opacityMin, opacityMax).toDouble();
    if (opacity == v) return;
    opacity = v;
    _changed();
  }

  void setFontSize(double value) {
    final v = value.clamp(fontSizeMin, fontSizeMax).toDouble();
    if (fontSize == v) return;
    fontSize = v;
    _changed();
  }

  void setWeight(int value) {
    final v = value.clamp(0, 2);
    if (weight == v) return;
    weight = v;
    _changed();
  }

  void setStroke(double value) {
    final v = value.clamp(strokeMin, strokeMax).toDouble();
    if (stroke == v) return;
    stroke = v;
    _changed();
  }

  void setAreaPercent(double value) {
    final v = value.clamp(areaMin, areaMax).toDouble();
    if (areaPercent == v) return;
    areaPercent = v;
    _changed();
  }

  void setScrollSeconds(double value) {
    final v = value.clamp(scrollSecondsMin, scrollSecondsMax).toDouble();
    if (scrollSeconds == v) return;
    scrollSeconds = v;
    _changed();
  }

  void setBlockTop(bool value) {
    if (blockTop == value) return;
    blockTop = value;
    _changed();
  }

  void setBlockBottom(bool value) {
    if (blockBottom == value) return;
    blockBottom = value;
    _changed();
  }
}
