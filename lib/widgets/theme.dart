import 'package:flutter/material.dart';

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

  static const Color darkBackground = Color(0xFF101014);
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
        ),
      );
}
