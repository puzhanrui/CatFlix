import '../data/store.dart';
import 'engine_bootstrap.dart';
import 'source_manager.dart';

/// 全局运行时注入点：App 启动时注入唯一的 SourceManager / Store 实例。
/// 所有页面/客户端共享同一实例，保证动态端口单一真相源（架构 §9）。
class AppRuntime {
  AppRuntime._();

  static final AppRuntime instance = AppRuntime._();

  SourceManager? _manager;
  Store? _store;
  EngineBootstrap? _bootstrap;

  SourceManager get manager => _manager ??= SourceManager();
  Store get store => _store ??= Store();

  /// 引擎引导器（懒绑定当前 manager）。
  EngineBootstrap get bootstrap => _bootstrap ??= EngineBootstrap(manager);

  void inject({required SourceManager manager, required Store store}) {
    _manager = manager;
    _store = store;
  }

  bool get isInjected => _manager != null && _store != null;
}
