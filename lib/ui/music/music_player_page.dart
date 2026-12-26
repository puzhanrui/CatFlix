import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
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

/// R145：播放页上半按图二（全屏封面+无卡片唱机+居中歌名歌手+歌词5行），
/// 进度条以下保持 R144 定版。原 R143 1A+C——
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

  @override
  Widget build(BuildContext context) {
    final song = _isLx ? _controller.currentSong : null;
    final imgUrl = song?.imgUrl ?? _keepAlive.artworkUrl;
    return Scaffold(
      backgroundColor: const Color(0xFF0B0C0F),
      body: Stack(
        children: [
          // R145 图二：全屏封面铺满 + 轻微压暗（无封面深色渐变兜底）。
          Positioned.fill(
            child: imgUrl.isNotEmpty
                ? Image.network(
                    imgUrl,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) =>
                        const DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            Color(0xFF2A2D33),
                            Color(0xFF0B0C0F),
                          ],
                        ),
                      ),
                    ),
                  )
                : const DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          Color(0xFF2A2D33),
                          Color(0xFF0B0C0F),
                        ],
                      ),
                    ),
                  ),
          ),
          const Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Color(0x40000000),
                    Color(0x26000000),
                    Color(0xB3000000),
                    Color(0xE6000000),
                  ],
                  stops: [0.0, 0.45, 0.78, 1.0],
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
          const SizedBox(width: 48),
        ],
      ),
    );
  }

  // ---------------- A 黑胶唱机页 ----------------

  Widget _buildVinylPage(LxSong? song, String imgUrl) {
    return SingleChildScrollView(
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(0, 4, 0, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          _buildTurntable(imgUrl),
          const SizedBox(height: 18),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              _songName(song),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 26,
                fontWeight: FontWeight.bold,
                color: Colors.white,
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            _singer(song).isEmpty ? '未知歌手' : _singer(song),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style:
                const TextStyle(fontSize: 15, color: Colors.white70),
          ),
          const SizedBox(height: 16),
          GestureDetector(
            onTap: () => unawaited(_pageController.animateToPage(
              1,
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOut,
            )),
            behavior: HitTestBehavior.opaque,
            child: SizedBox(
              height: 150,
              width: double.infinity,
              child: _buildLyricPreview(song),
            ),
          ),
        ],
      ),
    );
  }

  /// 图二歌词 5 行：当前行大字高亮（逐字粉色），上下各两行。
  Widget _buildLyricPreview(LxSong? song) {
    if (_controller.resolving) {
      return const Center(
        child: Text('取流中…',
            style: TextStyle(fontSize: 15, color: Colors.white70)),
      );
    }
    if (song == null || _lyrics.isEmpty) {
      return Center(
        child: Text(
          song == null ? '外部音乐，暂无歌词' : '暂无歌词',
          style:
              const TextStyle(fontSize: 15, color: Colors.white54),
        ),
      );
    }
    final current = _currentLyricIndex;
    final pos = _keepAlive.positionSeconds;
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        for (var offset = -2; offset <= 2; offset++)
          SizedBox(
            height: 30,
            child: Center(
              child: _previewLine(current + offset, offset, pos),
            ),
          ),
      ],
    );
  }

  Widget _previewLine(int index, int offset, double pos) {
    if (index < 0 || index >= _lyrics.length) {
      return const SizedBox.shrink();
    }
    final line = _lyrics[index];
    if (offset == 0) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: _karaokeText(line, index, pos,
            fontSize: 20, textAlign: TextAlign.center),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Text(
        line.text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 15,
          color: Colors.white
              .withValues(alpha: offset.abs() == 1 ? 0.62 : 0.42),
        ),
      ),
    );
  }

  /// 图二唱机：无卡片无边框，深灰烟熏唱片靠右完整，
  /// 唱臂左上斜搭、唱针落沟纹，播放旋转暂停停。
  Widget _buildTurntable(String imgUrl) {
    final width = MediaQuery.of(context).size.width;
    final disc = (width * 0.76).clamp(260.0, 330.0);
    return SizedBox(
      width: width,
      height: disc + 8,
      child: Stack(
        children: [
          Positioned(
            right: 6,
            top: 4,
            child: RotationTransition(
              turns: _spin,
              child: Container(
                width: disc,
                height: disc,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: const Color(0xE61E1F22),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.55),
                      blurRadius: 26,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                child: CustomPaint(
                  painter: _VinylPainter(),
                  child: Center(
                    child: Container(
                      width: disc * 0.44,
                      height: disc * 0.44,
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        color: Color(0xFF23242A),
                      ),
                      child: ClipOval(
                        child: imgUrl.isEmpty
                            ? const ColoredBox(
                                color: Color(0xFF23242A),
                                child: Icon(Icons.music_note,
                                    color: Colors.white54, size: 44),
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
          // 唱臂：左上枢轴斜伸到唱片左上沟纹。
          Positioned(
            left: width - disc - 18,
            top: 0,
            child: SizedBox(
              width: disc * 0.60,
              height: disc * 0.52,
              child: CustomPaint(painter: _TonearmPainter()),
            ),
          ),
        ],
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
      padding: const EdgeInsets.fromLTRB(24, 90, 24, 170),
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
              alignment: Alignment.center,
              child: isCurrent
                  ? _karaokeText(line, i, pos, textAlign: TextAlign.center)
                  : Text(
                      line.text,
                      maxLines: 2,
                      textAlign: TextAlign.center,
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
  Widget _karaokeText(LyricLine line, int index, double pos,
      {double fontSize = 22, TextAlign textAlign = TextAlign.left}) {
    final start = line.timeSec;
    final end = index + 1 < _lyrics.length
        ? _lyrics[index + 1].timeSec
        : start + 4;
    final span = math.max(0.5, end - start);
    final fraction = ((pos - start) / span).clamp(0.0, 1.0);
    final text = line.text;
    final sung =
        (fraction * text.length).round().clamp(0, text.length);
    final base = TextStyle(
      fontSize: fontSize,
      height: 1.25,
      fontWeight: FontWeight.bold,
    );
    return RichText(
      textAlign: textAlign,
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
                  height: 28,
                  width: double.infinity,
                  child: CustomPaint(
                    painter: _LineProgressPainter(fraction: fraction),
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
          // R148：模式切换不弹窗（胶囊盖播放钮，dong 真机反馈）；
          // 按下即切换、56pt 点击区，图标自绘三态统一线宽。
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (_) => _controller.cycleLoopMode(),
            child: SizedBox(
              width: 56,
              height: 56,
              child: Center(
                child: CustomPaint(
                  size: const Size(28, 28),
                  painter: _PlayModePainter(mode: loop),
                ),
              ),
            ),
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

/// R147：细线进度条（dong 定案删波形）：
/// 已播白色、未播半透明，圆拖点。
class _LineProgressPainter extends CustomPainter {
  const _LineProgressPainter({required this.fraction});

  final double fraction;

  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height / 2;
    final playedX = (size.width * fraction).clamp(0.0, size.width);
    final track = Paint()
      ..color = Colors.white.withValues(alpha: 0.22)
      ..strokeWidth = 1.2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(0, y), Offset(size.width, y), track);
    final played = Paint()
      ..color = Colors.white.withValues(alpha: 0.75)
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(0, y), Offset(playedX, y), played);
    canvas.drawCircle(
      Offset(playedX.clamp(4.0, size.width - 4), y),
      4,
      Paint()..color = Colors.white.withValues(alpha: 0.85),
    );
  }

  @override
  bool shouldRepaint(covariant _LineProgressPainter oldDelegate) =>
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

/// 唱臂：左上枢轴 + 斜杆 + 唱头，唱针落左上沟纹（图二）。
class _TonearmPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final pivot = Offset(size.width * 0.16, size.height * 0.16);
    final head = Offset(size.width * 0.94, size.height * 0.92);
    // 配重：枢轴左上短节
    canvas.drawLine(
      pivot,
      Offset(size.width * 0.03, size.height * 0.03),
      Paint()
        ..strokeWidth = 10
        ..strokeCap = StrokeCap.round
        ..color = const Color(0xFF3A3B42),
    );
    // 枢轴底座
    canvas.drawCircle(
        pivot, 24, Paint()..color = const Color(0xFF17181C));
    canvas.drawCircle(
      pivot,
      24,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..color = Colors.white.withValues(alpha: 0.35),
    );
    canvas.drawCircle(
        pivot, 14, Paint()..color = const Color(0xFF3A3B42));
    canvas.drawCircle(
        pivot, 5, Paint()..color = const Color(0xFF17181C));
    // 唱臂杆
    canvas.drawLine(
      pivot,
      head,
      Paint()
        ..strokeWidth = 4.5
        ..strokeCap = StrokeCap.round
        ..color = const Color(0xFF2A2B30),
    );
    canvas.drawLine(
      pivot,
      head,
      Paint()
        ..strokeWidth = 1.6
        ..strokeCap = StrokeCap.round
        ..color = Colors.white.withValues(alpha: 0.55),
    );
    // 唱头（沿臂方向小方块）
    canvas.save();
    canvas.translate(head.dx, head.dy);
    canvas.rotate(0.72);
    final rect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: Offset.zero, width: 30, height: 13),
      const Radius.circular(3),
    );
    canvas.drawRRect(rect, Paint()..color = const Color(0xFF17181C));
    canvas.drawRRect(
      rect,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.1
        ..color = Colors.white.withValues(alpha: 0.6),
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}


/// R148：播放模式三态自绘图标（照 dong 参考图形态重写，
/// 不用素材）：0 列表循环双箭头、1 单曲方框带 1、
/// 2 随机交叉箭头。统一 28pt、线宽 2.2、圆头。
class _PlayModePainter extends CustomPainter {
  const _PlayModePainter({required this.mode});
  final int mode;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final w = size.width, h = size.height;
    void arrowHead(Offset tip, double dx, double dy) {
      canvas.drawLine(tip, tip + Offset(dx, dy), paint);
      canvas.drawLine(tip, tip + Offset(dx, -dy), paint);
    }
    if (mode == 1) {
      final rect = RRect.fromRectAndRadius(
          Rect.fromLTWH(3, 5, w - 6, h - 10), const Radius.circular(6));
      canvas.drawRRect(rect, paint);
      // 右上小箭头
      canvas.drawLine(Offset(w - 9, 5), Offset(w - 4, 1.5), paint);
      arrowHead(Offset(w - 3.5, 1.5), -4.5, 1.2);
      final tp = TextPainter(
        text: const TextSpan(
            text: '1',
            style: TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
                height: 1)),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset((w - tp.width) / 2, (h - tp.height) / 2));
    } else if (mode == 2) {
      final path1 = Path()
        ..moveTo(2, 8)
        ..cubicTo(w * 0.45, 8, w * 0.55, h - 8, w - 7, h - 8);
      final path2 = Path()
        ..moveTo(2, h - 8)
        ..cubicTo(w * 0.45, h - 8, w * 0.55, 8, w - 7, 8);
      canvas.drawPath(path1, paint);
      canvas.drawPath(path2, paint);
      arrowHead(Offset(w - 2.5, h - 8), -5.5, 4);
      arrowHead(Offset(w - 2.5, 8), -5.5, 4);
    } else {
      // 双箭头循环：上弧向右、下弧向左
      final rect = Rect.fromLTWH(4, 6, w - 8, h - 12);
      canvas.drawArc(rect, -2.75, 2.35, false, paint);
      canvas.drawArc(rect, 0.39, 2.35, false, paint);
      arrowHead(Offset(w - 3.5, 9), -5, 3.2);
      arrowHead(Offset(3.5, h - 9), 5, 3.2);
    }
  }

  @override
  bool shouldRepaint(_PlayModePainter old) => old.mode != mode;
}
