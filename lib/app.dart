import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'core/app_settings.dart';
import 'core/app_toast.dart';
import 'core/logging/app_logger.dart';
import 'core/root_messenger.dart';
import 'data/cache_store.dart';
import 'data/store.dart';
import 'engine/source_manager.dart';
import 'ui/log/log_center_page.dart';
import 'ui/shell/main_shell.dart';
import 'widgets/theme.dart';

/// R76：全 App 固定简体中文 locale。界面本就是中文，固定 locale
/// 而非跟随系统，避免系统语言为英文时文本选择工具栏（复制/全选/
/// 粘贴/剪切/删除等）与 Material/Cupertino 默认文案变回英文。
/// 两个 MaterialApp（正常 / 启动诊断）共用同一组配置。
const Locale _kAppLocale = Locale('zh', 'CN');

const List<LocalizationsDelegate<dynamic>> _kLocalizationsDelegates =
    <LocalizationsDelegate<dynamic>>[
  GlobalMaterialLocalizations.delegate,
  GlobalWidgetsLocalizations.delegate,
  GlobalCupertinoLocalizations.delegate,
];

const List<Locale> _kSupportedLocales = <Locale>[_kAppLocale];

/// 单个启动阶段的失败详情（由 main() 收集）。
class BootFailure {
  const BootFailure({
    required this.phase,
    required this.error,
    required this.stack,
  });

  /// 失败的初始化阶段名。
  final String phase;

  /// 捕获到的异常对象。
  final Object error;

  /// 异常堆栈。
  final StackTrace stack;

  /// 供截图 / 复制使用的完整文本。
  String get fullText {
    final buffer = StringBuffer()
      ..writeln('阶段: $phase')
      ..writeln('异常: $error')
      ..writeln('类型: ${error.runtimeType}')
      ..writeln('堆栈:')
      ..writeln(stack);
    return buffer.toString();
  }
}

/// 启动诊断报告：由 main() 构造并传给 CatFlixApp。
class BootReport {
  const BootReport({
    this.failure,
    this.steps = const <String>[],
  });

  /// 第一个启动失败（null 表示全部初始化成功）。
  final BootFailure? failure;

  /// 各启动阶段的时间线记录。
  final List<String> steps;

  bool get hasError => failure != null;
}

/// MaterialApp 根（T01/T04）。主题、路由、SelectionManager 注入。
class CatFlixApp extends StatefulWidget {
  const CatFlixApp({
    super.key,
    this.store,
    this.manager,
    required this.controlPort,
    this.bootReport = const BootReport(),
    this.cacheStore,
  });

  final Store? store;
  final SourceManager? manager;
  final int controlPort;
  final BootReport bootReport;

  /// R41：首页磁盘快照缓存（main() 构造后注入；为 null 时回退内存占位，
  /// 只用于构造失败的兜底路径）。
  final CacheStore? cacheStore;

  @override
  State<CatFlixApp> createState() => _CatFlixAppState();
}

class _CatFlixAppState extends State<CatFlixApp> {
  /// 用户点击"仍要继续"后置 false，跳过错误页进入正常页面。
  bool _showBootError = true;

  @override
  Widget build(BuildContext context) {
    if (_showBootError && widget.bootReport.hasError) {
      return _buildBootErrorApp();
    }
    return _buildNormalApp();
  }

  Widget _buildNormalApp() {
    // store 在正常路径下必定非空（main 已注入）；?? 兜底保证即使构造失败
    // 也能给出可用页面，绝不因空实例让首帧崩溃。
    final store = widget.store ?? Store();
    final cacheStore = widget.cacheStore ?? CacheStore(MemoryPrefs());
    // R46：监听通用设置——外观模式/字号在设置页改动后整 App 即时
    // 生效（默认仍深色、字号 1.0，与此前硬编码行为一致）。
    return ListenableBuilder(
      listenable: AppSettings.instance,
      builder: (context, _) {
        final settings = AppSettings.instance;
        return MaterialApp(
          title: 'CatFlix',
          debugShowCheckedModeBanner: false,
          // R76：固定中文，文本选择工具栏等系统文案全中文。
          locale: _kAppLocale,
          localizationsDelegates: _kLocalizationsDelegates,
          supportedLocales: _kSupportedLocales,
          // R41：根 messenger key，供页面在 dispose 时收掉残留提示药丸。
          scaffoldMessengerKey: rootMessengerKey,
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: switch (settings.themeMode) {
            'light' => ThemeMode.light,
            'system' => ThemeMode.system,
            _ => ThemeMode.dark,
          },
          home: MainShell(store: store, cacheStore: cacheStore),
          routes: <String, WidgetBuilder>{
            '/logs': (_) => const LogCenterPage(),
          },
          onUnknownRoute: (settings) => MaterialPageRoute<void>(
            builder: (_) => MainShell(store: store, cacheStore: cacheStore),
          ),
          builder: (context, child) {
            // 全局未捕获 Flutter 错误写入日志（L01）。
            FlutterError.onError = (details) {
              FlutterError.presentError(details);
              AppLogger.instance.error(
                // R78：带 context/library 定性（如图片 TLS 异常
                // 无上下文无法定位来源）。
                'context=${details.context} library=${details.library} '
                '${details.exceptionAsString()}\n${details.stack ?? ''}',
                screen: '全局',
                operation: 'flutterError',
              );
            };
            // R46：全局字号缩放叠加到 MediaQuery（设置 → 外观 →
            // 字体与字号，0.85–1.3）；其余 MediaQuery 字段原样保留。
            return MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: TextScaler.linear(settings.textScale),
              ),
              child: child ?? const SizedBox(),
        );
      },
        );
      },
    );
  }

  MaterialApp _buildBootErrorApp() {
    final canContinue = widget.store != null && widget.manager != null;
    return MaterialApp(
      title: 'CatFlix 启动诊断',
      debugShowCheckedModeBanner: false,
      // R76：与正常 App 同一中文 locale（本页 SelectableText 长按
      // 复制菜单同样中文化）。
      locale: _kAppLocale,
      localizationsDelegates: _kLocalizationsDelegates,
      supportedLocales: _kSupportedLocales,
      theme: AppTheme.dark(),
      home: BootErrorPage(
        report: widget.bootReport,
        canContinue: canContinue,
        onContinue: canContinue
            ? () => setState(() => _showBootError = false)
            : null,
      ),
    );
  }
}

/// 启动失败诊断页：红底 + 完整错误文本与堆栈 + 一键复制 + 可选"仍要继续"。
class BootErrorPage extends StatelessWidget {
  const BootErrorPage({
    super.key,
    required this.report,
    required this.canContinue,
    this.onContinue,
  });

  final BootReport report;
  final bool canContinue;
  final VoidCallback? onContinue;

  @override
  Widget build(BuildContext context) {
    final failure = report.failure;
    final buffer = StringBuffer()
      ..writeln('CatFlix v64 启动诊断')
      ..writeln('（首帧渲染前发生异常，请截图本页或复制全文反馈）')
      ..writeln()
      ..writeln('【失败阶段】${failure?.phase ?? '未知'}')
      ..writeln('【异常】${failure?.error ?? '未知'}')
      ..writeln('【类型】${failure?.error.runtimeType ?? '未知'}')
      ..writeln('【堆栈】')
      ..writeln(failure?.stack ?? '无')
      ..writeln()
      ..writeln('【启动时间线】')
      ..writeln(report.steps.join('\n'));
    final text = buffer.toString();

    return Scaffold(
      backgroundColor: const Color(0xFFB71C1C),
      appBar: AppBar(
        backgroundColor: const Color(0xFF8E0000),
        foregroundColor: Colors.white,
        automaticallyImplyLeading: false,
        title: const Text('启动失败 · 请截图反馈'),
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(
                'App 在首帧渲染前发生异常，下面是完整诊断信息。',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 14,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            Expanded(
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 12),
                padding: const EdgeInsets.all(12),
                color: const Color(0x33000000),
                child: SingleChildScrollView(
                  child: SelectableText(
                    text,
                    style: const TextStyle(
                      color: Colors.white,
                      fontFamily: 'monospace',
                      fontSize: 11,
                      height: 1.35,
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  FilledButton.icon(
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.white,
                      foregroundColor: const Color(0xFF8E0000),
                    ),
                    onPressed: () {
                      Clipboard.setData(ClipboardData(text: text));
                      showAppToast(context, '已复制启动错误全文');
                    },
                    icon: const Icon(Icons.copy),
                    label: const Text('复制错误全文'),
                  ),
                  if (canContinue && onContinue != null) ...<Widget>[
                    const SizedBox(height: 8),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        side: const BorderSide(color: Colors.white70),
                      ),
                      onPressed: onContinue,
                      icon: const Icon(Icons.arrow_forward),
                      label: const Text('仍要继续（部分功能可能不可用）'),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
