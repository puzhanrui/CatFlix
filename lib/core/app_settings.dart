import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// R46：通用设置（设置 → 通用：外观 / 首页与导航 / 搜索与输入）。
///
/// 对齐 biecuile 设置页的「通用」组，但只收 CatFlix 真实能生效的项：
/// - [themeMode]：app.dart 据此选 AppTheme.light/dark 与 ThemeMode；
/// - [textScale]：app.dart 经 MediaQuery.textScaler 全局叠加；
/// - [liquidGlass]：widgets/glass_surface.dart 关时不用 BackdropFilter；
/// - [homeCarousel] / [carouselAutoScroll]：首页 hero 轮播显隐与自动滚动；
/// - [recordSearchHistory]：搜索页是否把新关键词写入搜索历史。
/// biecuile 的组件 / AI 大模型 / AI 写改源 / TV 友好 / 推送识别 /
/// 匿名启动统计在 CatFlix 没有对应后端，一律省略，不做死开关。
///
/// 写法对齐 player/play_settings.dart：单例 ChangeNotifier，
/// SharedPreferences 持久化，load() 内部 try/catch 绝不抛错，
/// 每个 setter 先改内存、写盘、再 notifyListeners。
class AppSettings extends ChangeNotifier {
  AppSettings._();

  static final AppSettings instance = AppSettings._();

  static const String _kThemeMode = 'app.theme_mode.v1';
  static const String _kTextScale = 'app.text_scale.v1';
  static const String _kLiquidGlass = 'app.liquid_glass.v1';
  static const String _kHomeCarousel = 'app.home_carousel.v1';
  static const String _kCarouselAutoScroll = 'app.carousel_auto_scroll.v1';
  static const String _kRecordSearchHistory = 'app.record_search_history.v1';
  static const String _kHomeSource = 'app.home_source.v1';

  /// R66：首页数据源上次选择（'tmdb' / 'douban'，'' = 从未选过，
  /// 走 _defaultHomeSource 的旧默认规则）。pill 点按即写盘，
  /// 冷启动恢复上次选择，不再按 TMDB 开关重算。

  /// 字号缩放允许范围（设置页滑杆 85%–130%）。
  static const double minTextScale = 0.85;
  static const double maxTextScale = 1.3;

  /// 外观模式：'dark'（默认，用户一直深色模式）/ 'light' / 'system'。
  String themeMode = 'dark';

  /// 全局字号缩放，默认 1.0，范围 [minTextScale]–[maxTextScale]。
  double textScale = 1.0;

  /// 液态玻璃（毛玻璃表面）：默认开；关后 GlassSurface 改实心罩。
  bool liquidGlass = true;

  /// 首页轮播海报：默认开；关后首页不渲染 hero 海报区。
  bool homeCarousel = true;

  /// 轮播自动滚动：默认开；轮播关时此项不生效（设置页置灰）。
  bool carouselAutoScroll = true;

  /// 记录搜索历史：默认开；关后新搜索不再写入 search_history_v1。
  bool recordSearchHistory = true;

  /// R66：首页数据源上次选择（见 _kHomeSource 注释）。
  String homeSource = '';

  /// 当前外观模式的中文名（设置行右侧显示用）。
  String get themeModeLabel => switch (themeMode) {
        'light' => '浅色',
        'system' => '跟随系统',
        _ => '深色',
      };

  static String _normalizeThemeMode(String? value) =>
      (value == 'light' || value == 'system') ? value! : 'dark';

  static double _clampTextScale(double value) =>
      value.clamp(minTextScale, maxTextScale).toDouble();

  /// R66：只认 'tmdb' / 'douban'，其余（含旧脏值）一律归 ''。
  static String _normalizeHomeSource(String? value) =>
      (value == 'tmdb' || value == 'douban') ? value! : '';

  /// 启动期预读（main() 调用）；读不到只留默认值，绝不抛错。
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      themeMode = _normalizeThemeMode(prefs.getString(_kThemeMode));
      textScale = _clampTextScale(prefs.getDouble(_kTextScale) ?? 1.0);
      liquidGlass = prefs.getBool(_kLiquidGlass) ?? true;
      homeCarousel = prefs.getBool(_kHomeCarousel) ?? true;
      carouselAutoScroll = prefs.getBool(_kCarouselAutoScroll) ?? true;
      recordSearchHistory = prefs.getBool(_kRecordSearchHistory) ?? true;
      homeSource = _normalizeHomeSource(prefs.getString(_kHomeSource));
      notifyListeners();
    } catch (_) {}
  }

  Future<void> setThemeMode(String value) async {
    final normalized = _normalizeThemeMode(value);
    if (themeMode == normalized) return;
    themeMode = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kThemeMode, normalized);
    notifyListeners();
  }

  Future<void> setTextScale(double value) async {
    final clamped = _clampTextScale(value);
    if (textScale == clamped) return;
    textScale = clamped;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_kTextScale, clamped);
    notifyListeners();
  }

  Future<void> setLiquidGlass(bool value) async {
    if (liquidGlass == value) return;
    liquidGlass = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kLiquidGlass, value);
    notifyListeners();
  }

  Future<void> setHomeCarousel(bool value) async {
    if (homeCarousel == value) return;
    homeCarousel = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kHomeCarousel, value);
    notifyListeners();
  }

  Future<void> setCarouselAutoScroll(bool value) async {
    if (carouselAutoScroll == value) return;
    carouselAutoScroll = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kCarouselAutoScroll, value);
    notifyListeners();
  }

  Future<void> setRecordSearchHistory(bool value) async {
    if (recordSearchHistory == value) return;
    recordSearchHistory = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kRecordSearchHistory, value);
    notifyListeners();
  }

  /// R66：首页双 pill 点按即调（先改内存、写盘、再通知，与本
  /// 文件其余 setter 同一写法；值非法时归 ''，不写脏值）。
  Future<void> setHomeSource(String value) async {
    final normalized = _normalizeHomeSource(value);
    if (homeSource == normalized) return;
    homeSource = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kHomeSource, normalized);
    notifyListeners();
  }
}
