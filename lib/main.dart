import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import 'app.dart';
import 'core/channels/cat_bridge.dart';
import 'core/config/app_config.dart';
import 'data/store.dart';
import 'engine/runtime.dart';
import 'engine/source_manager.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // MPV 初始化（Q2/P01）。必须在 runApp 前调用。
  MediaKit.ensureInitialized();

  // 竖屏优先，播放页可横屏（由 PlayerPage 侧临时放开）。
  await SystemChrome.setPreferredOrientations(<DeviceOrientation>[
    DeviceOrientation.portraitUp,
    DeviceOrientation.portraitDown,
  ]);

  // 建立唯一运行时实例：Store + SourceManager，注入到全局 AppRuntime。
  final store = Store();
  final manager = SourceManager();
  AppRuntime.instance.inject(manager: manager, store: store);

  // G2 关键：换源成功后 sourceChanged → Store.setSites，菜单/搜索池当场刷新。
  manager.onSourceChanged.listen((snapshot) {
    store.setSites(snapshot.sites);
    store.setActiveSource(snapshot.activeId);
  });

  // 引擎事件流（L02），早于 runApp 建立监听。
  CatBridge.instance.initEventStream();

  runApp(CatFlixApp(
    store: store,
    manager: manager,
    controlPort: AppConfig.controlPort,
  ));
}
