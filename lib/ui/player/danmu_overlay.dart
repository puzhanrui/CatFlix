import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../danmu/danmu_client.dart';
import '../../player/player_session.dart';

/// R73：播放页弹幕渲染层（横屏全屏与竖屏共用，盖在画面上、
/// 控件之下，IgnorePointer 不挡任何手势）。
///
/// 同步模型：以片内时间为唯一时钟。锚点 = (锚点片内秒, 锚点
/// 墙钟, 倍速, 是否播放)；播放中片内时间 = 锚点 + 墙钟差×倍速
/// 平滑推进（session.position 的上报频率不足以逐帧驱动）；
/// session 每次通知时与实际上报位置比对，偏差 >1.5 秒
/// （seek / 缓冲跳变 / 换集）或播放状态、倍速变化即重锚，
/// seek 后自动重对齐；暂停时片内时间冻结、弹幕停住。
///
/// 渲染轻量：单个 CustomPaint + RepaintBoundary；同屏上限
/// [_maxOnScreen] 条；滚动弹幕预分轨道（同轨后一条须等前一条
/// 尾巴完全进入画面才出发，分不到轨的直接丢弃，不叠字）；
/// TextPainter 按条缓存、离屏即淘汰。弹幕时长以片内秒计
/// （滚动 [_scrollSeconds] 秒横穿），倍速自然跟随。
class DanmuOverlay extends StatefulWidget {
  const DanmuOverlay({
    super.key,
    required this.session,
    required this.comments,
    required this.visible,
  });

  final PlayerSession session;
  final List<DanmuComment> comments;
  final bool visible;

  @override
  State<DanmuOverlay> createState() => _DanmuOverlayState();
}

class _DanmuOverlayState extends State<DanmuOverlay>
    with SingleTickerProviderStateMixin {
  static const int _maxOnScreen = 60;
  static const double _scrollSeconds = 8;
  static const double _fixedSeconds = 4;

  late final Ticker _ticker;
  final ValueNotifier<int> _frame = ValueNotifier<int>(0);

  // ---- 同步锚点 ----
  double _anchorMediaSec = 0;
  DateTime _anchorWall = DateTime.now();
  bool _anchorPlaying = false;
  double _anchorRate = 1;

  // ---- 轨道分配缓存（comments 身份 + 尺寸变化时重算） ----
  List<DanmuComment>? _lanedFor;
  Size _lanedSize = Size.zero;
  double _lanedFontSize = 0;

  /// 与 comments 等长的轨道号，-1 = 分不到轨丢弃
  /// （顶部/底部固定弹幕也分轨，分别从顶/底排）。
  List<int> _lanes = const <int>[];
  int _fixedLaneCount = 0;

  /// TextPainter 缓存（key = comments 下标），离屏淘汰。
  final Map<int, TextPainter> _painters = <int, TextPainter>{};

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((_) => _frame.value++);
    widget.session.addListener(_onSessionChanged);
    _reanchor();
    _syncTicker();
  }

  @override
  void didUpdateWidget(DanmuOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.session != widget.session) {
      oldWidget.session.removeListener(_onSessionChanged);
      widget.session.addListener(_onSessionChanged);
      _reanchor();
    }
    if (!identical(oldWidget.comments, widget.comments)) {
      _painters.clear();
      _lanedFor = null;
    }
    _syncTicker();
    _frame.value++;
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSessionChanged);
    _ticker.dispose();
    _frame.dispose();
    super.dispose();
  }

  bool get _shouldTick =>
      widget.visible && widget.comments.isNotEmpty && widget.session.isPlaying;

  void _syncTicker() {
    if (_shouldTick && !_ticker.isActive) {
      _ticker.start();
    } else if (!_shouldTick && _ticker.isActive) {
      _ticker.stop();
    }
  }

  double _mediaSecNow() {
    if (!_anchorPlaying) return _anchorMediaSec;
    final wallDelta =
        DateTime.now().difference(_anchorWall).inMilliseconds / 1000.0;
    return _anchorMediaSec + wallDelta * _anchorRate;
  }

  void _reanchor() {
    _anchorMediaSec =
        widget.session.position.inMilliseconds / 1000.0;
    _anchorWall = DateTime.now();
    _anchorPlaying = widget.session.isPlaying;
    _anchorRate = widget.session.rate <= 0 ? 1 : widget.session.rate;
  }

  void _onSessionChanged() {
    final session = widget.session;
    final playing = session.isPlaying;
    final rate = session.rate <= 0 ? 1.0 : session.rate;
    final reported = session.position.inMilliseconds / 1000.0;
    final drift = (reported - _mediaSecNow()).abs();
    if (playing != _anchorPlaying || rate != _anchorRate || drift > 1.5) {
      _reanchor();
    }
    _syncTicker();
    // 暂停中 seek 也要立刻重画到新位置的弹幕。
    _frame.value++;
  }

  /// 轨道分配：滚动弹幕按出发时间贪心分轨——同轨前一条的
  /// 尾巴（文字右端）进入画面后，后一条才可出发；固定弹幕
  /// （顶/底）同轨不重叠时间窗。文字宽按字数估算（CJK 为主，
  /// 每字约一个字号宽），只影响防重叠松紧，不影响绘制。
  void _ensureLanes(Size size, double fontSize) {
    if (identical(_lanedFor, widget.comments) &&
        _lanedSize == size &&
        _lanedFontSize == fontSize) {
      return;
    }
    _lanedFor = widget.comments;
    _lanedSize = size;
    _lanedFontSize = fontSize;
    final laneHeight = fontSize * 1.35;
    // 弹幕区占画面上部约 55%（横屏约 227pt / 竖屏约 492pt），
    // 轨道数封顶防同屏过密。
    final maxLanes =
        math.max(3, math.min(12, (size.height * 0.55 / laneHeight).floor()));
    _fixedLaneCount = math.min(4, maxLanes);

    final comments = widget.comments;
    final lanes = List<int>.filled(comments.length, -1);
    // 每条滚动轨：上一条尾巴完全进入画面的片内时刻。
    final scrollFreeAt = List<double>.filled(maxLanes, -1e9);
    final topFreeAt = List<double>.filled(_fixedLaneCount, -1e9);
    final bottomFreeAt = List<double>.filled(_fixedLaneCount, -1e9);

    for (var i = 0; i < comments.length; i++) {
      final c = comments[i];
      if (c.isTop || c.isBottom) {
        final freeAt = c.isTop ? topFreeAt : bottomFreeAt;
        for (var lane = 0; lane < freeAt.length; lane++) {
          if (c.timeSec >= freeAt[lane]) {
            lanes[i] = lane;
            freeAt[lane] = c.timeSec + _fixedSeconds;
            break;
          }
        }
        continue;
      }
      final textWidth = c.text.runes.length * fontSize;
      // 横穿速度（pt/片内秒）：(屏宽+文宽)/横穿秒数。
      final speed = (size.width + textWidth) / _scrollSeconds;
      // 尾巴进入画面时刻 = 出发 + 文宽/速度；再留 0.4 秒间隔。
      final tailInAt = c.timeSec + textWidth / speed + 0.4;
      // 选最早空闲的轨（首条轨优先，弹幕自然从上往下排）。
      var bestLane = -1;
      var bestFreeAt = double.infinity;
      for (var lane = 0; lane < maxLanes; lane++) {
        if (c.timeSec >= scrollFreeAt[lane] &&
            scrollFreeAt[lane] < bestFreeAt) {
          bestLane = lane;
          bestFreeAt = scrollFreeAt[lane];
          if (lane == 0) break;
        }
      }
      if (bestLane >= 0) {
        lanes[i] = bestLane;
        scrollFreeAt[bestLane] = tailInAt;
      }
    }
    _lanes = lanes;
  }

  TextPainter _painterFor(int index, DanmuComment comment, double fontSize) {
    final cached = _painters[index];
    if (cached != null) return cached;
    final painter = TextPainter(
      text: TextSpan(
        text: comment.text,
        style: TextStyle(
          color: Color(0xFF000000 | comment.colorRgb),
          fontSize: fontSize,
          fontWeight: FontWeight.w600,
          shadows: const <Shadow>[
            Shadow(offset: Offset(0, 1), blurRadius: 2, color: Colors.black),
            Shadow(offset: Offset(1, 0), blurRadius: 2, color: Colors.black),
          ],
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    _painters[index] = painter;
    return painter;
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible || widget.comments.isEmpty) {
      return const SizedBox.shrink();
    }
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.infinite,
          painter: _DanmuPainter(state: this, repaint: _frame),
        ),
      ),
    );
  }
}

class _DanmuPainter extends CustomPainter {
  _DanmuPainter({required this.state, required Listenable repaint})
      : super(repaint: repaint);

  final _DanmuOverlayState state;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final comments = state.widget.comments;
    if (comments.isEmpty) return;
    final fontSize = size.width > 500 ? 17.0 : 15.0;
    state._ensureLanes(size, fontSize);
    final lanes = state._lanes;
    final now = state._mediaSecNow();
    final laneHeight = fontSize * 1.35;
    // 顶部留出状态栏/顶栏空间（横屏 safe 约 0、竖屏约 47，
    // 统一 8pt 起排，顶栏渐变在弹幕之上不遮挡阅读）。
    const topInset = 8.0;

    var drawn = 0;
    final stillActive = <int>{};
    // comments 已按时间排序：二分找窗口起点，避免全表扫描
    // （整集可达上万条）。
    var lo = 0;
    var hi = comments.length;
    final windowStart = now - _DanmuOverlayState._scrollSeconds;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (comments[mid].timeSec < windowStart) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    for (var i = lo; i < comments.length; i++) {
      final c = comments[i];
      if (c.timeSec > now) break;
      final lane = i < lanes.length ? lanes[i] : -1;
      if (lane < 0) continue;
      final age = now - c.timeSec;
      final isFixed = c.isTop || c.isBottom;
      if (age > (isFixed
          ? _DanmuOverlayState._fixedSeconds
          : _DanmuOverlayState._scrollSeconds)) {
        continue;
      }
      if (drawn >= _DanmuOverlayState._maxOnScreen) break;
      final painter = state._painterFor(i, c, fontSize);
      final double x;
      final double y;
      if (c.isTop) {
        x = (size.width - painter.width) / 2;
        y = topInset + lane * laneHeight;
      } else if (c.isBottom) {
        x = (size.width - painter.width) / 2;
        // 底部固定弹幕排在画面下部、进度条上方区域。
        y = size.height - 110 - (lane + 1) * laneHeight;
      } else {
        final travel = size.width + painter.width;
        x = size.width - travel * (age / _DanmuOverlayState._scrollSeconds);
        y = topInset + lane * laneHeight;
      }
      painter.paint(canvas, Offset(x, y));
      stillActive.add(i);
      drawn++;
    }
    // 淘汰离屏条目的 TextPainter，缓存不随整集膨胀。
    if (state._painters.length > stillActive.length + 32) {
      state._painters.removeWhere((index, _) => !stillActive.contains(index));
    }
  }

  @override
  bool shouldRepaint(_DanmuPainter oldDelegate) =>
      !identical(oldDelegate.state.widget.comments, state.widget.comments) ||
      oldDelegate.state.widget.visible != state.widget.visible;
}
