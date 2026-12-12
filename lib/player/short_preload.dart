import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../core/logging/app_logger.dart';
import '../core/models/play_result.dart';

/// R73 续轮：短剧预载的预读与缓存（设置 → 播放 → 短剧预载）。
///
/// 预读语义（不整集下载）：下一集地址解析出来后，只拉
/// m3u8 清单全文（上限 2MB）+ 首分片前 256KB，落到
/// ApplicationSupport/short_preload/ 下，作用是暖连接/CDN
/// 并让「清理短剧预载缓存」行有真实字节数可报。切集真正
/// 复用的是预解析地址（player_session 持有），清单/分片
/// 本身不喂给内核——内核仍走自己的代理/直连链拉流，
/// 不冒充「已下载可离线播」。
///
/// 清单 EXTINF 总时长一并返回，供会话校验「下一集也须短于
/// 预载时长上限」；非 m3u8 地址不预读分片（无法校验时长，
/// 只保留预解析地址），返回 playlistSeconds = null。
class ShortPreloadResult {
  const ShortPreloadResult({
    required this.playlistSeconds,
    required this.bytesWritten,
  });

  /// m3u8 清单 EXTINF 总时长（秒）；非 m3u8/解析不出为 null。
  final double? playlistSeconds;

  /// 本次预读落盘字节数（清单 + 首分片片段）。
  final int bytesWritten;
}

class ShortPreload {
  ShortPreload._();

  static const int _playlistCapBytes = 2 * 1024 * 1024;
  static const int _segmentCapBytes = 256 * 1024;

  static Future<Directory> _cacheDir() async {
    final support = await getApplicationSupportDirectory();
    final dir = Directory('${support.path}/short_preload');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// 预载缓存总字节数（目录不存在 = 0，设置行如实显示）。
  static Future<int> cacheBytes() async {
    try {
      final dir = await _cacheDir();
      var total = 0;
      await for (final entity in dir.list()) {
        if (entity is File) {
          total += await entity.length();
        }
      }
      return total;
    } catch (_) {
      return 0;
    }
  }

  /// 清理预载缓存（只删 short_preload 目录内文件，不含手动
  /// 下载与内核磁盘缓存，与设置行副文案一致）。
  static Future<void> clearCache() async {
    try {
      final dir = await _cacheDir();
      await for (final entity in dir.list()) {
        if (entity is File) {
          await entity.delete();
        }
      }
    } catch (e) {
      AppLogger.instance.warn('[stage=short-preload-clear-failed] $e',
          screen: '播放', operation: 'preload');
    }
  }

  /// 预读下一集：[line] 为已解析地址，[headers] 为有效请求头
  /// （含浏览器 UA 设置）。任何失败都返回 bytesWritten=0 的
  /// 结果，不抛错、不影响当前播放。
  static Future<ShortPreloadResult> prefetch(
    PlayResult line,
    Map<String, String> headers,
  ) async {
    final uri = Uri.tryParse(line.url);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        !line.url.toLowerCase().contains('.m3u8')) {
      // 非 m3u8：不预读（整文件预读等于下载，与「不整集
      // 下载」相悖），会话只保留预解析地址。
      return const ShortPreloadResult(
          playlistSeconds: null, bytesWritten: 0);
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 8);
    try {
      final playlist = await _fetchCapped(
        client,
        uri,
        headers,
        capBytes: _playlistCapBytes,
      );
      if (playlist == null || playlist.isEmpty) {
        return const ShortPreloadResult(
            playlistSeconds: null, bytesWritten: 0);
      }
      final text = utf8.decode(playlist, allowMalformed: true);
      if (!text.contains('#EXTM3U')) {
        return const ShortPreloadResult(
            playlistSeconds: null, bytesWritten: 0);
      }
      var totalSeconds = 0.0;
      String? firstSegment;
      for (final rawLine in text.split('\n')) {
        final trimmed = rawLine.trim();
        if (trimmed.startsWith('#EXTINF:')) {
          final value = trimmed.substring('#EXTINF:'.length).split(',').first;
          totalSeconds += double.tryParse(value) ?? 0;
        } else if (firstSegment == null &&
            trimmed.isNotEmpty &&
            !trimmed.startsWith('#')) {
          firstSegment = trimmed;
        }
      }
      final dir = await _cacheDir();
      final stamp = DateTime.now().millisecondsSinceEpoch;
      var written = 0;
      final playlistFile = File('${dir.path}/preload_$stamp.m3u8');
      await playlistFile.writeAsBytes(playlist, flush: true);
      written += playlist.length;
      if (firstSegment != null) {
        final segmentUri = uri.resolve(firstSegment);
        if (segmentUri.scheme == 'http' || segmentUri.scheme == 'https') {
          final segment = await _fetchCapped(
            client,
            segmentUri,
            headers,
            capBytes: _segmentCapBytes,
            rangeHeader: 'bytes=0-${_segmentCapBytes - 1}',
          );
          if (segment != null && segment.isNotEmpty) {
            final segmentFile = File('${dir.path}/preload_$stamp.seg');
            await segmentFile.writeAsBytes(segment, flush: true);
            written += segment.length;
          }
        }
      }
      return ShortPreloadResult(
        playlistSeconds: totalSeconds > 0 ? totalSeconds : null,
        bytesWritten: written,
      );
    } catch (e) {
      AppLogger.instance.warn(
          '[stage=short-preload-prefetch-failed] host=${uri.host} '
          'error=${e.runtimeType}',
          screen: '播放',
          operation: 'preload');
      return const ShortPreloadResult(
          playlistSeconds: null, bytesWritten: 0);
    } finally {
      client.close(force: true);
    }
  }

  /// 拉取并截断到 [capBytes]；非 2xx/超时/异常返回 null。
  static Future<List<int>?> _fetchCapped(
    HttpClient client,
    Uri uri,
    Map<String, String> headers, {
    required int capBytes,
    String? rangeHeader,
  }) async {
    try {
      final request = await client
          .getUrl(uri)
          .timeout(const Duration(seconds: 10));
      headers.forEach((key, value) {
        // Host/Content-Length 由 HttpClient 自己管，透传会冲突。
        final lower = key.toLowerCase();
        if (lower == 'host' || lower == 'content-length') return;
        request.headers.set(key, value);
      });
      if (rangeHeader != null) {
        request.headers.set(HttpHeaders.rangeHeader, rangeHeader);
      }
      final response =
          await request.close().timeout(const Duration(seconds: 15));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.drain<void>();
        return null;
      }
      final bytes = <int>[];
      await for (final chunk in response) {
        bytes.addAll(chunk);
        if (bytes.length >= capBytes) break;
      }
      return bytes.length > capBytes ? bytes.sublist(0, capBytes) : bytes;
    } catch (_) {
      return null;
    }
  }
}
