import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/logging/app_logger.dart';

/// R43：离线下载（直链文件）。
///
/// 诚实边界：只支持 http(s) 直链文件（mp4/mkv/mov 等），网盘资源
/// 解析出的直链同样按直链下载（带蜘蛛给的 headers）。HLS（.m3u8）
/// 与 DASH（.mpd）是分片流、不是单个文件，本实现明确拒绝并返回
/// 原因，绝不假装开始下载；响应 Content-Type 若是 mpegurl/dash/
/// html 也在落盘前拦截，避免把播放列表/网页存成假视频文件。
///
/// 语义：
/// - 文件存 app documents/downloads/，下载中为 {fileName}.part，
///   完整后改名为 {fileName}。
/// - 暂停保留 .part；继续时带 Range 断点续传，服务器回 200
///   （不支持 Range）则从头下，回 416 且已下满则直接完成、
///   否则清掉 .part 从头下。
/// - 并发上限由下载设置控制（默认 2），其余 queued 按入队顺序启动；
///   失败自动重试次数与全局限速同样来自下载设置（真实生效）。
/// - 参考 App 的线程数 / m3u8 分片 / 后台会话不在本实现内：
///   直链单连接下载，HLS/DASH 明确拒绝，不画假设置。
/// - 任务清单持久化到 SharedPreferences（url/headers 含签名，
///   只存本机；日志只记 host/状态/字节，绝不打印完整 url/headers）。
/// - load() 时 downloading/queued 一律恢复为 paused：进程被杀后
///   不假装还在下，用户手动继续。下载在 App 进程内进行，
///   iOS 挂起 App 后不会后台续传（无 BG URLSession）。
/// - 失败保留 .part，可 resume 重试；删除同时删文件与记录。
enum DownloadStatus { queued, downloading, paused, completed, failed }

class DownloadTask {
  DownloadTask({
    required this.id,
    required this.title,
    required this.episodeName,
    required this.url,
    required this.headers,
    required this.fileName,
    this.posterUrl = '',
    this.totalBytes = 0,
    this.downloadedBytes = 0,
    this.status = DownloadStatus.queued,
    this.error,
    required this.createdAt,
  });

  final String id;
  final String title;
  final String episodeName;

  /// 直链地址（可能含签名，只存本机，不打日志）。
  final String url;

  /// 蜘蛛 play 解析给的请求头（Referer/Cookie/UA 等），原样带上。
  final Map<String, String> headers;

  /// downloads/ 目录内的文件名（已清洗、防重名）。
  final String fileName;

  /// 详情页海报地址（下载管理按作品分组展示用；可为空）。
  final String posterUrl;

  /// 当前下载速度（字节/秒，运行期计算，不持久化）。
  int speedBytesPerSecond = 0;

  /// 总字节，0 = 未知（服务器未给 Content-Length）。
  int totalBytes;
  int downloadedBytes;
  DownloadStatus status;

  /// 失败原因（用户可读文案，不含完整 URL）。
  String? error;
  final DateTime createdAt;

  String? _localPath;

  /// 已完成文件的完整路径（manager 填充）；未填充时回退 fileName。
  String get localPath => _localPath ?? fileName;

  double get progress {
    if (status == DownloadStatus.completed) return 1;
    if (totalBytes <= 0) return 0;
    final value = downloadedBytes / totalBytes;
    if (value.isNaN || value < 0) return 0;
    return value > 1 ? 1 : value;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'title': title,
        'episodeName': episodeName,
        'url': url,
        'headers': headers,
        'fileName': fileName,
        'posterUrl': posterUrl,
        'totalBytes': totalBytes,
        'downloadedBytes': downloadedBytes,
        'status': status.name,
        'error': error,
        'createdAt': createdAt.toIso8601String(),
      };

  static DownloadTask? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final map = raw.cast<String, dynamic>();
    final id = (map['id'] ?? '').toString();
    final url = (map['url'] ?? '').toString();
    // fileName 只取 basename，防持久化数据损坏/被改时路径穿越。
    final fileName = (map['fileName'] ?? '').toString().split('/').last;
    if (id.isEmpty || url.isEmpty || fileName.isEmpty) return null;
    final headers = <String, String>{};
    final rawHeaders = map['headers'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) {
        if (v != null) headers[k.toString()] = v.toString();
      });
    }
    var status = DownloadStatus.paused;
    for (final value in DownloadStatus.values) {
      if (value.name == map['status']) status = value;
    }
    return DownloadTask(
      id: id,
      title: (map['title'] ?? '').toString(),
      episodeName: (map['episodeName'] ?? '').toString(),
      url: url,
      headers: headers,
      fileName: fileName,
      posterUrl: (map['posterUrl'] ?? '').toString(),
      totalBytes: map['totalBytes'] is int ? map['totalBytes'] as int : 0,
      downloadedBytes:
          map['downloadedBytes'] is int ? map['downloadedBytes'] as int : 0,
      status: status,
      error: map['error']?.toString(),
      createdAt: DateTime.tryParse((map['createdAt'] ?? '').toString()) ??
          DateTime.now(),
    );
  }
}

/// 一次运行中的下载的控制句柄（暂停/删除靠它打断流）。
class _DownloadRun {
  bool pauseRequested = false;
  bool cancelled = false;
  bool retryableFailure = false;
  HttpClient? client;
  final Completer<void> done = Completer<void>();
}

class DownloadManager extends ChangeNotifier {
  DownloadManager._();

  static final DownloadManager instance = DownloadManager._();

  static const String _prefsKey = 'downloads.tasks.v1';
  static const String _kMaxConcurrent = 'download.max_concurrent.v1';
  static const String _kRetryCount = 'download.retry_count.v1';
  static const String _kRateLimit = 'download.rate_limit_bytes.v1';

  /// 下载设置（持久化）：同时下载数 / 失败自动重试次数 / 全局限速。
  int maxConcurrent = 2;
  int retryCount = 3;

  /// 全局限速（字节/秒），0 = 不限速。
  int rateLimitBytesPerSecond = 0;
  DateTime? _rateWindowStart;
  int _rateWindowBytes = 0;

  /// 可识别的媒体扩展名；URL 路径扩展名不在表内时缺省 .mp4
  /// （网盘直链常无扩展名或带 .php 之类伪装后缀）。
  static const Set<String> _mediaExtensions = <String>{
    'mp4', 'mkv', 'mov', 'avi', 'flv', 'ts', 'webm', 'm4v', 'mpg',
    'mpeg', 'wmv', 'mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg',
  };

  final List<DownloadTask> _tasks = <DownloadTask>[];
  final Map<String, _DownloadRun> _active = <String, _DownloadRun>{};
  String? _dirPath;
  bool _loaded = false;
  Future<void>? _loading;
  int _seq = 0;

  /// 任务清单（新入队在前）。
  List<DownloadTask> get tasks => List<DownloadTask>.unmodifiable(_tasks);

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  Future<String> _ensureDir() async {
    if (_dirPath != null) return _dirPath!;
    final documents = await getApplicationDocumentsDirectory();
    final dir = Directory('${documents.path}/downloads');
    if (!await dir.exists()) await dir.create(recursive: true);
    _dirPath = dir.path;
    return _dirPath!;
  }

  /// 启动/进下载页时调用：恢复任务清单并与磁盘对账。
  /// 重复调用无副作用（不会冲掉正在进行的下载状态）。
  Future<void> load() {
    if (_loaded) return Future<void>.value();
    return _loading ??= _loadOnce();
  }

  Future<void> _loadOnce() async {
    try {
      final dir = await _ensureDir();
      final prefs = await SharedPreferences.getInstance();
      maxConcurrent = (prefs.getInt(_kMaxConcurrent) ?? 2).clamp(1, 5).toInt();
      retryCount = (prefs.getInt(_kRetryCount) ?? 3).clamp(0, 5).toInt();
      rateLimitBytesPerSecond =
          (prefs.getInt(_kRateLimit) ?? 0).clamp(0, 100 * 1024 * 1024).toInt();
      final raw = prefs.getString(_prefsKey);
      final restored = <DownloadTask>[];
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is List) {
            for (final item in decoded) {
              final task = DownloadTask.fromJson(item);
              if (task != null) restored.add(task);
            }
          }
        } catch (_) {
          // 清单损坏时按空清单处理，不崩、不猜。
          AppLogger.instance.warn('下载清单解析失败，按空清单恢复',
              screen: '下载', operation: 'load');
        }
      }
      for (final task in restored) {
        task._localPath = '$dir/${task.fileName}';
        await _reconcileWithDisk(task);
      }
      restored.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      _tasks
        ..clear()
        ..addAll(restored);
      _loaded = true;
      notifyListeners();
      await _persist();
    } catch (e) {
      AppLogger.instance.warn('下载清单恢复失败 type=${e.runtimeType}',
          screen: '下载', operation: 'load');
      _loaded = true;
    } finally {
      _loading = null;
    }
  }

  /// 恢复时与磁盘对账：字节数以真实文件为准，状态不假装。
  Future<void> _reconcileWithDisk(DownloadTask task) async {
    final finalFile = File(task.localPath);
    final partFile = File('${task.localPath}.part');
    final finalLength = await _lengthOrZero(finalFile);
    final partLength = await _lengthOrZero(partFile);

    if (task.status == DownloadStatus.completed) {
      if (finalLength > 0) {
        task.downloadedBytes = finalLength;
        if (task.totalBytes < finalLength) task.totalBytes = finalLength;
        task.error = null;
      } else {
        task.status = DownloadStatus.failed;
        task.downloadedBytes = partLength;
        task.error = '文件已不存在，请删除后重新下载。';
      }
      return;
    }
    // 改名已发生但状态没来得及持久化：文件在且大小对得上即完成。
    if (finalLength > 0 &&
        task.totalBytes > 0 &&
        finalLength >= task.totalBytes) {
      task.status = DownloadStatus.completed;
      task.downloadedBytes = finalLength;
      task.error = null;
      return;
    }
    task.downloadedBytes = partLength;
    if (task.status == DownloadStatus.downloading ||
        task.status == DownloadStatus.queued) {
      // 进程被杀后不假装在下/排队，统一恢复为已暂停等用户继续。
      task.status = DownloadStatus.paused;
      task.error = null;
    }
  }

  Future<int> _lengthOrZero(File file) async {
    try {
      return await file.exists() ? await file.length() : 0;
    } catch (_) {
      return 0;
    }
  }

  /// 入队。返回 null = 已入队；返回字符串 = 拒绝原因（给用户看）。
  Future<String?> enqueue({
    required String title,
    required String episodeName,
    required String url,
    Map<String, String> headers = const <String, String>{},
    String posterUrl = '',
  }) async {
    await load();
    final trimmed = url.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return '下载地址无效，无法下载。';
    }
    final path = uri.path.toLowerCase();
    if (path.endsWith('.m3u8') || path.contains('.m3u8/')) {
      return '该资源是 HLS（m3u8）流，暂不支持下载，请在线播放。';
    }
    if (path.endsWith('.mpd')) {
      return '该资源是 DASH（mpd）流，暂不支持下载，请在线播放。';
    }
    for (final task in _tasks) {
      if (task.url == trimmed) {
        return '已在下载列表中，可在设置 › 数据与存储 › 下载管理查看。';
      }
    }

    final dir = await _ensureDir();
    final fileName = await _uniqueFileName(
      dir,
      _sanitizeBaseName(title, episodeName),
      _extensionOf(path),
    );
    final task = DownloadTask(
      id: '${DateTime.now().microsecondsSinceEpoch}-${_seq++}',
      title: title.trim().isEmpty ? '影片' : title.trim(),
      episodeName: episodeName.trim(),
      url: trimmed,
      headers: Map<String, String>.from(headers),
      fileName: fileName,
      posterUrl: posterUrl.trim(),
      createdAt: DateTime.now(),
    );
    task._localPath = '$dir/$fileName';
    _tasks.insert(0, task);
    await _persist();
    notifyListeners();
    AppLogger.instance.info('入队 host=${uri.host} tasks=${_tasks.length}',
        screen: '下载', operation: 'enqueue');
    _pump();
    return null;
  }

  String _sanitizeBaseName(String title, String episodeName) {
    var base = title.trim();
    final episode = episodeName.trim();
    if (episode.isNotEmpty && episode != base) {
      base = base.isEmpty ? episode : '$base - $episode';
    }
    base = base
        .replaceAll(RegExp(r'[/\\:*?"<>|\x00-\x1F]'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim()
        .replaceAll(RegExp(r'^\.+|\.+$'), '')
        .trim();
    if (base.isEmpty) base = '下载文件';
    // iOS 文件名 255 字节上限：中文 3 字节/字，60 字留足余量。
    final runes = base.runes.toList();
    if (runes.length > 60) {
      base = String.fromCharCodes(runes.take(60)).trim();
    }
    return base;
  }

  String _extensionOf(String lowerPath) {
    final match = RegExp(r'\.([a-z0-9]{2,5})$').firstMatch(lowerPath);
    final ext = match?.group(1);
    if (ext != null && _mediaExtensions.contains(ext)) return '.$ext';
    return '.mp4';
  }

  Future<String> _uniqueFileName(
      String dir, String base, String extension) async {
    final taken = _tasks.map((t) => t.fileName).toSet();
    var candidate = '$base$extension';
    var index = 2;
    while (taken.contains(candidate) ||
        await File('$dir/$candidate').exists() ||
        await File('$dir/$candidate.part').exists()) {
      candidate = '$base ($index)$extension';
      index++;
    }
    return candidate;
  }

  /// 暂停：排队中的直接停排，下载中的打断流并保留 .part。
  Future<void> pause(String id) async {
    final task = _taskById(id);
    if (task == null) return;
    if (task.status == DownloadStatus.queued) {
      task.status = DownloadStatus.paused;
      await _persist();
      notifyListeners();
      return;
    }
    if (task.status != DownloadStatus.downloading) return;
    final run = _active[id];
    if (run == null) {
      task.status = DownloadStatus.paused;
      await _persist();
      notifyListeners();
      return;
    }
    run.pauseRequested = true;
    // force 关连接打断流（含卡在连接/等数据阶段），_run 捕获后
    // 按 pauseRequested 落 paused；等它收尾再返回，状态即时可信。
    run.client?.close(force: true);
    try {
      await run.done.future.timeout(const Duration(seconds: 5));
    } catch (_) {}
  }

  /// 继续/重试：paused/failed 重新排队（带 Range 续传 .part）。
  Future<void> resume(String id) async {
    await load();
    final task = _taskById(id);
    if (task == null) return;
    if (task.status == DownloadStatus.downloading ||
        task.status == DownloadStatus.queued ||
        task.status == DownloadStatus.completed) {
      return;
    }
    task.status = DownloadStatus.queued;
    task.error = null;
    await _persist();
    notifyListeners();
    _pump();
  }

  /// 删除：先摘记录再打断下载，最后删 .part 与成品文件。
  Future<void> delete(String id) async {
    final task = _taskById(id);
    if (task == null) return;
    _tasks.remove(task);
    notifyListeners();
    final run = _active[id];
    if (run != null) {
      run.cancelled = true;
      run.client?.close(force: true);
      try {
        // 等运行收尾再删文件，避免它随后改名/写回把文件复活。
        await run.done.future.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    for (final path in <String>[task.localPath, '${task.localPath}.part']) {
      try {
        final file = File(path);
        if (await file.exists()) await file.delete();
      } catch (_) {}
    }
    await _persist();
    AppLogger.instance.info('已删除 tasks=${_tasks.length}',
        screen: '下载', operation: 'delete');
    _pump();
  }

  Future<void> setMaxConcurrent(int value) async {
    await load();
    maxConcurrent = value.clamp(1, 5).toInt();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kMaxConcurrent, maxConcurrent);
    notifyListeners();
    _pump();
  }

  Future<void> setRetryCount(int value) async {
    await load();
    retryCount = value.clamp(0, 5).toInt();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kRetryCount, retryCount);
    notifyListeners();
  }

  Future<void> setRateLimitBytesPerSecond(int value) async {
    await load();
    rateLimitBytesPerSecond = value.clamp(0, 100 * 1024 * 1024).toInt();
    _rateWindowStart = null;
    _rateWindowBytes = 0;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kRateLimit, rateLimitBytesPerSecond);
    notifyListeners();
  }

  Future<void> resetSettings() async {
    await setMaxConcurrent(2);
    await setRetryCount(3);
    await setRateLimitBytesPerSecond(0);
  }

  /// 全部开始：已暂停/失败任务重新排队（已完成不动）。
  Future<void> startAll() async {
    await load();
    for (final task in List<DownloadTask>.of(_tasks)) {
      if (task.status == DownloadStatus.paused ||
          task.status == DownloadStatus.failed) {
        await resume(task.id);
      }
    }
  }

  Future<void> pauseAll() async {
    await load();
    for (final task in List<DownloadTask>.of(_tasks)) {
      if (task.status == DownloadStatus.downloading ||
          task.status == DownloadStatus.queued) {
        await pause(task.id);
      }
    }
  }

  Future<void> deleteMany(Iterable<String> ids) async {
    for (final id in List<String>.of(ids)) {
      await delete(id);
    }
  }

  Future<void> deleteAll() => deleteMany(_tasks.map((t) => t.id));

  /// 下载目录真实路径（下载位置弹层展示）。
  Future<String> directoryPath() => _ensureDir();

  /// downloads/ 目录真实占用（含 .part）。
  Future<int> totalStorageBytes() async {
    final dir = await _ensureDir();
    var total = 0;
    try {
      await for (final entity
          in Directory(dir).list(recursive: true, followLinks: false)) {
        if (entity is File) total += await _lengthOrZero(entity);
      }
    } catch (_) {}
    return total;
  }

  DownloadTask? _taskById(String id) {
    for (final task in _tasks) {
      if (task.id == id) return task;
    }
    return null;
  }

  void _pump() {
    while (_active.length < maxConcurrent) {
      DownloadTask? next;
      for (final task in _tasks) {
        if (task.status != DownloadStatus.queued) continue;
        if (next == null || task.createdAt.isBefore(next.createdAt)) {
          next = task;
        }
      }
      if (next == null) return;
      final run = _DownloadRun();
      _active[next.id] = run;
      unawaited(_run(next, run));
    }
  }

  Future<void> _run(DownloadTask task, _DownloadRun run) async {
    final host = Uri.tryParse(task.url)?.host ?? '?';
    task.status = DownloadStatus.downloading;
    task.error = null;
    notifyListeners();
    unawaited(_persist());
    AppLogger.instance.info('开始 host=$host 已下=${task.downloadedBytes}',
        screen: '下载', operation: 'download');
    try {
      var attempt = 0;
      while (true) {
        run.retryableFailure = false;
        await _download(task, run);
        if (run.cancelled ||
            run.pauseRequested ||
            task.status != DownloadStatus.failed ||
            !run.retryableFailure ||
            attempt >= retryCount) {
          break;
        }
        attempt++;
        task.status = DownloadStatus.downloading;
        task.error = '下载失败，正在自动重试 $attempt/$retryCount…';
        task.speedBytesPerSecond = 0;
        notifyListeners();
        AppLogger.instance.info('自动重试 $attempt/$retryCount host=$host',
            screen: '下载', operation: 'download');
        final delaySeconds = attempt >= 3 ? 8 : (1 << attempt);
        for (var waited = 0; waited < delaySeconds * 5; waited++) {
          if (run.cancelled || run.pauseRequested) break;
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        if (run.pauseRequested) {
          task.status = DownloadStatus.paused;
          task.error = null;
          break;
        }
        if (run.cancelled) break;
        task.error = null;
      }
    } catch (e) {
      // _download 内部已处理预期失败；这里兜底防未捕获异常杀进程。
      if (!run.cancelled && _tasks.contains(task)) {
        task.status = run.pauseRequested
            ? DownloadStatus.paused
            : DownloadStatus.failed;
        if (!run.pauseRequested) task.error = '下载失败，可稍后重试。';
        AppLogger.instance.warn(
            '异常 host=$host type=${e.runtimeType} status=${task.status.name}',
            screen: '下载',
            operation: 'download');
      }
    } finally {
      task.speedBytesPerSecond = 0;
      _active.remove(task.id);
      if (_tasks.contains(task)) {
        await _persist();
        notifyListeners();
      }
      if (!run.done.isCompleted) run.done.complete();
      _pump();
    }
  }

  Future<void> _download(DownloadTask task, _DownloadRun run) async {
    final dir = await _ensureDir();
    task._localPath = '$dir/${task.fileName}';
    final partFile = File('${task.localPath}.part');
    final finalFile = File(task.localPath);
    var offset = await _lengthOrZero(partFile);
    task.downloadedBytes = offset;
    var restarted = false;

    while (true) {
      if (run.cancelled) return;
      if (run.pauseRequested) {
        task.status = DownloadStatus.paused;
        return;
      }
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 20)
        // 关自动解压：字节数/Range 必须与文件原始字节一致。
        ..autoUncompress = false;
      run.client = client;
      try {
        final request = await client.getUrl(Uri.parse(task.url));
        request.followRedirects = true;
        request.maxRedirects = 5;
        _applyHeaders(request, task.headers);
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        if (offset > 0) {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$offset-');
        }
        final response = await request.close();
        final statusCode = response.statusCode;

        if (statusCode == HttpStatus.requestedRangeNotSatisfiable &&
            offset > 0) {
          await _drainQuietly(response);
          if (task.totalBytes > 0 && offset >= task.totalBytes) {
            // 已下满只是没改名：直接完成，不重复下载。
            await _finalize(task, partFile, finalFile, offset);
            return;
          }
          if (restarted) {
            _fail(task, '服务器拒绝断点续传（HTTP 416），可删除后重新下载。');
            return;
          }
          // .part 与服务器文件对不上：清掉从头下（只重试一次）。
          restarted = true;
          try {
            if (await partFile.exists()) await partFile.delete();
          } catch (_) {}
          offset = 0;
          task.downloadedBytes = 0;
          task.totalBytes = 0;
          continue;
        }

        if (statusCode != HttpStatus.ok &&
            statusCode != HttpStatus.partialContent) {
          await _drainQuietly(response);
          if (run.pauseRequested) {
            task.status = DownloadStatus.paused;
            return;
          }
          _fail(task, '服务器返回 HTTP $statusCode，下载失败，可稍后重试。',
              run: run,
              retryable: statusCode == 408 ||
                  statusCode == 429 ||
                  statusCode >= 500);
          return;
        }

        // 落盘前拦截流/网页响应，绝不把播放列表存成假视频。
        final contentType =
            response.headers.contentType?.mimeType.toLowerCase() ?? '';
        if (contentType.contains('mpegurl')) {
          await _drainQuietly(response);
          _fail(task, '该资源是 HLS（m3u8）流，暂不支持下载，请在线播放。');
          return;
        }
        if (contentType.contains('dash+xml')) {
          await _drainQuietly(response);
          _fail(task, '该资源是 DASH（mpd）流，暂不支持下载，请在线播放。');
          return;
        }
        if (contentType == 'text/html') {
          await _drainQuietly(response);
          _fail(task, '该地址返回的是网页而非媒体文件，无法下载（链接可能已过期）。');
          return;
        }

        var append = false;
        if (statusCode == HttpStatus.partialContent) {
          final rangeStart = _contentRangeStart(response);
          if (rangeStart != null && rangeStart != offset) {
            await _drainQuietly(response);
            _fail(task, '服务器返回的断点位置不一致，下载失败，可稍后重试。');
            return;
          }
          append = offset > 0;
          final rangeTotal = _contentRangeTotal(response);
          if (rangeTotal != null && rangeTotal > 0) {
            task.totalBytes = rangeTotal;
          } else if (response.contentLength >= 0) {
            task.totalBytes = offset + response.contentLength;
          }
        } else {
          // 200：服务器不支持/忽略 Range，从头下覆盖 .part。
          offset = 0;
          task.downloadedBytes = 0;
          if (response.contentLength >= 0) {
            task.totalBytes = response.contentLength;
          }
        }
        notifyListeners();

        final raf = await partFile.open(
            mode: append ? FileMode.append : FileMode.write);
        var lastNotify = DateTime.now();
        var lastPersist = DateTime.now();
        var lastProgress = task.progress;
        var lastSpeedAt = DateTime.now();
        var lastSpeedBytes = task.downloadedBytes;
        try {
          await for (final chunk
              in response.timeout(const Duration(seconds: 60))) {
            if (run.cancelled || run.pauseRequested) break;
            await _throttle(chunk.length, run);
            if (run.cancelled || run.pauseRequested) break;
            await raf.writeFrom(chunk);
            task.downloadedBytes += chunk.length;
            final now = DateTime.now();
            final progress = task.progress;
            // 进度通知节流：约 500ms 或 1% 变化才刷 UI。
            if (now.difference(lastNotify).inMilliseconds >= 500 ||
                (progress - lastProgress).abs() >= 0.01) {
              final elapsedMs = now.difference(lastSpeedAt).inMilliseconds;
              if (elapsedMs > 0) {
                final instant = ((task.downloadedBytes - lastSpeedBytes) *
                        1000 /
                        elapsedMs)
                    .round();
                task.speedBytesPerSecond = task.speedBytesPerSecond == 0
                    ? instant
                    : ((task.speedBytesPerSecond * 2 + instant) / 3).round();
                lastSpeedAt = now;
                lastSpeedBytes = task.downloadedBytes;
              }
              lastNotify = now;
              lastProgress = progress;
              if (_tasks.contains(task)) notifyListeners();
            }
            if (now.difference(lastPersist).inSeconds >= 5) {
              lastPersist = now;
              unawaited(_persist());
            }
          }
        } finally {
          await raf.close();
        }

        if (run.cancelled) return;
        final actual = await _lengthOrZero(partFile);
        task.downloadedBytes = actual;

        if (task.totalBytes > 0 && actual >= task.totalBytes) {
          await _finalize(task, partFile, finalFile, actual);
          return;
        }
        if (run.pauseRequested) {
          task.status = DownloadStatus.paused;
          AppLogger.instance.info(
              '已暂停 host=${Uri.tryParse(task.url)?.host ?? '?'} 已下=$actual',
              screen: '下载',
              operation: 'download');
          return;
        }
        if (task.totalBytes > 0 && actual < task.totalBytes) {
          _fail(task, '连接中断，已保留进度，可继续下载。', run: run, retryable: true);
          return;
        }
        if (actual == 0) {
          _fail(task, '服务器返回空文件，下载失败，可稍后重试。');
          return;
        }
        // 总大小未知且流正常结束：以实际字节为完成。
        await _finalize(task, partFile, finalFile, actual);
        return;
      } on FileSystemException {
        if (run.cancelled) return;
        task.downloadedBytes = await _lengthOrZero(partFile);
        if (run.pauseRequested) {
          task.status = DownloadStatus.paused;
        } else {
          _fail(task, '写入文件失败（存储空间可能不足），已保留进度。');
        }
        return;
      } on TimeoutException {
        if (run.cancelled) return;
        task.downloadedBytes = await _lengthOrZero(partFile);
        if (run.pauseRequested) {
          task.status = DownloadStatus.paused;
        } else {
          _fail(task, '下载超时，已保留进度，可继续下载。', run: run, retryable: true);
        }
        return;
      } catch (e) {
        if (run.cancelled) return;
        task.downloadedBytes = await _lengthOrZero(partFile);
        if (run.pauseRequested) {
          task.status = DownloadStatus.paused;
          return;
        }
        // 异常文本可能含完整 URL（签名），只记类型不记原文。
        AppLogger.instance.warn(
            '失败 host=${Uri.tryParse(task.url)?.host ?? '?'} '
            'type=${e.runtimeType} 已下=${task.downloadedBytes}',
            screen: '下载',
            operation: 'download');
        _fail(task, '网络异常，下载失败，已保留进度，可继续下载。', run: run, retryable: true);
        return;
      } finally {
        client.close(force: true);
        if (identical(run.client, client)) run.client = null;
      }
    }
  }

  Future<void> _drainQuietly(HttpClientResponse response) async {
    try {
      await response.drain<void>();
    } catch (_) {}
  }

  void _applyHeaders(HttpClientRequest request, Map<String, String> headers) {
    headers.forEach((key, value) {
      final lower = key.trim().toLowerCase();
      // Range/Host 等由本实现掌控；Accept-Encoding 固定 identity。
      if (lower.isEmpty ||
          lower == 'range' ||
          lower == 'host' ||
          lower == 'content-length' ||
          lower == 'accept-encoding' ||
          lower == 'connection') {
        return;
      }
      try {
        // set 而非 add：UA 等单值头不折叠（R40 海报 UA 教训）。
        // headers 无 UA 时保留 HttpOverrides 全局 iPhone UA。
        request.headers.set(key.trim(), value);
      } catch (_) {
        // 单个坏头（非法字符）跳过，不拖垮整个下载。
      }
    });
  }

  int? _contentRangeStart(HttpClientResponse response) {
    final value = response.headers.value(HttpHeaders.contentRangeHeader);
    final match =
        RegExp(r'bytes\s+(\d+)-').firstMatch(value ?? '');
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  int? _contentRangeTotal(HttpClientResponse response) {
    final value = response.headers.value(HttpHeaders.contentRangeHeader);
    final match = RegExp(r'/(\d+)\s*$').firstMatch(value ?? '');
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  Future<void> _finalize(
      DownloadTask task, File partFile, File finalFile, int bytes) async {
    try {
      if (await finalFile.exists()) await finalFile.delete();
      await partFile.rename(finalFile.path);
    } catch (e) {
      AppLogger.instance.warn('改名失败 type=${e.runtimeType}',
          screen: '下载', operation: 'download');
      _fail(task, '文件保存失败，已保留进度，可继续下载。');
      return;
    }
    task.downloadedBytes = bytes;
    task.totalBytes = bytes;
    task.status = DownloadStatus.completed;
    task.error = null;
    AppLogger.instance.info(
        '完成 host=${Uri.tryParse(task.url)?.host ?? '?'} 字节=$bytes',
        screen: '下载',
        operation: 'download');
  }

  void _fail(DownloadTask task, String message,
      {_DownloadRun? run, bool retryable = false}) {
    task.status = DownloadStatus.failed;
    task.error = message;
    task.speedBytesPerSecond = 0;
    if (run != null) run.retryableFailure = retryable;
  }

  /// 全局限速：按 1 秒窗口统计所有任务写入字节，超额时分段等待；
  /// 等待中暂停/删除可立即打断。限速改动对正在下载的任务立即生效。
  Future<void> _throttle(int bytes, _DownloadRun run) async {
    final limit = rateLimitBytesPerSecond;
    if (limit <= 0) return;
    final now = DateTime.now();
    if (_rateWindowStart == null ||
        now.difference(_rateWindowStart!).inMilliseconds >= 1000) {
      _rateWindowStart = now;
      _rateWindowBytes = 0;
    }
    _rateWindowBytes += bytes;
    if (_rateWindowBytes <= limit) return;
    var waitMs = ((_rateWindowBytes - limit) * 1000 / limit).ceil();
    if (waitMs > 10000) waitMs = 10000;
    while (waitMs > 0 && !run.cancelled && !run.pauseRequested) {
      final step = waitMs > 200 ? 200 : waitMs;
      await Future<void>.delayed(Duration(milliseconds: step));
      waitMs -= step;
    }
    _rateWindowStart = DateTime.now();
    _rateWindowBytes = 0;
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _prefsKey,
        jsonEncode(_tasks.map((t) => t.toJson()).toList()),
      );
    } catch (_) {
      // 持久化失败不影响当前下载；下次状态变化再试。
    }
  }
}
