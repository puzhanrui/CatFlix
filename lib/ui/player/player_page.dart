import 'dart:async';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/channels/cat_bridge.dart';
import '../../core/channels/native_play_channel.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/play_result.dart';
import '../../data/store.dart';
import '../../data/user_library.dart';
import '../../player/media_kit_controller.dart';
import '../../player/native_hls_safety.dart';

/// 播放页壳（P01/P02/P03）：MPV View + 原生回退 View；续播统一 Store 记账。
class PlayerPage extends StatefulWidget {
  const PlayerPage({
    super.key,
    required this.line,
    required this.sessionKey,
    required this.store,
    required this.title,
  });

  final PlayResult line;
  final String sessionKey;
  final Store store;
  final String title;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> {
  final MediaKitController _controller = MediaKitController();
  final NativePlayChannel _native = NativePlayChannel();
  late final NativeHlsSafety _safety;
  VideoController? _videoController;

  bool _usingNative = false;
  bool _prepared = false;
  String? _error;

  /// R34：最近一次上报给 UserLibrary 的进度（秒）与时间——
  /// 进度流每秒都来，写 SharedPreferences 节流到每 10 秒一次，
  /// 退出页时再补一次最终进度（见 dispose）。
  double _lastPositionSeconds = 0;
  DateTime? _lastLibrarySync;

  @override
  void initState() {
    super.initState();
    _videoController = VideoController(_controllerPlayerForVideo());
    _safety = NativeHlsSafety(controller: _controller, native: _native);
    _open();
  }

  /// media_kit VideoController 需要底层 Player，由控制器暴露。
  dynamic _controllerPlayerForVideo() => _controller.player;

  Future<void> _open() async {
    // MPV 初始化兜底（Q2/P01）：若启动期 MediaKit.ensureInitialized() 失败，
    // 这里在真正播放前再尝试一次。media_kit 内部幂等，重复调用安全。
    try {
      MediaKit.ensureInitialized();
    } catch (error) {
      AppLogger.instance.warn(
        'MediaKit 播放前初始化失败: $error',
        screen: '播放',
        operation: 'mpv',
      );
    }

    // P03：Swift 安全链前置，把 m3u8/分片/KEY 改写为本地 http（trust-all）。
    final prepared = await _native.prepare(widget.line.url, widget.line.headers);
    final resume = widget.store.resumePosition(widget.sessionKey);
    try {
      await _controller.open(prepared, startAt: Duration(seconds: resume.toInt()));
      if (!mounted) return;
      setState(() => _prepared = true);
      _safety.watch(
        onFirstFrame: () {},
        onFallbackResult: (ok, pos) => _handleFallback(prepared, pos),
      );
      // 续播记忆（P02）：进度统一写 Store。
      _controller.position.listen((pos) {
        widget.store.updateProgress(widget.sessionKey, pos.inSeconds.toDouble());
        // R34：同一进度节流回写 UserLibrary（我的·历史的断点），
        // 每 10 秒一次；无历史条目时 updatePosition 不新建条目。
        _lastPositionSeconds = pos.inSeconds.toDouble();
        final now = DateTime.now();
        if (_lastLibrarySync == null ||
            now.difference(_lastLibrarySync!).inSeconds >= 10) {
          _lastLibrarySync = now;
          unawaited(UserLibrary.instance
              .updatePosition(_libraryKey, _lastPositionSeconds));
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
      await _handleFallback(prepared, Duration(seconds: resume.toInt()));
    }
  }

  Future<void> _handleFallback(PreparedPlay _preparedPlay, Duration pos) async {
    if (_usingNative) return;
    final ok = await _safety.fallbackToNative(
      widget.line.url,
      widget.line.headers,
      position: pos,
    );
    if (ok && mounted) setState(() => _usingNative = true);
  }

  /// R34：sessionKey 前两段即历史条目 key（站点::id）。
  /// 详情页 sessionKey = 站点::id::线路::集序号；匹配页 = 站点::id。
  String get _libraryKey {
    final parts = widget.sessionKey.split('::');
    return parts.length >= 2 ? '${parts[0]}::${parts[1]}' : widget.sessionKey;
  }

  @override
  void dispose() {
    // R34：退出播放页时补一次最终进度（节流窗口内没写到的部分），
    // 播放中途杀进程则以最近一次节流写为准。
    if (_lastPositionSeconds > 0) {
      unawaited(UserLibrary.instance
          .updatePosition(_libraryKey, _lastPositionSeconds));
    }
    _safety.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: Text(widget.title, style: const TextStyle(fontSize: 14)),
      ),
      body: Center(
        child: _usingNative
            ? _nativeFallbackView()
            : _error != null
                ? _errorView()
                : _prepared && _videoController != null
                    ? Video(controller: _videoController!)
                    : const CircularProgressIndicator(),
      ),
    );
  }

  Widget _nativeFallbackView() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.play_circle_fill, size: 96, color: Colors.white70),
        const SizedBox(height: 12),
        const Text('兼容播放模式', style: TextStyle(color: Colors.white70)),
        const SizedBox(height: 6),
        const Text('（Swift 安全链接管）', style: TextStyle(color: Colors.white38, fontSize: 12)),
      ],
    );
  }

  Widget _errorView() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.error_outline, size: 64, color: Colors.orange),
        const SizedBox(height: 12),
        Text(_error ?? '播放失败', style: const TextStyle(color: Colors.white70)),
        const SizedBox(height: 16),
        FilledButton(onPressed: _open, child: const Text('重试')),
      ],
    );
  }
}
