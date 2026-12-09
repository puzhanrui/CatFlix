import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// 主题（Q5：功能等价 + 观感接近，照 v63 AppTheme 粉→橙强调色）。
class AppTheme {
  AppTheme._();

  static const Color pink = Color(0xFFFF2D78);
  static const Color orange = Color(0xFFFF8A3D);
  static const Color accent = pink;

  static const Gradient accentGradient = LinearGradient(
    colors: [pink, orange],
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
  );

  /// R48 顶部黑边根因：旧值 0xFF101014（深灰）是主题
  /// scaffoldBackgroundColor，MainShell 的 SafeArea 把各页压到状态栏
  /// 以下，状态栏条带露出这层深灰，而媒体/我的/详情/播放页本体是
  /// 纯黑，交界成一条黑边（帧实测：状态栏区 RGB≈17,16,22，页面
  /// 纯黑）。biecuile 全 App 纯黑底，故深色背景统一为纯黑；卡片面
  /// darkSurface/darkChip 不变，靠面色与黑底拉开层次。靠主题底色的
  /// 页（资源/设置/搜索/配置等）随之整页纯黑，顶部不再有色差。
  /// 播放页本体本就是纯黑，此改动对它无视觉影响。
  static const Color darkBackground = Colors.black;
  static const Color darkSurface = Color(0xFF1C1C22);
  static const Color darkChip = Color(0xFF2A2A33);
  static const Color lightBackground = Color(0xFFF7F7FA);
  static const Color lightSurface = Color(0xFFFFFFFF);

  static ThemeData dark() => ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: pink,
          brightness: Brightness.dark,
          primary: pink,
          secondary: orange,
        ),
        scaffoldBackgroundColor: darkBackground,
        cardColor: darkSurface,
        appBarTheme: const AppBarTheme(
          backgroundColor: darkBackground,
          foregroundColor: Colors.white,
          elevation: 0,
          // R48：黑底上状态栏图标强制白色，与页面背景同色无边。
          systemOverlayStyle: SystemUiOverlayStyle.light,
        ),
        bottomNavigationBarTheme: const BottomNavigationBarThemeData(
          backgroundColor: Colors.transparent,
        ),
      );

  static ThemeData light() => ThemeData(
        useMaterial3: true,
        brightness: Brightness.light,
        colorScheme: ColorScheme.fromSeed(
          seedColor: pink,
          brightness: Brightness.light,
          primary: pink,
          secondary: orange,
        ),
        scaffoldBackgroundColor: lightBackground,
        cardColor: lightSurface,
        appBarTheme: const AppBarTheme(
          backgroundColor: lightBackground,
          foregroundColor: Colors.black87,
          elevation: 0,
          systemOverlayStyle: SystemUiOverlayStyle.dark,
        ),
      );
}
