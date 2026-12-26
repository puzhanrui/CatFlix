import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../core/logging/app_logger.dart';

/// R79：封面磁盘缓存图片（媒体页 hero + 栏目卡专用起步）。
///
/// 背景：TMDB/豆瓣封面此前全走 NetworkImage，无磁盘缓存，
/// 冷启动 hero 与栏目卡要等网络 1–2s 才出图（内存 image
/// cache 随进程消亡）。本组件用 path_provider 缓存目录
/// 手写文件缓存（不加新依赖）：
/// - 先显磁盘缓存图（有则首帧后即出，不等网络）；
/// - 缓存过期（>7 天）时后台下载刷新写盘，成功后无缝
///   换新图；未过期不发网络请求（封面 URL 内容不变，
///   TMDB 路径含 hash、豆瓣图床地址稳定）；
/// - 无缓存时下载期间显 [placeholder]（与旧 loadingBuilder
///   兜底一致），下载失败显 [errorBuilder]（旧 errorBuilder
///   的日志 + 占位原样保留在调用方）；
/// - 有缓存但刷新失败：继续显缓存图，不报错、不闪占位；
/// - 文件名 = sha256(url) + 原扩展名；总上限 200MB，
///   超限按修改时间删最旧至 160MB（写盘后异步触发，
///   每进程至多一轮在跑）；
/// - 下载走 dart:io HttpClient，main() 的 HttpOverrides
///   默认 iPhone UA 照常生效，[headers]（Referer 等
///   picHeadersFor 规则）原样带上，与 NetworkImage 一致；
/// - 只缓存魔数校验通过的图片字节（jpeg/png/webp/gif），
///   200 的 HTML 错误页不落盘。
///
/// 复用说明：详情页/我的页/下载页海报仍走 Image.network
/// （本轮范围只覆盖媒体页 hero + 栏目卡）；后续要扩，
/// 把那三处换成本组件即可，headers/占位/圆角都在调用方。
class CachedCoverImage extends StatefulWidget {
  const CachedCoverImage({
    super.key,
    required this.url,
    this.headers,
    this.fit = BoxFit.cover,
    this.filterQuality = FilterQuality.medium,
    this.cacheWidth,
    this.cacheHeight,
    required this.placeholder,
    this.errorBuilder,
  });

  final String url;

  /// 与旧 Image.network(headers:) 完全一致（如豆瓣 Referer）。
  final Map<String, String>? headers;
  final BoxFit fit;

  /// R129：hero 大图传 high，缩放采样更细（默认 low
  /// 放大时发糊）；栏目卡默认 medium。
  final FilterQuality filterQuality;

  /// Decode at the display resolution instead of retaining full-size poster pixels.
  final int? cacheWidth;
  final int? cacheHeight;

  /// 无缓存且下载中（或 url 为空）时的占位，调用方原样传入
  /// 旧 loadingBuilder 的兜底 widget。
  final Widget placeholder;

  /// 无缓存且下载失败时的兜底（调用方在此记日志 + 给占位，
  /// 与旧 errorBuilder 语义一致）；不传则回落 [placeholder]。
  final Widget Function(BuildContext context, Object error)? errorBuilder;

  @override
  State<CachedCoverImage> createState() => _CachedCoverImageState();
}

class _CachedCoverImageState extends State<CachedCoverImage> {
  Uint8List? _bytes;
  Object? _error;

  /// errorBuilder 只调用一次（调用方在里面记日志，父级
  /// rebuild 时不能反复记）；之后直接显 placeholder。
  bool _errorShown = false;

  /// 坏缓存只删一次，同理防 rebuild 反复触发。
  bool _evicted = false;

  /// 当前 state 对应的 url，didUpdateWidget 换图时防旧
  /// 异步结果回填到新图上。
  String _loadedUrl = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant CachedCoverImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.url != oldWidget.url) {
      _bytes = null;
      _error = null;
      _errorShown = false;
      _evicted = false;
      _load();
    }
  }

  Future<void> _load() async {
    final url = widget.url;
    _loadedUrl = url;
    if (url.isEmpty) return;
    final result = await _CoverDiskCache.instance.load(url, widget.headers);
    if (!mounted || _loadedUrl != url) return;
    setState(() {
      _bytes = result.bytes;
      _error = result.error;
    });
    // 有缓存图但已过期：后台刷新，成功后换新图；失败
    // 静默保留缓存图（load 已把刷新 future 交回来）。
    final refresh = result.refresh;
    if (refresh != null) {
      final fresh = await refresh;
      if (!mounted || _loadedUrl != url || fresh == null) return;
      setState(() => _bytes = fresh);
    }
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes != null) {
      return Image.memory(
        bytes,
        fit: widget.fit,
        filterQuality: widget.filterQuality,
        cacheWidth: widget.cacheWidth,
        cacheHeight: widget.cacheHeight,
        gaplessPlayback: true,
        // 磁盘缓存字节若已损坏（魔数过但解码失败），回落
        // 占位并删坏文件，下次挂载重新下载。
        errorBuilder: (_, __, ___) {
          if (!_evicted) {
            _evicted = true;
            _CoverDiskCache.instance.evict(widget.url);
          }
          return widget.placeholder;
        },
      );
    }
    final error = _error;
    if (error != null && widget.errorBuilder != null && !_errorShown) {
      _errorShown = true;
      return widget.errorBuilder!(context, error);
    }
    return widget.placeholder;
  }
}

/// 一次 load 的结果：[bytes] 为可立即显示的字节（缓存或
/// 刚下载）；[refresh] 非空表示缓存已过期、后台刷新在跑，
/// 完成值非空时调用方换新图；[error] 仅在无缓存且下载
/// 失败时非空。
class _CoverLoadResult {
  const _CoverLoadResult({this.bytes, this.refresh, this.error});

  final Uint8List? bytes;
  final Future<Uint8List?>? refresh;
  final Object? error;
}

class _CoverDiskCache {
  _CoverDiskCache._();
  static final _CoverDiskCache instance = _CoverDiskCache._();

  static const String _dirName = 'cover_cache';
  static const int _maxBytes = 200 * 1024 * 1024;
  static const int _pruneToBytes = 160 * 1024 * 1024;
  static const Duration _freshFor = Duration(days: 7);
  static const Duration _downloadTimeout = Duration(seconds: 15);
  static const int _maxConcurrentDownloads = 4;
  static const int _maxImageBytes = 12 * 1024 * 1024;

  Directory? _dir;
  Future<Directory>? _dirFuture;

  /// 同一 url 并发挂载（hero 与栏目卡同图、列表重建）
  /// 合并为一次磁盘读/下载。
  final Map<String, Future<_CoverLoadResult>> _inFlight =
      <String, Future<_CoverLoadResult>>{};

  bool _pruning = false;
  int _activeDownloads = 0;
  final Queue<Completer<void>> _downloadWaiters = Queue<Completer<void>>();

  // R80：封面缓存聚合计数（真机核对冷启动命中率用）。
  // 节流：累计 20 次事件或距上次日志 ≥10s 才记一条
  // stage 日志，不逐图刷屏；只记计数，不记 URL。
  int _statHitFresh = 0;
  int _statHitStale = 0;
  int _statMissDownloaded = 0;
  int _statFailed = 0;
  int _statPending = 0;
  DateTime? _statLastLog;

  void _stat(String kind) {
    switch (kind) {
      case 'hitFresh':
        _statHitFresh++;
      case 'hitStale':
        _statHitStale++;
      case 'missDownloaded':
        _statMissDownloaded++;
      default:
        _statFailed++;
    }
    _statPending++;
    final now = DateTime.now();
    final last = _statLastLog;
    if (_statPending < 20 &&
        last != null &&
        now.difference(last) < const Duration(seconds: 10)) {
      return;
    }
    _statPending = 0;
    _statLastLog = now;
    AppLogger.instance.info(
      '[stage=cover-cache] hitFresh=$_statHitFresh '
      'hitStale=$_statHitStale missDownloaded=$_statMissDownloaded '
      'failed=$_statFailed',
      screen: '媒体',
      operation: 'cover-cache',
    );
  }

  Future<Directory> _cacheDir() {
    final dir = _dir;
    if (dir != null) return Future<Directory>.value(dir);
    return _dirFuture ??= () async {
      final base = await getApplicationCacheDirectory();
      final d = Directory('${base.path}/$_dirName');
      if (!await d.exists()) await d.create(recursive: true);
      _dir = d;
      return d;
    }();
  }

  File _fileFor(Directory dir, String url) {
    final hash = sha256.convert(utf8.encode(url)).toString();
    return File('${dir.path}/$hash${_extensionOf(url)}');
  }

  static String _extensionOf(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    for (final ext in const ['.jpg', '.jpeg', '.png', '.webp', '.gif']) {
      if (path.endsWith(ext)) return ext == '.jpeg' ? '.jpg' : ext;
    }
    return '.img';
  }

  Future<_CoverLoadResult> load(String url, Map<String, String>? headers) {
    final pending = _inFlight[url];
    if (pending != null) return pending;
    late final Future<_CoverLoadResult> fut;
    fut = _loadInternal(url, headers).whenComplete(() {
      if (identical(_inFlight[url], fut)) _inFlight.remove(url);
    });
    _inFlight[url] = fut;
    return fut;
  }

  Future<_CoverLoadResult> _loadInternal(
      String url, Map<String, String>? headers) async {
    try {
      final dir = await _cacheDir();
      final file = _fileFor(dir, url);
      if (await file.exists()) {
        final fileLength = await file.length();
        final bytes = fileLength <= _maxImageBytes
            ? await file.readAsBytes()
            : Uint8List(0);
        if (bytes.isNotEmpty && _looksLikeImage(bytes)) {
          final age = DateTime.now().difference(await file.lastModified());
          if (age < _freshFor) {
            _stat('hitFresh');
            return _CoverLoadResult(bytes: bytes);
          }
          _stat('hitStale');
          // 过期：先显缓存，后台刷新写盘。
          return _CoverLoadResult(
            bytes: bytes,
            refresh: _downloadAndStore(url, headers, file)
                .then((r) => r.bytes),
          );
        }
        // 空/坏缓存删掉，走下载。
        await _deleteQuietly(file);
      }
      final fresh = await _downloadAndStore(url, headers, file);
      if (fresh.bytes != null) {
        _stat('missDownloaded');
        return _CoverLoadResult(bytes: fresh.bytes);
      }
      _stat('failed');
      // 错误对象带 HTTP 状态码（调用方日志沿用旧
      // NetworkImageLoadException 的 statusCode 诊断口径）。
      return _CoverLoadResult(error: fresh.error ?? 'cover download failed');
    } catch (e) {
      return _CoverLoadResult(error: e);
    }
  }

  Future<void> _acquireDownloadSlot() async {
    if (_activeDownloads < _maxConcurrentDownloads) {
      _activeDownloads++;
      return;
    }
    final waiter = Completer<void>();
    _downloadWaiters.addLast(waiter);
    await waiter.future;
  }

  void _releaseDownloadSlot() {
    if (_downloadWaiters.isNotEmpty) {
      _downloadWaiters.removeFirst().complete();
    } else {
      _activeDownloads--;
    }
  }

  /// 限制并发与单张图片字节数，避免快速滚动时同时创建过多连接，
  /// 或异常大图抬高瞬时内存。写盘仍使用临时文件 + rename。
  Future<({Uint8List? bytes, Object? error})> _downloadAndStore(
      String url, Map<String, String>? headers, File file) async {
    await _acquireDownloadSlot();
    HttpClient? client;
    try {
      client = HttpClient();
      final request = await client.getUrl(Uri.parse(url));
      headers?.forEach(request.headers.set);
      final response = await request.close().timeout(_downloadTimeout);
      if (response.statusCode != 200) {
        try {
          await response.drain<void>();
        } catch (_) {}
        return (bytes: null, error: 'HTTP ${response.statusCode}');
      }
      final declaredLength = response.contentLength;
      if (declaredLength > _maxImageBytes) {
        await response.drain<void>();
        return (bytes: null, error: 'image too large (${declaredLength} B)');
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(_downloadTimeout)) {
        if (builder.length + chunk.length > _maxImageBytes) {
          return (bytes: null, error: 'image exceeds $_maxImageBytes B');
        }
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty || !_looksLikeImage(bytes)) {
        return (bytes: null, error: 'not an image (${bytes.length} B)');
      }
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      await tmp.rename(file.path);
      unawaited(_pruneIfNeeded());
      return (bytes: bytes, error: null);
    } catch (e) {
      return (bytes: null, error: e);
    } finally {
      client?.close(force: true);
      _releaseDownloadSlot();
    }
  }

  /// 解码失败的坏缓存删除（下次挂载重新下载）。
  void evict(String url) {
    unawaited(() async {
      try {
        final dir = await _cacheDir();
        await _deleteQuietly(_fileFor(dir, url));
      } catch (_) {}
    }());
  }

  Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// 总量超 200MB 时按修改时间删最旧至 160MB。写盘后
  /// 异步触发，单飞；统计/删除失败静默（下次写盘再试）。
  Future<void> _pruneIfNeeded() async {
    if (_pruning) return;
    _pruning = true;
    try {
      final dir = await _cacheDir();
      final files = <File>[];
      var total = 0;
      await for (final entity in dir.list()) {
        if (entity is File && !entity.path.endsWith('.tmp')) {
          files.add(entity);
          total += await entity.length();
        }
      }
      if (total <= _maxBytes) return;
      final stats = <({File file, DateTime modified, int length})>[];
      for (final file in files) {
        stats.add((
          file: file,
          modified: await file.lastModified(),
          length: await file.length(),
        ));
      }
      stats.sort((a, b) => a.modified.compareTo(b.modified));
      for (final entry in stats) {
        if (total <= _pruneToBytes) break;
        await _deleteQuietly(entry.file);
        total -= entry.length;
      }
    } catch (_) {
      // 清理失败不影响显示。
    } finally {
      _pruning = false;
    }
  }

  /// 图片魔数校验：jpeg FF D8 / png 89 50 4E 47 /
  /// gif 47 49 46 / webp RIFF....WEBP。
  static bool _looksLikeImage(Uint8List b) {
    if (b.length < 12) return false;
    if (b[0] == 0xFF && b[1] == 0xD8) return true;
    if (b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47) {
      return true;
    }
    if (b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return true;
    if (b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 &&
        b[8] == 0x57 &&
        b[9] == 0x45 &&
        b[10] == 0x42 &&
        b[11] == 0x50) {
      return true;
    }
    return false;
  }
}
