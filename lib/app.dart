import 'package:flutter/material.dart';

import 'core/logging/app_logger.dart';
import 'data/store.dart';
import 'engine/source_manager.dart';
import 'ui/log/log_center_page.dart';
import 'ui/shell/main_shell.dart';
import 'widgets/theme.dart';

/// MaterialApp 根（T01/T04）。主题、路由、SelectionManager 注入。
class CatFlixApp extends StatelessWidget {
  const CatFlixApp({
    super.key,
    required this.store,
    required this.manager,
    required this.controlPort,
  });

  final Store store;
  final SourceManager manager;
  final int controlPort;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'CatFlix',
      debugShowCheckedModeBanner: false,
      theme: AppTheme.dark(),
      darkTheme: AppTheme.dark(),
      themeMode: ThemeMode.dark,
      home: MainShell(store: store),
      routes: <String, WidgetBuilder>{
        '/logs': (_) => const LogCenterPage(),
      },
      onUnknownRoute: (settings) => MaterialPageRoute<void>(
        builder: (_) => MainShell(store: store),
      ),
      builder: (context, child) {
        // 全局未捕获 Flutter 错误写入日志（L01）。
        FlutterError.onError = (details) {
          FlutterError.presentError(details);
          AppLogger.instance.error(
            '${details.exceptionAsString()}\n${details.stack ?? ''}',
            screen: '全局',
            operation: 'flutterError',
          );
        };
        return child ?? const SizedBox();
      },
    );
  }
}
