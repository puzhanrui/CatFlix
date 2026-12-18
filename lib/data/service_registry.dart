import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../core/logging/app_logger.dart';
import '../core/models/live_source.dart';
import '../engine/python_service_source.dart';
import 'live_registry.dart';

/// R126：独立服务（dong 2026-12-18 想法）：ysp 这类服务型
/// py 文件单独建服务、开关启停常驻本地端口，订阅地址
/// http://127.0.0.1:端口/all.m3u 一键加进直播订阅列表，
/// 点频道时服务已热、不用冷启动等拉取。
///
/// 与既有「服务型 PY 源」共用 PythonServiceSource 引擎
/// （runpy/位置端口/--no-engine/--data-dir 不变），区别
/// 只在 standalone 标记：独立服务不随换源停服。引擎是
/// 单例，同一时间只跑一个服务，启另一个会停前一个，
/// 服务页状态如实显示。保存后保持关闭，由用户启动
/// （照 dong 参考截图语义），冷启动不自动拉起。
class PyServiceEntry {
  const PyServiceEntry({
    required this.id,
    required this.name,
    required this.fileName,
    required this.path,
    this.remoteUrl = '',
    this.fixedPort = 49817,
    this.autoStart = false,
  });

  final String id;
  final String name;
  final String fileName;

  /// 沙盒内 py 文件绝对路径（导入/下载时复制进来）。
  final String path;

  /// 远程链接来源（本地导入为空串），服务页照截图显示。
  final String remoteUrl;

  /// R128：固定端口（dong 要求订阅地址稳定、重启不变）。
  /// 默认 49817，服务页可改；被占用时启动明确报错，
  /// 不偷偷换端口（换了订阅地址就变了）。
  final int fixedPort;

  /// R128：打开自动启动（App 打开时自动启动该服务）。
  final bool autoStart;

  PyServiceEntry copyWith({int? fixedPort, bool? autoStart}) =>
      PyServiceEntry(
        id: id,
        name: name,
        fileName: fileName,
        path: path,
        remoteUrl: remoteUrl,
        fixedPort: fixedPort ?? this.fixedPort,
        autoStart: autoStart ?? this.autoStart,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'name': name,
        'fileName': fileName,
        'path': path,
        'remoteUrl': remoteUrl,
        'fixedPort': fixedPort,
        'autoStart': autoStart,
      };

  factory PyServiceEntry.fromJson(Map<String, dynamic> json) =>
      PyServiceEntry(
        id: (json['id'] ?? '').toString(),
        name: (json['name'] ?? '').toString(),
        fileName: (json['fileName'] ?? '').toString(),
        path: (json['path'] ?? '').toString(),
        remoteUrl: (json['remoteUrl'] ?? '').toString(),
        fixedPort: (json['fixedPort'] as num?)?.toInt() ?? 49817,
        autoStart: json['autoStart'] == true,
      );
}

class ServiceRegistry extends ChangeNotifier with WidgetsBindingObserver {
  ServiceRegistry._();

  static final ServiceRegistry instance = ServiceRegistry._();

  static const String _prefsKey = 'py.services.v1';
  static const MethodChannel _pickerChannel =
      MethodChannel('com.catflix.catflix/document_picker');

  List<PyServiceEntry> _services = const <PyServiceEntry>[];
  bool _loaded = false;
  String _busyId = '';
  String _lastError = '';

  List<PyServiceEntry> get services => List.unmodifiable(_services);
  String get busyId => _busyId;
  String get lastError => _lastError;

  PythonServiceSource get _engine => PythonServiceSource.instance;

  bool isRunning(PyServiceEntry s) =>
      _engine.running && _engine.entryId == s.id;

  int get runningCount =>
      _services.where(isRunning).length;

  /// 运行中服务的订阅地址；未运行为空串（端口未定不编造）。
  String subscriptionUrl(PyServiceEntry s) =>
      isRunning(s) ? _engine.playlistUrl : '';

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    WidgetsBinding.instance.addObserver(this);
    _engine.addListener(() => notifyListeners());
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          _services = <PyServiceEntry>[
            for (final item in decoded)
              if (item is Map)
                PyServiceEntry.fromJson(
                    Map<String, dynamic>.from(item)),
          ].where((s) => s.id.isNotEmpty && s.path.isNotEmpty).toList();
        }
      }
      AppLogger.instance.info(
        '独立服务列表已恢复[stage=py-service-registry] '
        'count=${_services.length}',
        screen: '服务',
        operation: 'restore',
      );
      notifyListeners();
      // R128：打开自动启动的服务，App 打开即启动（引擎
      // 单例，只启第一个标记的，其余如实记日志）。
      final auto = _services.where((e) => e.autoStart).toList();
      if (auto.isNotEmpty) {
        if (auto.length > 1) {
          AppLogger.instance.warn(
            '多个服务开了自动启动，只启第一个'
            '[stage=py-service-autostart] count=${auto.length}',
            screen: '服务',
            operation: 'autostart',
          );
        }
        unawaited(() async {
          try {
            await setRunning(auto.first, true);
            AppLogger.instance.info(
              '自动启动服务已拉起[stage=py-service-autostart] '
              'name=${auto.first.name} port=${auto.first.fixedPort}',
              screen: '服务',
              operation: 'autostart',
            );
          } catch (e) {
            AppLogger.instance.warn(
              '自动启动服务失败[stage=py-service-autostart]: $e',
              screen: '服务',
              operation: 'autostart',
            );
          }
        }());
      }
    } catch (e) {
      AppLogger.instance.warn(
        '独立服务列表恢复失败[stage=py-service-registry]: $e',
        screen: '服务',
        operation: 'restore',
      );
    }
  }

  /// 回前台：服务被系统挂起/杀掉时自动重启（用户开着的
  /// 才重启，手动关掉的不拉起）。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final running = _services.where(isRunning).toList();
    if (running.isEmpty) return;
    unawaited(() async {
      if (await _engine.checkHealth()) return;
      AppLogger.instance.warn(
        '回前台服务健康检查失败，自动重启'
        '[stage=py-service-resume-restart] name=${running.first.name}',
        screen: '服务',
        operation: 'resume',
      );
      try {
        await _engine.restartCurrent();
      } catch (e) {
        _lastError = '服务自动重启失败：$e';
        notifyListeners();
      }
    }());
  }

  Future<Directory> _serviceDir(String id) async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory('${docs.path}/py-services/$id');
    await dir.create(recursive: true);
    return dir;
  }

  String _nameFromFile(String fileName) =>
      fileName.replaceAll(RegExp(r'\.py$', caseSensitive: false), '');

  /// 从本地导入 py 建服务（系统文件选择器，复制进沙盒）。
  /// 返回 null = 用户取消；抛错由 UI 如实 toast。
  Future<PyServiceEntry?> importFromFile() async {
    final docs = await getApplicationDocumentsDirectory();
    final staging =
        Directory('${docs.path}/py-services/.staging-${const Uuid().v4()}');
    await staging.create(recursive: true);
    try {
      final raw = await _pickerChannel.invokeMethod<dynamic>('pickFiles', {
        'destDir': staging.path,
        'allowMultiple': false,
      });
      String name = '';
      String path = '';
      if (raw is List && raw.isNotEmpty && raw.first is Map) {
        final item = raw.first as Map;
        name = (item['name'] ?? '').toString();
        path = (item['path'] ?? '').toString();
      }
      if (name.isEmpty || path.isEmpty) return null;
      if (!name.toLowerCase().endsWith('.py')) {
        throw '只支持 .py 服务文件（选的是 $name）';
      }
      final bytes = await File(path).readAsBytes();
      return _register(name, bytes, remoteUrl: '');
    } finally {
      try {
        if (await staging.exists()) await staging.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// 远程链接建服务：下载 py 落沙盒，保存后保持关闭。
  Future<PyServiceEntry> addFromUrl(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw '链接格式不对，填 http/https 的 .py 直链';
    }
    final fileName = uri.pathSegments.isEmpty
        ? 'service.py'
        : uri.pathSegments.last;
    if (!fileName.toLowerCase().endsWith('.py')) {
      throw '链接不是 .py 文件（$fileName）';
    }
    final resp = await http
        .get(uri)
        .timeout(const Duration(seconds: 60));
    if (resp.statusCode != 200) {
      throw '下载失败 HTTP ${resp.statusCode}';
    }
    return _register(fileName, resp.bodyBytes, remoteUrl: url.trim());
  }

  /// 直接编写代码建服务：粘贴的 py 代码落沙盒。
  Future<PyServiceEntry> addFromCode(String name, String code) async {
    final fileName = name.trim().isEmpty
        ? 'service.py'
        : (name.trim().toLowerCase().endsWith('.py')
            ? name.trim()
            : '${name.trim()}.py');
    return _register(fileName, utf8.encode(code), remoteUrl: '');
  }

  Future<PyServiceEntry> _register(
    String fileName,
    List<int> bytes, {
    required String remoteUrl,
  }) async {
    final shape =
        classifyPySourceText(utf8.decode(bytes, allowMalformed: true));
    if (!shape.hasHttpServer && !shape.hasServeForever) {
      throw '这个 py 不是 HTTP 服务型脚本（没找到 HTTP 服务特征），'
          '建不了服务；蜘蛛型 PY 源请去资源页添加';
    }
    final id = 'svc-${const Uuid().v4()}';
    final dir = await _serviceDir(id);
    final file = File('${dir.path}/$fileName');
    await file.writeAsBytes(bytes, flush: true);
    var port = 49817;
    while (_services.any((e) => e.fixedPort == port)) {
      port++;
    }
    final entry = PyServiceEntry(
      id: id,
      name: _nameFromFile(fileName),
      fileName: fileName,
      path: file.path,
      remoteUrl: remoteUrl,
      fixedPort: port,
    );
    _services = <PyServiceEntry>[..._services, entry];
    await _persist();
    AppLogger.instance.info(
      '独立服务已建[stage=py-service-create] name=${entry.name} '
      'file=$fileName remote=${remoteUrl.isNotEmpty} '
      'shape=${shape.summary}',
      screen: '服务',
      operation: 'create',
    );
    notifyListeners();
    return entry;
  }

  /// 开关启停。启动成功返回订阅地址；失败抛可读错误。
  Future<String> setRunning(PyServiceEntry s, bool on) async {
    _busyId = s.id;
    _lastError = '';
    notifyListeners();
    try {
      if (!on) {
        await _engine.stop(reason: '服务页手动关闭');
        return '';
      }
      final shape = await classifyPyFile(s.path);
      final source = await _engine.start(
        entryId: s.id,
        entryName: s.name,
        path: s.path,
        shape: shape,
        standalone: true,
        fixedPort: s.fixedPort,
      );
      AppLogger.instance.info(
        '独立服务已启动[stage=py-service-start] name=${s.name} '
        'port=${_engine.port}',
        screen: '服务',
        operation: 'start',
      );
      // R128：已在直播订阅列表的服务，启动/改端口重启后
      // 订阅地址自动同步更新，不用重新添加。
      if (LiveRegistry.instance.sources.any(
          (e) => e.origin == 'service' && e.name == s.name)) {
        await LiveRegistry.instance.addOrUpdateServiceSource(
          LiveSourceEntry(
              name: s.name, url: source.url, origin: 'service'),
        );
      }
      return source.url;
    } catch (e) {
      _lastError = e.toString();
      rethrow;
    } finally {
      _busyId = '';
      notifyListeners();
    }
  }

  /// R128：改固定端口/自动启动，持久化。端口改动下次
  /// 启动生效（运行中不热换，订阅地址保持当前端口）。
  Future<void> updateSettings(
    PyServiceEntry s, {
    int? fixedPort,
    bool? autoStart,
  }) async {
    _services = <PyServiceEntry>[
      for (final e in _services)
        if (e.id == s.id)
          e.copyWith(fixedPort: fixedPort, autoStart: autoStart)
        else
          e,
    ];
    await _persist();
    notifyListeners();
  }

  /// 一键添加到直播订阅列表（同名服务源更新地址不重复加）。
  Future<void> addToLiveSubscriptions(PyServiceEntry s) async {
    final url = subscriptionUrl(s);
    if (url.isEmpty) throw '服务还没运行，先打开开关再添加';
    await LiveRegistry.instance.addOrUpdateServiceSource(
      LiveSourceEntry(name: s.name, url: url, origin: 'service'),
    );
    // R129：添加后回读校验，真的进了直播列表才报成功，
    // 不再无条件 toast「已添加」。
    final added = LiveRegistry.instance.sources.any((e) =>
        e.origin == 'service' && e.name == s.name && e.url == url);
    if (!added) throw '添加后未在直播列表中找到，请重试';
    AppLogger.instance.info(
      '服务订阅已加入直播列表[stage=py-service-subscribe] '
      'name=${s.name}',
      screen: '服务',
      operation: 'subscribe',
    );
  }

  Future<void> delete(PyServiceEntry s) async {
    if (_engine.entryId == s.id) {
      await _engine.forget(s.id);
    }
    _services = _services.where((e) => e.id != s.id).toList();
    await LiveRegistry.instance.removeServiceSource(s.name);
    try {
      final dir = File(s.path).parent;
      if (await dir.exists()) await dir.delete(recursive: true);
    } catch (_) {}
    await _persist();
    notifyListeners();
  }

  Future<List<String>> logTail(PyServiceEntry s) async {
    if (_engine.entryId != s.id) return const <String>[];
    return _engine.logTail();
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode(_services.map((s) => s.toJson()).toList()),
      );
    } catch (e) {
      AppLogger.instance.warn(
        '独立服务列表持久化失败[stage=py-service-registry]: $e',
        screen: '服务',
        operation: 'persist',
      );
    }
  }
}
