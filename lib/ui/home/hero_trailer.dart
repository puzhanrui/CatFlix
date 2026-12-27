import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:video_player/video_player.dart';

import '../../api/tmdb_config.dart';
import '../../core/logging/app_logger.dart';
import '../../core/models/video_item.dart';
import '../../widgets/theme.dart';

/// R133：首页大海报预告片（搬 dong 的 RexClone 设计，Flutter 重写）。
/// 当前轮播页停留约 1.5 秒后，静音预告淡入覆盖海报、循环播放；
/// 右下角小胶囊点按开/关声音（默认静音，切张恢复静音）。
/// 预告来源：TMDB external_ids 拿 IMDb id → IMDb GraphQL
/// primaryVideos 取 MP4 直链（AVPlayer 播，画质上限约 720p）。
/// YouTube/Vimeo 内嵌兜底不做：WebView 会吞轮播滑动/点按手势，
/// 且国内大概率不可达；直链拿不到就保留海报，不黑屏。
/// 日志只记类型/画质/结果，不记 URL、Key。

enum HeroTrailerState { idle, loading, playing, failed }

class _TrailerSource {
  const _TrailerSource(this.url, this.quality);
  final String url;
  final String quality;
}

/// 预告直链解析（会话级缓存，含失败负缓存，避免反复请求）。
class HeroTrailerService {
  HeroTrailerService._();

  static final Map<String, _TrailerSource?> _cache =
      <String, _TrailerSource?>{};
  static final Map<String, Future<_TrailerSource?>> _inflight =
      <String, Future<_TrailerSource?>>{};

  static Future<_TrailerSource?> resolve(String mediaType, String tmdbId) {
    final key = '$mediaType:$tmdbId';
    if (_cache.containsKey(key)) return Future.value(_cache[key]);
    final running = _inflight[key];
    if (running != null) return running;
    final future = _resolve(mediaType, tmdbId).then((source) {
      _cache[key] = source;
      _inflight.remove(key);
      return source;
    });
    _inflight[key] = future;
    return future;
  }

  static void _log(String message) {
    AppLogger.instance
        .info(message, screen: '首页', operation: 'hero-trailer');
  }

  static Future<_TrailerSource?> _resolve(
      String mediaType, String tmdbId) async {
    final config = TmdbConfig.instance;
    if (config.apiKey.isEmpty) {
      _log('[stage=hero-trailer-none] type=$mediaType reason=no-key');
      return null;
    }
    _log('[stage=hero-trailer-lookup] type=$mediaType');
    final imdbId = await _imdbId(config, mediaType, tmdbId);
    if (imdbId == null) {
      _log('[stage=hero-trailer-none] type=$mediaType reason=no-imdb');
      return null;
    }
    final source = await _imdbMp4(imdbId);
    if (source == null) {
      _log('[stage=hero-trailer-none] type=$mediaType reason=no-mp4');
      return null;
    }
    _log('[stage=hero-trailer-found] type=$mediaType '
        'quality=${source.quality}');
    return source;
  }

  /// TMDB /{movie|tv}/{id}/external_ids → imdb_id（tt 开头才算数）。
  static Future<String?> _imdbId(
      TmdbConfig config, String mediaType, String tmdbId) async {
    try {
      final uri = Uri.parse(
              '${config.effectiveBaseUrl}/$mediaType/$tmdbId/external_ids')
          .replace(queryParameters: {'api_key': config.apiKey});
      final resp = await http.get(uri).timeout(const Duration(seconds: 8));
      if (resp.statusCode != 200) return null;
      final body = jsonDecode(resp.body);
      if (body is! Map) return null;
      final raw = (body['imdb_id'] ?? '').toString().trim();
      if (!raw.startsWith('tt')) return null;
      // 只留字母数字，防拼进 GraphQL 查询时带入杂字符。
      final safe = raw.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
      return safe.length > 2 ? safe : null;
    } catch (_) {
      return null;
    }
  }

  /// IMDb GraphQL primaryVideos → MP4 直链（≤720p 中最高；
  /// 只有更高画质时取最低一档；无分辨率标记取第一条）。
  static Future<_TrailerSource?> _imdbMp4(String imdbId) async {
    try {
      final query = 'query { title(id: "$imdbId") { primaryVideos { '
          'edges { node { name { value } contentType { id } '
          'playbackURLs { url } } } } } }';
      final resp = await http
          .post(
            Uri.parse('https://api.graphql.imdb.com/'),
            headers: const {
              'Content-Type': 'application/json',
              'Accept': 'application/json',
              'x-imdb-client-name': 'imdb-web-next',
              'Origin': 'https://www.imdb.com',
              'Accept-Language': 'en-US,en;q=0.9',
            },
            body: jsonEncode({'query': query}),
          )
          .timeout(const Duration(seconds: 10));
      if (resp.statusCode < 200 || resp.statusCode >= 300) return null;
      final body = jsonDecode(resp.body);
      if (body is! Map) return null;
      final data = body['data'];
      if (data is! Map) return null;
      final title = data['title'];
      if (title is! Map) return null;
      final primary = title['primaryVideos'];
      if (primary is! Map) return null;
      final edges = primary['edges'];
      if (edges is! List) return null;

      final nodes = <Map>[];
      for (final edge in edges) {
        if (edge is Map && edge['node'] is Map) {
          nodes.add(edge['node'] as Map);
        }
      }
      int rank(Map node) {
        final type =
            ((node['contentType'] as Map?)?['id'] ?? '').toString().toLowerCase();
        final name =
            ((node['name'] as Map?)?['value'] ?? '').toString().toLowerCase();
        if (type.contains('trailer') || name.contains('trailer')) return 0;
        if (type.contains('teaser') || name.contains('teaser')) return 1;
        if (type.contains('clip') || name.contains('clip')) return 2;
        return 3;
      }

      nodes.sort((a, b) => rank(a).compareTo(rank(b)));
      for (final node in nodes) {
        final urls = node['playbackURLs'];
        if (urls is! List) continue;
        final mp4s = <String>[];
        for (final entry in urls) {
          if (entry is Map) {
            final url = (entry['url'] ?? '').toString();
            if (url.toLowerCase().contains('.mp4')) mp4s.add(url);
          }
        }
        if (mp4s.isEmpty) continue;
        return _pickQuality(mp4s);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  static _TrailerSource _pickQuality(List<String> mp4s) {
    int heightOf(String url) {
      final name = url.split('/').last.toLowerCase();
      final match = RegExp(r'(\d{3,4})p').firstMatch(name);
      return match == null ? 0 : int.parse(match.group(1)!);
    }

    final hinted = mp4s.where((u) => heightOf(u) > 0).toList();
    if (hinted.isNotEmpty) {
      final capped = hinted.where((u) => heightOf(u) <= 720).toList()
        ..sort((a, b) => heightOf(b).compareTo(heightOf(a)));
      if (capped.isNotEmpty) {
        return _TrailerSource(capped.first, '${heightOf(capped.first)}p');
      }
      hinted.sort((a, b) => heightOf(a).compareTo(heightOf(b)));
      return _TrailerSource(hinted.first, '${heightOf(hinted.first)}p');
    }
    return _TrailerSource(mp4s.first, 'unknown');
  }
}

/// 覆盖在单张轮播海报上的预告层（视频 + 底部渐隐 + 声音小胶囊）。
/// active=false（切走/滚出/音乐播放）停播释放并恢复静音；
/// suspended=true（手指按住/滑动中）只暂停，松手续播——
/// 这样点声音胶囊本身不会把预告停掉。
class HeroTrailerOverlay extends StatefulWidget {
  const HeroTrailerOverlay({
    super.key,
    required this.item,
    required this.active,
    required this.suspended,
    required this.onStateChanged,
  });

  final VideoItem item;
  final bool active;
  final bool suspended;
  final ValueChanged<HeroTrailerState> onStateChanged;

  @override
  State<HeroTrailerOverlay> createState() => _HeroTrailerOverlayState();
}

class _HeroTrailerOverlayState extends State<HeroTrailerOverlay>
    with WidgetsBindingObserver {
  /// 海报先停留的时长（对标 RexClone 1.5 秒）。
  static const Duration _posterDwell = Duration(milliseconds: 1500);
  static const Duration _readyTimeout = Duration(seconds: 12);

  VideoPlayerController? _controller;
  Timer? _delayTimer;
  Timer? _readyTimer;
  bool _muted = true;
  bool _visible = false;
  bool _failed = false;
  bool _appActive = true;
  int _gen = 0;

  String get _mediaType => widget.item.remarks.trim();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.active) _schedule();
  }

  @override
  void didUpdateWidget(covariant HeroTrailerOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    final itemChanged = oldWidget.item.id != widget.item.id ||
        oldWidget.item.remarks != widget.item.remarks;
    if (itemChanged) {
      _stop();
      if (widget.active) _schedule();
      return;
    }
    if (widget.active && !oldWidget.active) {
      _schedule();
    } else if (!widget.active && oldWidget.active) {
      _stop();
    } else if (widget.suspended != oldWidget.suspended) {
      if (widget.suspended) {
        _controller?.pause();
      } else if (widget.active && _appActive && _visible) {
        _controller?.play();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _appActive = true;
      if (widget.active && !widget.suspended && _visible) {
        _controller?.play();
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.hidden) {
      _appActive = false;
      _controller?.pause();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _gen++;
    _delayTimer?.cancel();
    _readyTimer?.cancel();
    _teardownController();
    super.dispose();
  }

  void _notify(HeroTrailerState state) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onStateChanged(state);
    });
  }

  void _schedule() {
    _failed = false;
    _notify(HeroTrailerState.loading);
    final gen = ++_gen;
    _delayTimer?.cancel();
    _delayTimer = Timer(_posterDwell, () => _load(gen));
  }

  Future<void> _load(int gen) async {
    if (!mounted || gen != _gen || !widget.active) return;
    if (widget.suspended || !_appActive) {
      // 手指还按着/在后台：等一会再试，不抢着加载。
      _delayTimer = Timer(const Duration(milliseconds: 500), () => _load(gen));
      return;
    }
    final source =
        await HeroTrailerService.resolve(_mediaType, widget.item.id);
    if (!mounted || gen != _gen || !widget.active) return;
    if (source == null) {
      _fail('no-source');
      return;
    }
    final controller =
        VideoPlayerController.networkUrl(Uri.parse(source.url));
    _controller = controller;
    controller.addListener(_onValue);
    try {
      await controller.initialize().timeout(_readyTimeout);
      await controller.setLooping(true);
      // 先静音再 play，默认绝不出声。
      await controller.setVolume(0);
    } catch (_) {
      if (gen == _gen) _fail('init');
      return;
    }
    if (!mounted || gen != _gen || !widget.active) {
      // 加载期间已切走：_stop 已释放，这里不重复处理。
      return;
    }
    _readyTimer?.cancel();
    _readyTimer = Timer(_readyTimeout, () {
      if (gen == _gen && !_visible) _fail('ready-timeout');
    });
    if (!widget.suspended && _appActive) {
      await controller.play();
    }
    if (mounted) setState(() {});
  }

  void _onValue() {
    final controller = _controller;
    if (controller == null) return;
    if (controller.value.hasError) {
      _fail('playback');
      return;
    }
    if (!_visible && controller.value.isPlaying) {
      _readyTimer?.cancel();
      if (mounted) setState(() => _visible = true);
      _notify(HeroTrailerState.playing);
      AppLogger.instance.info(
          '[stage=hero-trailer-playing] type=$_mediaType muted=$_muted',
          screen: '首页',
          operation: 'hero-trailer');
    }
  }

  void _fail(String reason) {
    _gen++;
    _delayTimer?.cancel();
    _readyTimer?.cancel();
    _teardownController();
    _visible = false;
    _failed = true;
    _muted = true;
    if (mounted) setState(() {});
    _notify(HeroTrailerState.failed);
    AppLogger.instance.warn(
        '[stage=hero-trailer-failed] type=$_mediaType reason=$reason',
        screen: '首页',
        operation: 'hero-trailer');
  }

  /// 停播释放并恢复静音（切张/滚出/音乐播放/条目变化）。
  void _stop() {
    _gen++;
    _delayTimer?.cancel();
    _readyTimer?.cancel();
    _teardownController();
    _visible = false;
    _failed = false;
    _muted = true;
    if (mounted) setState(() {});
    _notify(HeroTrailerState.idle);
  }

  void _teardownController() {
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      controller.removeListener(_onValue);
      controller.pause();
      controller.dispose();
    }
  }

  void _toggleMute() {
    final controller = _controller;
    if (controller == null || !_visible) return;
    _muted = !_muted;
    controller.setVolume(_muted ? 0 : 1);
    setState(() {});
    AppLogger.instance.info(
        '[stage=hero-trailer-volume] type=$_mediaType muted=$_muted',
        screen: '首页',
        operation: 'hero-trailer');
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null || _failed) return const SizedBox.shrink();
    final size = controller.value.size;
    final ready = controller.value.isInitialized &&
        size.width > 0 &&
        size.height > 0;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (ready)
          IgnorePointer(
            child: AnimatedOpacity(
              opacity: _visible ? 1 : 0,
              duration: const Duration(milliseconds: 600),
              curve: Curves.easeInOut,
              child: FittedBox(
                fit: BoxFit.cover,
                clipBehavior: Clip.hardEdge,
                child: SizedBox(
                  width: size.width,
                  height: size.height,
                  child: VideoPlayer(controller),
                ),
              ),
            ),
          ),
        // 与海报同口径的底部渐隐：预告画面同样融进下方黑底，
        // 标题/年份/评分/dots 仍由 home_page 叠加层渲染。
        if (_visible)
          IgnorePointer(
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  // R154 全屏海报：预告渐暗与 home_page 叠加层
                  // 同口径，只压暗下半部衬标题/每周趋势白字，
                  // 不再整段沉到纯黑/页面底色洗掉海报。
                  stops: context.isDark
                      ? const [0.45, 0.75, 1.0]
                      : const [0.45, 0.8, 0.96, 1.0],
                  colors: context.isDark
                      ? const [
                          Colors.transparent,
                          Color(0x66000000),
                          Color(0xCC000000),
                        ]
                      : [
                          Colors.transparent,
                          const Color(0x66000000),
                          Color.lerp(context.pageBg, Colors.black, 0.65)!,
                          context.pageBg,
                        ],
                ),
              ),
            ),
          ),
        if (_visible)
          Positioned(
            right: 16,
            bottom: 308, // R158：随标题组/每周趋势上移，与左下标题组齐平，避开每周趋势叠加区
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleMute,
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0x73000000),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: const Color(0x40FFFFFF)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _muted ? Icons.volume_off : Icons.volume_up,
                      size: 14,
                      color: Colors.white,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      _muted ? '预告片 · 静音' : '预告片 · 有声',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}
