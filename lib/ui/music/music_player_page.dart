import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/app_toast.dart';
import '../../data/subscription_manager.dart';
import '../../widgets/glass_surface.dart';
import '../../widgets/theme.dart';
import 'lx_playback_controller.dart';
import 'lx_search_service.dart';
import 'music_catalog_service.dart';
import 'music_keepalive.dart';
import 'music_library_store.dart';

/// R143：统一音乐播放页按 dong 定版 1A+C 重做——
/// A 黑胶唱机页（方形唱机卡、封面在唱片中心、唱臂、
/// 歌名大字+音质胶囊+当前歌词一行）与 C 粉色逐字
/// 全屏歌词页左右滑切换，顶部圆点指示。深蓝沉浸底
/// （封面虚化压暗），去掉旧大红暂停键与粉红封面块。
/// 状态仍全部读 LxPlaybackController + MusicKeepAlive；
/// 外部/网页音乐同页（无歌词/音质/队列诚实提示）；
/// 收藏/队列/定时/音质/循环均接真实功能，分享复制
/// 歌名歌手到剪贴板（无系统分享通道，不造假）。
class MusicPlayerPage extends StatefulWidget {
  const MusicPlayerPage({super.key});

  @override
  State<MusicPlayerPage> createState() => _MusicPlayerPageState();
}

class _MusicPlayerPageState extends State<MusicPlayerPage>
    with SingleTickerProviderStateMixin {
  int _page = 0; // 0 黑胶唱机 / 1 全屏歌词
  double? _seekDragValue;
  List<LyricLine> _lyrics = const <LyricLine>[];
  bool _lyricsLoading = false;
  String _lyricsSongKey = '';
  final ScrollController _lyricScroll = ScrollController();
  final PageController _pageController = PageController();
  int _lastLyricIndex = -1;
  late final AnimationController _spin;

  static const double _lyricRowHeight = 56;

  LxPlaybackController get _controller =>
      LxPlaybackController.instance;
  MusicKeepAlive get _keepAlive => MusicKeepAlive.instance;

  bool get _isLx =>
      _controller.isActive && _controller.currentSong != null;

  bool get _hasExternal =>
      !_isLx &&
      (_keepAlive.hasMetadata ||
          _keepAlive.hasSession ||
          _keepAlive.externalActive);

  @override
  void initState() {
    super.initState();
    _spin = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 18),
    );
    _controller.addListener(_onChanged);
    _keepAlive.addListener(_onChanged);
    MusicLibraryStore.instance.addListener(_onChanged);
    unawaited(MusicLibraryStore.instance.ensureLoaded());
    _maybeLoadLyrics();
    _syncSpin();
  }

  @override
  void dispose() {
    _controller.removeListener(_onChanged);
    _keepAlive.removeListener(_onChanged);
    MusicLibraryStore.instance.removeListener(_onChanged);
    _lyricScroll.dispose();
    _pageController.dispose();
    _spin.dispose();
    super.dispose();
  }

  void _syncSpin() {
    if (_keepAlive.isPlaying) {
      if (!_spin.isAnimating) _spin.repeat();
    } else {
      _spin.stop();
    }
  }

  void _onChanged() {
    if (!mounted) return;
    setState(() {});
    _syncSpin();
    _maybeLoadLyrics();
    if (_page == 1) _scrollToCurrentLyric();
  }

  void _maybeLoadLyrics() {
    final song = _isLx ? _controller.currentSong : null;
    if (song == null) return;
    final key = MusicLibraryStore.songKey(song);
    if (key == _lyricsSongKey) return;
    _lyricsSongKey = key;
    _lyrics = const <LyricLine>[];
    _lastLyricIndex = -1;
    _lyricsLoading = true;
    unawaited(() async {
      final lines = await MusicCatalogService.lyrics(song);
      if (!mounted || _lyricsSongKey != key) return;
      setState(() {
        _lyrics = lines;
        _lyricsLoading = false;
      });
    }());
  }

  int get _currentLyricIndex {
    final pos = _keepAlive.positionSeconds;
    var index = -1;
    for (var i = 0; i < _lyrics.length; i++) {
      if (_lyrics[i].timeSec <= pos) {
        index = i;
      } else {
        break;
      }
    }
    return index;
  }

  String get _currentLyricText {
    final i = _currentLyricIndex;
    if (i < 0 || i >= _lyrics.length) return '';
    return _lyrics[i].text.trim();
  }

  void _scrollToCurrentLyric() {
    final index = _currentLyricIndex;
    if (index < 0 || index == _lastLyricIndex) return;
    _lastLyricIndex = index;
    if (!_lyricScroll.hasClients) return;
    final target = (index * _lyricRowHeight - 150).clamp(
      0.0,
      _lyricScroll.position.maxScrollExtent,
    );
    unawaited(_lyricScroll.animateTo(
      target,
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeOut,
    ));
  }

  String _songName(LxSong? song) => song?.name ??
      (_keepAlive.trackTitle.isEmpty
          ? (_keepAlive.title.isEmpty
              ? '正在播放'
              : _keepAlive.title)
          : _keepAlive.trackTitle);

  String _singer(LxSong? song) =>
      song?.singer ?? _keepAlive.trackArtist;

  String _qualityLabel(LxSong? song) => song == null
      ? '音质未知'
      : (_controller.currentQuality.isEmpty
          ? LxSearchService.qualityLabel(_controller.qualityPref)
          : LxSearchService.qualityLabel(
              _controller.currentQuality));

  String _sourceLabel(LxSong? song) => song == null
      ? (_keepAlive.title.isEmpty ? '外部音乐' : _keepAlive.title)
      : (_controller.entry?.name ?? '洛雪音源');

  @override
  Widget build(BuildContext context) {
    final song = _isLx ? _controller.currentSong : null;
    final imgUrl = song?.imgUrl ?? _keepAlive.artworkUrl;
    return Scaffold(
      backgroundColor: const Color(0xFF07101E),
      body: Stack(
        children: [
          // 深蓝沉浸底：封面虚化 + 深蓝罩（设计图 A/C）。
          Positioned.fill(
            child: imgUrl.isNotEmpty
                ? Image.network(
                    imgUrl,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) =>
                        const ColoredBox(
                            color: Color(0xFF0A1626)),
                  )
                : const ColoredBox(color: Color(0xFF0A1626)),
          ),
          Positioned.fill(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 48, sigmaY: 48),
              child: const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Color(0xD90A1B30),
                      Color(0xE607101E),
                      Color(0xF2050B16),
                    ],
                    stops: [0.0, 0.55, 1.0],
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            child: song == null && !_hasExternal
                ? _buildEmpty()
                : Column(
                    children: [
                      _buildTopBar(song),
                      Expanded(
                        child: PageView(
                          controller: _pageController,
                          onPageChanged: (i) {
                            setState(() => _page = i);
                            if (i == 1) {
                              _lastLyricIndex = -1;
                              _scrollToCurrentLyric();
                            }
                          },
                          children: [
                            _buildVinylPage(song, imgUrl),
                            _buildLyricsPage(song),
                          ],
                        ),
                      ),
                      _buildProgress(),
                      _buildControls(song),
                      _buildBottomBar(song),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmpty() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.music_off_outlined,
              size: 44, color: Colors.white38),
          const SizedBox(height: 12),
          const Text('还没有正在播放的歌曲',
              style: TextStyle(color: Colors.white70)),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: () => Navigator.pop(context),
            style: FilledButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: Colors.black,
            ),
            child: const Text('返回'),
          ),
        ],
      ),
    );
  }

  Widget _buildTopBar(LxSong? song) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 4, 20, 0),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.keyboard_arrow_down,
                size: 30, color: Colors.white),
            tooltip: '收起',
            onPressed: () => Navigator.pop(context),
          ),
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var i = 0; i < 2; i++)
                  GestureDetector(
                    onTap: () => unawaited(
                        _pageController.animateToPage(
                      i,
                      duration:
                          const Duration(milliseconds: 300),
                      curve: Curves.easeOut,
                    )),
                    child: Container(
                      margin:
                          const EdgeInsets.symmetric(horizontal: 3),
                      width: i == _page ? 18 : 7,
                      height: 7,
                      decoration: BoxDecoration(
                        color: i == _page
                            ? Colors.white
                            : Colors.white38,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          GestureDetector(
            onTap: () async {
              final singer = _singer(song);
              await Clipboard.setData(ClipboardData(
                text: singer.isEmpty
                    ? _songName(song)
                    : '${_songName(song)} - $singer',
              ));
              if (!mounted) return;
              showAppToast(context, '已复制歌名，可粘贴分享');
            },
            child: const Padding(
              padding: EdgeInsets.symmetric(vertical: 10),
              child: Text('分享',
                  style: TextStyle(
                      fontSize: 15, color: Colors.white)),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------- A 黑胶唱机页 ----------------

  Widget _buildVinylPage(LxSong? song, String imgUrl) {
    final isFav =
        song != null && MusicLibraryStore.instance.isFavorite(song);
    final lyric = _currentLyricText;
    return SingleChildScrollView(
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildTurntable(imgUrl),
          const SizedBox(height: 22),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  _songName(song),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 27,
                    fontWeight: FontWeight.bold,
                    color: Colors.white,
                  ),
                ),
              ),
              GestureDetector(
                onTap: () => unawaited(_toggleFavorite(song)),
                child: Padding(
                  padding: const EdgeInsets.only(left: 12, top: 2),
                  child: Icon(
                    isFav
                        ? Icons.favorite
                        : Icons.favorite_border,
                    size: 27,
                    color: isFav
                        ? const Color(0xFFFF6B9D)
                        : Colors.white,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 110),
                child: Text(
                  _singer(song).isEmpty
                      ? '未知歌手'
                      : _singer(song),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 15, color: Colors.white70),
                ),
              ),
              const SizedBox(width: 10),
              _darkChip(
                _qualityLabel(song),
                onTap: (song == null ||
                        _controller
                            .availableQualities(song)
                            .isEmpty)
                    ? null
                    : () => unawaited(_showQualitySheet(song)),
              ),
              const SizedBox(width: 8),
              Flexible(child: _darkChip(_sourceLabel(song))),
              const SizedBox(width: 8),
              _darkChip(
                _controller.sleepMinutes > 0
                    ? '定时 ${_controller.sleepMinutes}分'
                    : '定时',
                onTap: () => unawaited(_showSleepSheet()),
              ),
            ],
          ),
          const SizedBox(height: 20),
          GestureDetector(
            onTap: () => unawaited(_pageController.animateToPage(
              1,
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOut,
            )),
            behavior: HitTestBehavior.opaque,
            child: SizedBox(
            height: 24,
            child: Text(
              _controller.resolving
                  ? '取流中…'
                  : (lyric.isEmpty
                      ? (song == null ? '外部音乐，暂无歌词' : '')
                      : '「$lyric」'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontSize: 15.5, color: Colors.white),
            ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _darkChip(String label, {VoidCallback? onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding:
            const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
              color: Colors.white.withValues(alpha: 0.28)),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style:
              const TextStyle(fontSize: 12.5, color: Colors.white),
        ),
      ),
    );
  }

  Widget _buildTurntable(String imgUrl) {
    final width = MediaQuery.of(context).size.width;
    final card = (width - 48).clamp(280.0, 366.0);
    final disc = card * 0.82;
    return Center(
      child: Container(
        width: card,
        height: card,
        decoration: BoxDecoration(
          color: const Color(0xFF17181C),
          borderRadius: BorderRadius.circular(26),
          border: Border.all(
              color: Colors.white.withValues(alpha: 0.22)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.5),
              blurRadius: 30,
              offset: const Offset(0, 14),
            ),
          ],
        ),
        child: Stack(
          children: [
            // 唱片（播放时转动，暂停停住）。
            Positioned(
              left: card * 0.045,
              top: (card - disc) / 2,
              child: RotationTransition(
                turns: _spin,
                child: Container(
                  width: disc,
                  height: disc,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: Color(0xFF0B0B0D),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black54,
                        blurRadius: 18,
                        offset: Offset(0, 6),
                      ),
                    ],
                  ),
                  child: CustomPaint(
                    painter: _VinylPainter(),
                    child: Center(
                      child: Container(
                        width: disc * 0.52,
                        height: disc * 0.52,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: Color(0xFF23242A),
                        ),
                        child: ClipOval(
                          child: imgUrl.isEmpty
                              ? const ColoredBox(
                                  color: Color(0xFF23242A),
                                  child: Icon(Icons.music_note,
                                      color: Colors.white54,
                                      size: 44),
                                )
                              : Image.network(
                                  imgUrl,
                                  fit: BoxFit.cover,
                                  errorBuilder: (_, __, ___) =>
                                      const ColoredBox(
                                    color: Color(0xFF23242A),
                                    child: Icon(Icons.music_note,
                                        color: Colors.white54,
                                        size: 44),
                                  ),
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            // 唱臂：右上枢轴 + 斜杆 + 唱头。
            Positioned(
              right: card * 0.055,
              top: card * 0.045,
              child: SizedBox(
                width: card * 0.16,
                height: card * 0.72,
                child: CustomPaint(painter: _TonearmPainter()),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ---------------- C 粉色逐字全屏歌词页 ----------------

  Widget _buildLyricsPage(LxSong? song) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 14, 28, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _songName(song),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 28,
              fontWeight: FontWeight.bold,
              color: Colors.white,
            ),
          ),
          const SizedBox(height: 5),
          Text(
            _singer(song).isEmpty ? '未知歌手' : _singer(song),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
                fontSize: 13.5, color: Colors.white60),
          ),
          const SizedBox(height: 18),
          Expanded(child: _buildLyricsList(song)),
        ],
      ),
    );
  }

  Widget _buildLyricsList(LxSong? song) {
    if (song == null) {
      return const Center(
        child: Text('外部音乐暂无歌词',
            style: TextStyle(fontSize: 15, color: Colors.white54)),
      );
    }
    if (_lyricsLoading) {
      return const Center(
        child: CircularProgressIndicator(color: Colors.white),
      );
    }
    if (_lyrics.isEmpty) {
      return const Center(
        child: Text('暂无歌词',
            style: TextStyle(fontSize: 15, color: Colors.white54)),
      );
    }
    final current = _currentLyricIndex;
    final pos = _keepAlive.positionSeconds;
    return ListView.builder(
      controller: _lyricScroll,
      padding: const EdgeInsets.only(top: 90, bottom: 170),
      itemCount: _lyrics.length,
      itemBuilder: (context, i) {
        final line = _lyrics[i];
        final isCurrent = i == current;
        final distance = current < 0 ? 9 : (i - current).abs();
        return GestureDetector(
          onTap: () => _keepAlive.seekTo(line.timeSec),
          behavior: HitTestBehavior.opaque,
          child: SizedBox(
            height: _lyricRowHeight,
            child: Align(
              alignment: Alignment.centerLeft,
              child: isCurrent
                  ? _karaokeText(line, i, pos)
                  : Text(
                      line.text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 18,
                        height: 1.25,
                        color: Colors.white.withValues(
                          alpha: distance == 1
                              ? 0.62
                              : distance == 2
                                  ? 0.45
                                  : 0.32,
                        ),
                      ),
                    ),
            ),
          ),
        );
      },
    );
  }

  /// 当前句逐字粉色：按本句时间进度点亮已唱字符
  /// （接口只有行级时间戳，逐字为行内均分进度，
  /// 与设计图 C 的粉橙逐字观感一致，不冒充字级时间戳）。
  Widget _karaokeText(LyricLine line, int index, double pos) {
    final start = line.timeSec;
    final end = index + 1 < _lyrics.length
        ? _lyrics[index + 1].timeSec
        : start + 4;
    final span = math.max(0.5, end - start);
    final fraction = ((pos - start) / span).clamp(0.0, 1.0);
    final text = line.text;
    final sung =
        (fraction * text.length).round().clamp(0, text.length);
    const base = TextStyle(
      fontSize: 22,
      height: 1.25,
      fontWeight: FontWeight.bold,
    );
    return RichText(
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      text: TextSpan(
        style: base,
        children: [
          TextSpan(
            text: text.substring(0, sung),
            style: const TextStyle(color: Color(0xFFFF6B9D)),
          ),
          TextSpan(
            text: text.substring(sung),
            style: const TextStyle(color: Colors.white),
          ),
        ],
      ),
    );
  }

  // ---------------- 进度与控制 ----------------

  Widget _buildProgress() {
    final dur = _keepAlive.durationSeconds;
    final pos = _keepAlive.positionSeconds;
    final shown = (_seekDragValue ?? pos).clamp(0.0, dur > 0 ? dur : 0.0);
    final fraction = dur > 0 ? (shown / dur).clamp(0.0, 1.0) : 0.0;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
      child: Column(
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              void seekAt(double dx) {
                if (dur <= 0) return;
                final f = (dx / constraints.maxWidth).clamp(0.0, 1.0);
                setState(() => _seekDragValue = f * dur);
              }
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (d) => seekAt(d.localPosition.dx),
                onTapUp: (d) {
                  seekAt(d.localPosition.dx);
                  final v = _seekDragValue;
                  setState(() => _seekDragValue = null);
                  if (v != null) _keepAlive.seekTo(v);
                },
                onHorizontalDragUpdate: (d) => seekAt(d.localPosition.dx),
                onHorizontalDragEnd: (_) {
                  final v = _seekDragValue;
                  setState(() => _seekDragValue = null);
                  if (v != null) _keepAlive.seekTo(v);
                },
                child: SizedBox(
                  height: 34,
                  width: double.infinity,
                  child: CustomPaint(
                    painter: _WaveformPainter(fraction: fraction),
                  ),
                ),
              );
            },
          ),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                _formatDuration(shown.round()),
                style: const TextStyle(
                    fontSize: 12, color: Colors.white60),
              ),
              Text(
                dur > 0
                    ? '-${_formatDuration((dur - shown).round())}'
                    : '--:--',
                style: const TextStyle(
                    fontSize: 12, color: Colors.white60),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildControls(LxSong? song) {
    final loop = _controller.loopMode;
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 6, 28, 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          IconButton(
            icon: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  loop == 2 ? Icons.repeat_one : Icons.repeat,
                  size: 27,
                  color: Colors.white,
                ),
                const SizedBox(height: 2),
                Container(
                  width: 5,
                  height: 5,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: loop == 0
                        ? Colors.white54
                        : const Color(0xFFFF6B9D),
                  ),
                ),
              ],
            ),
            tooltip: '播放顺序',
            onPressed: () {
              _controller.cycleLoopMode();
              showAppToast(
                context,
                _controller.loopMode == 0
                    ? '顺序播放'
                    : _controller.loopMode == 1
                        ? '列表循环'
                        : '单曲循环',
              );
            },
          ),
          IconButton(
            icon: const Icon(Icons.skip_previous,
                size: 36, color: Colors.white),
            tooltip: '上一首',
            onPressed: song != null
                ? () => unawaited(_controller.playPrev())
                : _keepAlive.playPrev,
          ),
          GestureDetector(
            onTap: _keepAlive.togglePlay,
            child: Container(
              width: 68,
              height: 68,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                color: Colors.white,
              ),
              child: Icon(
                _keepAlive.isPlaying
                    ? Icons.pause
                    : Icons.play_arrow,
                color: Colors.black,
                size: 34,
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.skip_next,
                size: 36, color: Colors.white),
            tooltip: '下一首',
            onPressed: song != null
                ? () => unawaited(_controller.playNext())
                : _keepAlive.playNext,
          ),
          IconButton(
            icon: const Icon(Icons.queue_music,
                size: 28, color: Colors.white),
            tooltip: '播放队列',
            onPressed: song != null
                ? () => unawaited(_showQueueSheet())
                : () => showAppToast(context, '暂无播放队列'),
          ),
        ],
      ),
    );
  }

  Widget _buildBottomBar(LxSong? song) {
    final isFav =
        song != null && MusicLibraryStore.instance.isFavorite(song);
    // R144 dong 定版：无横条无边框，四项直接排在背景上。
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
      child: Row(
        children: [
                _bottomItem(
                  icon: Icon(
                    isFav
                        ? Icons.favorite
                        : Icons.favorite_border,
                    size: 24,
                    color: isFav
                        ? const Color(0xFFFF6B9D)
                        : Colors.white,
                  ),
                  label: '喜欢',
                  onTap: () => unawaited(_toggleFavorite(song)),
                ),
                _bottomItem(
                  // HQ 边框：与其它三图标同尺寸(24)同色同亮度，右下小缺口。
                  icon: SizedBox(
                    width: 24,
                    height: 24,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Container(
                          width: 24,
                          height: 20,
                          margin: const EdgeInsets.only(top: 2),
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            border:
                                Border.all(color: Colors.white, width: 1.2),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: const Text(
                            'HQ',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                              color: Colors.white,
                              height: 1.0,
                            ),
                          ),
                        ),
                        Positioned(
                          right: -1,
                          bottom: 0,
                          child: Transform.rotate(
                            angle: -0.785,
                            child: Container(
                              width: 6,
                              height: 1.2,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  label: '音质',
                  onTap: () {
                    if (song == null) {
                      showAppToast(context, '该来源暂不支持切换音质');
                    } else if (_controller
                        .availableQualities(song)
                        .isEmpty) {
                      showAppToast(context, '当前音源未声明可用音质');
                    } else {
                      unawaited(_showQualitySheet(song));
                    }
                  },
                ),
                _bottomItem(
                  icon: Icon(
                    Icons.schedule,
                    size: 24,
                    color: _controller.sleepMinutes > 0
                        ? const Color(0xFFFF6B9D)
                        : Colors.white,
                  ),
                  label: _controller.sleepMinutes > 0
                      ? '定时 ${_controller.sleepMinutes}分'
                      : '定时',
                  onTap: () => unawaited(_showSleepSheet()),
                ),
                _bottomItem(
                  icon: const Icon(Icons.swap_horiz,
                      size: 24, color: Colors.white),
                  label: '换源',
                  onTap: () => unawaited(_showSourceSheet(song)),
                ),
        ],
      ),
    );
  }

  Widget _bottomItem({
    required Widget icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(height: 26, child: Center(child: icon)),
            const SizedBox(height: 3),
            Text(
              label,
              maxLines: 1,
              style: const TextStyle(
                  fontSize: 12, color: Colors.white70),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showSourceSheet(LxSong? song) async {
    if (song == null) {
      showAppToast(context, '外部音乐暂不支持换源');
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final entries = SubscriptionManager(prefs)
        .entries
        .where((e) => e.isLx)
        .toList();
    if (!mounted) return;
    if (entries.isEmpty) {
      showAppToast(context, '还没有洛雪音源，先去资源页添加');
      return;
    }
    final chosen = await showModalBottomSheet<SubscriptionEntry>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => GlassSurface(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(20)),
        tintOpacity: 0.42,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '换源播放当前歌曲',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: ctx.text1,
                  ),
                ),
                const SizedBox(height: 8),
                for (final entry in entries)
                  ListTile(
                    dense: true,
                    leading: Icon(
                      Icons.album,
                      color: entry.id == _controller.entry?.id
                          ? AppTheme.pink
                          : ctx.text3,
                    ),
                    title: Text(
                      entry.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: ctx.text1),
                    ),
                    trailing: entry.id == _controller.entry?.id
                        ? const Icon(Icons.check,
                            color: AppTheme.pink)
                        : null,
                    onTap: () => Navigator.pop(ctx, entry),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    if (chosen.id == _controller.entry?.id) {
      showAppToast(context, '已是当前音源');
      return;
    }
    showAppToast(context, '正在换源…');
    final error = await _controller.switchEntryAndReplay(
      chosen,
      resumeSeconds: _keepAlive.positionSeconds,
    );
    if (!mounted) return;
    showAppToast(
      context,
      error ?? '已换源继续播放',
      isError: error != null,
    );
  }

  Future<void> _toggleFavorite(LxSong? song) async {
    if (song == null) {
      showAppToast(context, '该来源暂不支持收藏');
      return;
    }
    await MusicLibraryStore.instance.toggleFavorite(song);
    if (!mounted) return;
    showAppToast(
      context,
      MusicLibraryStore.instance.isFavorite(song)
          ? '已加入我喜欢'
          : '已取消收藏',
    );
  }

  // ---------------- 底弹（音质/队列/定时） ----------------

  Future<void> _showQualitySheet(LxSong song) async {
    final available = _controller.availableQualities(song);
    if (available.isEmpty) return;
    final chosen = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => GlassSurface(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(20)),
        tintOpacity: 0.42,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '选择音质',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: ctx.text1,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final q in available.reversed)
                      GestureDetector(
                        onTap: () => Navigator.pop(ctx, q),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 8),
                          decoration: BoxDecoration(
                            color: q == _controller.currentQuality
                                ? AppTheme.pink
                                : ctx.chip,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Text(
                            LxSearchService.qualityLabel(q),
                            style: TextStyle(
                              fontSize: 13,
                              color:
                                  q == _controller.currentQuality
                                      ? Colors.white
                                      : ctx.text1,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    await _controller.replayCurrentWithQuality(chosen);
  }

  Future<void> _showQueueSheet() async {
    final queue = _controller.queue;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => GlassSurface(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(20)),
        tintOpacity: 0.42,
        child: SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.of(ctx).size.height * 0.62,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
                  child: Text(
                    '播放队列 · ${queue.length} 首',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: ctx.text1,
                    ),
                  ),
                ),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: queue.length,
                    itemBuilder: (context, i) {
                      final s = queue[i];
                      final isCurrent =
                          i == _controller.currentIndex;
                      return ListTile(
                        dense: true,
                        leading: Icon(
                          isCurrent
                              ? Icons.graphic_eq
                              : Icons.music_note,
                          size: 20,
                          color: isCurrent
                              ? AppTheme.pink
                              : ctx.text3,
                        ),
                        title: Text(
                          s.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            color: isCurrent
                                ? AppTheme.pink
                                : ctx.text1,
                          ),
                        ),
                        subtitle: Text(
                          s.singer,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12, color: ctx.text2),
                        ),
                        onTap: () {
                          Navigator.pop(ctx);
                          unawaited(
                              _controller.playList(queue, i));
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showSleepSheet() async {
    final chosen = await showModalBottomSheet<int>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => GlassSurface(
        borderRadius:
            const BorderRadius.vertical(top: Radius.circular(20)),
        tintOpacity: 0.42,
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '定时关闭',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: ctx.text1,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final minutes in const [0, 15, 30, 45, 60])
                      GestureDetector(
                        onTap: () => Navigator.pop(ctx, minutes),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 8),
                          decoration: BoxDecoration(
                            color: minutes ==
                                    _controller.sleepMinutes
                                ? AppTheme.pink
                                : ctx.chip,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Text(
                            minutes == 0 ? '关闭' : '$minutes 分钟',
                            style: TextStyle(
                              fontSize: 13,
                              color: minutes ==
                                      _controller.sleepMinutes
                                  ? Colors.white
                                  : ctx.text1,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    _controller.setSleepMinutes(chosen);
    if (chosen > 0) {
      showAppToast(context, '将在 $chosen 分钟后暂停播放');
    }
  }

  static String _formatDuration(int seconds) {
    if (seconds <= 0) return '0:00';
    final m = seconds ~/ 60;
    final sec = seconds % 60;
    return '$m:${sec.toString().padLeft(2, '0')}';
  }
}

/// 波形进度条（图一底部样式）：确定性条高，
/// 已播白色、未播半透明，进度点白圆。
class _WaveformPainter extends CustomPainter {
  const _WaveformPainter({required this.fraction});

  final double fraction;

  @override
  void paint(Canvas canvas, Size size) {
    const gap = 3.0;
    const barWidth = 2.4;
    final count = (size.width / (barWidth + gap)).floor();
    if (count <= 0) return;
    final playedX = size.width * fraction;
    for (var i = 0; i < count; i++) {
      final x = i * (barWidth + gap);
      final h = 6 +
          22 *
              (0.35 +
                  0.65 *
                      (0.5 +
                          0.5 *
                              math.sin(i * 1.7) *
                              math.cos(i * 0.43)));
      final paint = Paint()
        ..color = x <= playedX
            ? Colors.white
            : Colors.white.withValues(alpha: 0.35)
        ..strokeWidth = barWidth
        ..strokeCap = StrokeCap.round;
      canvas.drawLine(
        Offset(x, (size.height - h) / 2),
        Offset(x, (size.height + h) / 2),
        paint,
      );
    }
    canvas.drawCircle(
      Offset(playedX.clamp(6.0, size.width - 6), size.height / 2),
      6,
      Paint()..color = Colors.white,
    );
  }

  @override
  bool shouldRepaint(covariant _WaveformPainter oldDelegate) =>
      oldDelegate.fraction != fraction;
}

/// 黑胶纹路：同心圆纹 + 左上灰色反光弧（设计图 A）。
class _VinylPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2;
    final ring = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1
      ..color = Colors.white.withValues(alpha: 0.10);
    for (var f = 0.94; f > 0.56; f -= 0.055) {
      canvas.drawCircle(center, radius * f, ring);
    }
    final sheen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = radius * 0.055
      ..strokeCap = StrokeCap.round
      ..color = Colors.white.withValues(alpha: 0.55);
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius * 0.90),
      math.pi * 0.95,
      math.pi * 0.55,
      false,
      sheen,
    );
    // 中心孔
    canvas.drawCircle(
      center,
      5,
      Paint()..color = const Color(0xFF0B0B0D),
    );
    canvas.drawCircle(
      center,
      5,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1
        ..color = Colors.white.withValues(alpha: 0.5),
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// 唱臂：枢轴圆 + 斜杆 + 唱头小方块（设计图 A）。
class _TonearmPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final pivot = Offset(size.width * 0.62, size.height * 0.10);
    final head = Offset(size.width * 0.18, size.height * 0.94);
    // 枢轴底座
    canvas.drawCircle(
      pivot,
      size.width * 0.34,
      Paint()..color = const Color(0xFF23242A),
    );
    canvas.drawCircle(
      pivot,
      size.width * 0.34,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = Colors.white.withValues(alpha: 0.35),
    );
    // 配重杆（枢轴上方短节）
    canvas.drawLine(
      pivot,
      Offset(pivot.dx, pivot.dy - size.height * 0.085),
      Paint()
        ..strokeWidth = 9
        ..strokeCap = StrokeCap.round
        ..color = const Color(0xFF3A3B42),
    );
    // 唱臂杆
    canvas.drawLine(
      pivot,
      head,
      Paint()
        ..strokeWidth = 3.2
        ..strokeCap = StrokeCap.round
        ..color = Colors.white.withValues(alpha: 0.85),
    );
    canvas.drawCircle(
        pivot, 5, Paint()..color = const Color(0xFF3A3B42));
    // 唱头
    final rect = RRect.fromRectAndRadius(
      Rect.fromCenter(
          center: head, width: size.width * 0.52, height: 15),
      const Radius.circular(4),
    );
    canvas.drawRRect(rect, Paint()..color = const Color(0xFF17181C));
    canvas.drawRRect(
      rect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = Colors.white.withValues(alpha: 0.6),
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
