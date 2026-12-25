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
  static const Color lightChip = Color(0xFFE9E9EF);
  static const Color lightText1 = Color(0xFF1A1A1E);
  static const Color lightText2 = Color(0xFF5C5C66);
  static const Color lightText3 = Color(0xFF9A9AA5);

  static ThemeData dark() => ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: pink,
          brightness: Brightness.dark,
          primary: pink,
          secondary: orange,
          // R140：dong 反馈所有按钮底部泛红——粉色种子生成
          // 的 surfaceTint 给按钮/卡片阴影染粉。色调层归零，
          // 阴影回中性黑；粉橙只留品牌点缀本身。
          surfaceTint: Colors.transparent,
        ),
        scaffoldBackgroundColor: darkBackground,
        cardColor: darkSurface,
        dividerColor: const Color(0x14FFFFFF),
        dialogTheme: const DialogThemeData(
          backgroundColor: darkSurface,
          titleTextStyle: TextStyle(
              color: Colors.white, fontSize: 17, fontWeight: FontWeight.w600),
          contentTextStyle: TextStyle(color: Colors.white70, fontSize: 14),
        ),
        bottomSheetTheme: const BottomSheetThemeData(
          backgroundColor: darkSurface,
          modalBackgroundColor: darkSurface,
        ),
        // R140：dong 反馈搜索框聚焦一圈红边与黑底不配。
        // 全 App 输入框聚焦边改柔和毛玻璃白边，光标/选区
        // 同步中性色，不再走粉色 primary。
        inputDecorationTheme: InputDecorationTheme(
          hintStyle: const TextStyle(color: Colors.white38),
          labelStyle: const TextStyle(color: Colors.white70),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: BorderSide(
                color: Colors.white.withValues(alpha: 0.55), width: 1),
          ),
        ),
        textSelectionTheme: TextSelectionThemeData(
          cursorColor: Colors.white70,
          selectionColor: Colors.white.withValues(alpha: 0.24),
          selectionHandleColor: Colors.white70,
        ),
        // R140：按钮阴影中性化，底部不再泛红晕。
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            shadowColor: Colors.black.withValues(alpha: 0.35),
          ),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            shadowColor: Colors.black.withValues(alpha: 0.35),
            surfaceTintColor: Colors.transparent,
          ),
        ),
        listTileTheme: const ListTileThemeData(
          textColor: Colors.white,
          iconColor: Colors.white70,
        ),
        iconTheme: const IconThemeData(color: Colors.white),
        textTheme: const TextTheme(
          bodyLarge: TextStyle(color: Colors.white),
          bodyMedium: TextStyle(color: Colors.white),
          bodySmall: TextStyle(color: Colors.white70),
          titleLarge: TextStyle(color: Colors.white),
          titleMedium: TextStyle(color: Colors.white),
          titleSmall: TextStyle(color: Colors.white),
          labelLarge: TextStyle(color: Colors.white),
          labelMedium: TextStyle(color: Colors.white70),
          labelSmall: TextStyle(color: Colors.white54),
        ),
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
        // R138：dong 反馈设置开关显灰像禁用——主题此前没定义
        // 开关样式，关闭态走 Material 默认灰轨，压在毛玻璃卡上
        // 与真禁用分不清。统一：开=粉轨白钮，关=半透明毛玻璃
        // 轨+亮钮+细描边，真禁用再降透明度，三态可辨。
        switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return Colors.white.withValues(alpha: 0.35);
            }
            return Colors.white;
          }),
          trackColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return Colors.white.withValues(alpha: 0.08);
            }
            if (states.contains(WidgetState.selected)) return pink;
            return Colors.white.withValues(alpha: 0.18);
          }),
          trackOutlineColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return Colors.transparent;
            }
            return Colors.white.withValues(alpha: 0.35);
          }),
        ),
        sliderTheme: SliderThemeData(
          activeTrackColor: pink,
          inactiveTrackColor: Colors.white.withValues(alpha: 0.18),
          thumbColor: Colors.white,
          overlayColor: pink.withValues(alpha: 0.15),
          valueIndicatorColor: pink,
        ),
        chipTheme: ChipThemeData(
          backgroundColor: Colors.white.withValues(alpha: 0.10),
          selectedColor: pink.withValues(alpha: 0.85),
          disabledColor: Colors.white.withValues(alpha: 0.06),
          labelStyle: const TextStyle(color: Colors.white),
          secondaryLabelStyle: const TextStyle(color: Colors.white),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.25)),
          showCheckmark: false,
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
          // R140：同深色，色调层归零防按钮底部泛红/发脏。
          surfaceTint: Colors.transparent,
        ),
        scaffoldBackgroundColor: lightBackground,
        cardColor: lightSurface,
        dividerColor: const Color(0x14000000),
        dialogTheme: const DialogThemeData(
          backgroundColor: lightSurface,
          titleTextStyle: TextStyle(
              color: lightText1, fontSize: 17, fontWeight: FontWeight.w600),
          contentTextStyle: TextStyle(color: lightText2, fontSize: 14),
        ),
        bottomSheetTheme: const BottomSheetThemeData(
          backgroundColor: lightSurface,
          modalBackgroundColor: lightSurface,
        ),
        // R140：同深色口径，浅色聚焦边柔和深色细边。
        inputDecorationTheme: InputDecorationTheme(
          hintStyle: const TextStyle(color: lightText3),
          labelStyle: const TextStyle(color: lightText2),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: BorderSide(
                color: Colors.black.withValues(alpha: 0.35), width: 1),
          ),
        ),
        textSelectionTheme: TextSelectionThemeData(
          cursorColor: lightText2,
          selectionColor: Colors.black.withValues(alpha: 0.14),
          selectionHandleColor: lightText2,
        ),
        filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
            shadowColor: Colors.black.withValues(alpha: 0.18),
          ),
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            shadowColor: Colors.black.withValues(alpha: 0.18),
            surfaceTintColor: Colors.transparent,
          ),
        ),
        listTileTheme: const ListTileThemeData(
          textColor: lightText1,
          iconColor: lightText2,
        ),
        iconTheme: const IconThemeData(color: lightText1),
        textTheme: const TextTheme(
          bodyLarge: TextStyle(color: lightText1),
          bodyMedium: TextStyle(color: lightText1),
          bodySmall: TextStyle(color: lightText2),
          titleLarge: TextStyle(color: lightText1),
          titleMedium: TextStyle(color: lightText1),
          titleSmall: TextStyle(color: lightText1),
          labelLarge: TextStyle(color: lightText1),
          labelMedium: TextStyle(color: lightText2),
          labelSmall: TextStyle(color: lightText2),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: lightBackground,
          foregroundColor: Colors.black87,
          elevation: 0,
          systemOverlayStyle: SystemUiOverlayStyle.dark,
        ),
        // R138：同深色口径（见 dark 注释），浅色关态用半透明
        // 深色轨+白钮+描边，不再是实心灰。
        switchTheme: SwitchThemeData(
          thumbColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return Colors.white.withValues(alpha: 0.6);
            }
            return Colors.white;
          }),
          trackColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return Colors.black.withValues(alpha: 0.06);
            }
            if (states.contains(WidgetState.selected)) return pink;
            return Colors.black.withValues(alpha: 0.16);
          }),
          trackOutlineColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return Colors.transparent;
            }
            return Colors.black.withValues(alpha: 0.20);
          }),
        ),
        sliderTheme: SliderThemeData(
          activeTrackColor: pink,
          inactiveTrackColor: Colors.black.withValues(alpha: 0.12),
          thumbColor: pink,
          overlayColor: pink.withValues(alpha: 0.12),
          valueIndicatorColor: pink,
        ),
        chipTheme: ChipThemeData(
          backgroundColor: Colors.black.withValues(alpha: 0.05),
          selectedColor: pink.withValues(alpha: 0.85),
          disabledColor: Colors.black.withValues(alpha: 0.04),
          labelStyle: const TextStyle(color: lightText1),
          secondaryLabelStyle: const TextStyle(color: Colors.white),
          side: BorderSide(color: Colors.black.withValues(alpha: 0.15)),
          showCheckmark: false,
        ),
      );
}

/// R87 语义色：全 App 浅色适配的统一入口。深色值与历史硬编码
/// 逐一对齐（纯黑底/1C1C22 面/2A2A33 chip/白字三档），深色
/// 视觉零回退；浅色给对应浅底/白面/深字。用法 context.text1
/// 等（变量名 ctx/sheetCtx 同样可用）。海报/视频上叠加文字、
/// 粉色按钮白字、二维码白卡不走这里，保持原色。
extension AppColors on BuildContext {
  bool get isDark => Theme.of(this).brightness == Brightness.dark;

  /// 页面底色（深色纯黑，R48 口径）。
  Color get pageBg =>
      isDark ? AppTheme.darkBackground : AppTheme.lightBackground;

  /// 卡片/分组面。R132：dong 反馈各页卡片实心灰底不好看、
  /// 要毛玻璃透明——面色改半透明（深色 0.55 / 浅色
  /// 0.62），压在页面氛围光晕上透出底色；资源卡与设置
  /// 分组卡另走 GlassCard 带真模糊。弹窗/sheet 用此色时
  /// 压在遮罩上仍可读（深色弹窗多已显式黑罩 0.85）。
  Color get surface => isDark
      ? AppTheme.darkSurface.withValues(alpha: 0.55)
      : AppTheme.lightSurface.withValues(alpha: 0.62);

  /// chip/输入框/次级面。R132 同步半透明，与卡片同为
  /// 毛玻璃观感（深色 0.60 / 浅色 0.75 保输入可读）。
  Color get chip => isDark
      ? AppTheme.darkChip.withValues(alpha: 0.60)
      : AppTheme.lightChip.withValues(alpha: 0.75);

  /// 主文字/主图标。
  Color get text1 => isDark ? Colors.white : AppTheme.lightText1;

  /// 次文字（深色 white70）。
  Color get text2 => isDark ? Colors.white70 : AppTheme.lightText2;

  /// 弱文字/占位（深色 white38）。
  Color get text3 => isDark ? Colors.white38 : AppTheme.lightText3;

  /// 发丝分隔线/描边。
  Color get hairline => isDark
      ? Colors.white.withValues(alpha: 0.08)
      : Colors.black.withValues(alpha: 0.08);
}
