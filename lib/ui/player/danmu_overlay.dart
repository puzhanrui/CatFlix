import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../danmu/danmu_client.dart';
import '../../danmu/danmu_settings.dart';
import '../../player/player_session.dart';

/// R73：播放页弹幕渲染层（横屏全屏与竖屏共用，盖在画面上、
/// 控件之下，IgnorePointer 不挡任何手势）。
/// R74：渲染参数全部接视频页弹幕面板（[DanmuSettings]）：
/// 不透明度/字号/粗细/描边/显示区域/滚动时长/屏蔽顶部/
/// 屏蔽底部/炫彩，面板滑杆拖动即时生效（监听 settings
/// 通知重绘，轨道与 TextPainter 按参数签名失效重算）；
/// 「覆盖整个屏幕（含黑边）」由播放页决定本层矩形
/// （全屏 or 视频画面矩形），本层只铺满给定的矩形。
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
/// （滚动时长 = 面板「滚动时长」秒横穿），倍速自然跟随。
class DanmuOverlay extends StatefulWidget {
  const DanmuOverlay({
    super.key,
    required this.session,
    required this.comments,
    required this.visible,
    required this.settings,
  });

  final PlayerSession session;
  final List<DanmuComment> comments;
  final bool visible;

  /// R74 面板设置（单例传入便于监听/测试替换）。
  final DanmuSettings settings;

  @override
  State<DanmuOverlay> createState() => _DanmuOverlayState();
}

/// 一条弹幕的绘制缓存：填充 painter + 描边 painter（描边
/// 宽度 0 时为 null）。[styleSig] 为生成时的样式签名，
/// 面板改字号/粗细/描边/不透明度后签名变化即重建；
/// [colorfulRgb] 是炫彩判定结果（null = 不炫彩），在该条
/// 首次上屏时定死、样式重建时保留——所以炫彩开关只影响
/// 之后新出现的弹幕，已上屏的不变（照 biecuile 副文案）。
class _DanmuText {
  _DanmuText({
    required this.fill,
    required this.strokePainter,
    required this.styleSig,
    required this.colorfulRgb,
  });

  final TextPainter fill;
  final TextPainter? strokePainter;
  final String styleSig;
  final int? colorfulRgb;

  double get width => fill.width;

  void paint(Canvas canvas, Offset offset) {
    strokePainter?.paint(canvas, offset);
    fill.paint(canvas, offset);
  }
}

class _DanmuOverlayState extends State<DanmuOverlay>
    with SingleTickerProviderStateMixin {
  static const int _maxOnScreen = 60;
  static const double _fixedSeconds = 4;

  /// 炫彩调色板（白色弹幕随机换色 + 渐变描边）。
  static const List<int> _colorfulPalette = <int>[
    0xFFFF5C8A,
    0xFFFFB84D,
    0xFF6EE7A0,
    0xFF5CC8FF,
    0xFFB78CFF,
    0xFFFF8A5C,
  ];

  /// 白色弹幕被炫彩命中的比例。
  static const double _colorfulRatio = 0.35;

  late final Ticker _ticker;
  final ValueNotifier<int> _frame = ValueNotifier<int>(0);
  final math.Random _random = math.Random();

  // ---- 同步锚点 ----
  double _anchorMediaSec = 0;
  DateTime _anchorWall = DateTime.now();
  bool _anchorPlaying = false;
  double _anchorRate = 1;

  // ---- 轨道分配缓存（comments 身份 + 尺寸 + 相关设置变化时重算） ----
  List<DanmuComment>? _lanedFor;
  String _lanedSig = '';

  /// 与 comments 等长的轨道号，-1 = 分不到轨/被屏蔽丢弃
  /// （顶部/底部固定弹幕也分轨，分别从顶/底排）。
  List<int> _lanes = const <int>[];
  int _fixedLaneCount = 0;

  /// 绘制缓存（key = comments 下标），离屏淘汰。
  final Map<int, _DanmuText> _texts = <int, _DanmuText>{};

  DanmuSettings get _settings => widget.settings;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((_) => _frame.value++);
    widget.session.addListener(_onSessionChanged);
    _settings.addListener(_onSettingsChanged);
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
    if (oldWidget.settings != widget.settings) {
      oldWidget.settings.removeListener(_onSettingsChanged);
      _settings.addListener(_onSettingsChanged);
    }
    if (!identical(oldWidget.comments, widget.comments)) {
      _texts.clear();
      _lanedFor = null;
    }
    _syncTicker();
    _frame.value++;
  }

  @override
  void dispose() {
    widget.session.removeListener(_onSessionChanged);
    _settings.removeListener(_onSettingsChanged);
    _ticker.dispose();
    _frame.dispose();
    super.dispose();
  }

  /// R74：面板改设置即时重绘（暂停时 ticker 不跑也要刷新，
  /// 滑杆拖动能实时看到弹幕变化）。轨道/绘制缓存靠签名
  /// 在 paint 时按需失效，这里不整表清空（炫彩判定要保留）。
  void _onSettingsChanged() {
    _frame.value++;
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
    _anchorMediaSec = widget.session.position.inMilliseconds / 1000.0;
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
  ///
  /// R74：轨道数由面板「显示区域」（占本层高度百分比）决定，
  /// 滚动速度由「滚动时长」决定；被屏蔽的顶部/底部弹幕
  /// 直接分 -1 丢弃。任一相关参数变化（签名不同）即重分轨。
  void _ensureLanes(Size size) {
    final settings = _settings;
    final sig = '${size.width}x${size.height}'
        '|f${settings.fontSize}|a${settings.areaPercent}'
        '|s${settings.scrollSeconds}'
        '|t${settings.blockTop}|b${settings.blockBottom}';
    if (identical(_lanedFor, widget.comments) && _lanedSig == sig) {
      return;
    }
    _lanedFor = widget.comments;
    _lanedSig = sig;
    final fontSize = settings.fontSize;
    final laneHeight = fontSize * 1.35;
    // 显示区域：轨道区占本层高度的百分比（默认 16% 照截图；
    // 至少 1 轨、封顶 24 轨防同屏过密，同屏另有 60 条上限）。
    final areaHeight = size.height * settings.areaPercent / 100;
    final maxLanes =
        math.max(1, math.min(24, (areaHeight / laneHeight).round()));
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
        // R74 屏蔽顶部/底部弹幕：对应模式直接丢弃。
        if (c.isTop && settings.blockTop) continue;
        if (c.isBottom && settings.blockBottom) continue;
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
      // 横穿速度（pt/片内秒）：(屏宽+文宽)/滚动时长。
      final speed = (size.width + textWidth) / settings.scrollSeconds;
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

  FontWeight get _fontWeight => switch (_settings.weight) {
        0 => FontWeight.w400,
        2 => FontWeight.w800,
        _ => FontWeight.w600,
      };

  /// 样式签名：字号/粗细/描边/不透明度任一变化即重建
  /// painter（炫彩判定不在签名里，见 [_DanmuText]）。
  String get _styleSig {
    final s = _settings;
    return 'f${s.fontSize}|w${s.weight}|k${s.stroke}|o${s.opacity}';
  }

  _DanmuText _textFor(int index, DanmuComment comment) {
    final sig = _styleSig;
    final cached = _texts[index];
    if (cached != null && cached.styleSig == sig) return cached;
    final settings = _settings;
    // 炫彩判定只在该条首次上屏时做一次并定死：开启后新
    // 出现的白色弹幕一部分随机彩色；已上屏的（含样式重建
    // 的）保持原判定，关掉炫彩也不回改已上屏的彩色条。
    final int? colorfulRgb;
    if (cached != null) {
      colorfulRgb = cached.colorfulRgb;
    } else if (settings.colorful &&
        comment.colorRgb == 0xFFFFFF &&
        _random.nextDouble() < _colorfulRatio) {
      colorfulRgb =
          _colorfulPalette[_random.nextInt(_colorfulPalette.length)];
    } else {
      colorfulRgb = null;
    }
    final alpha = (settings.opacity.clamp(0.0, 1.0) * 255).round();
    final fillRgb = colorfulRgb ?? comment.colorRgb;
    final fill = TextPainter(
      text: TextSpan(
        text: comment.text,
        style: TextStyle(
          color: Color((alpha << 24) | fillRgb),
          fontSize: settings.fontSize,
          fontWeight: _fontWeight,
        ),
      ),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    TextPainter? strokePainter;
    if (settings.stroke > 0) {
      final strokePaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = settings.stroke
        ..strokeJoin = StrokeJoin.round;
      if (colorfulRgb != null) {
        // 炫彩渐变描边：填充色 → 粉橙渐变，横贯文字宽。
        strokePaint.shader = LinearGradient(
          colors: <Color>[
            Color((alpha << 24) | colorfulRgb),
            Color((alpha << 24) | 0xFFFF8A5C),
          ],
        ).createShader(
          Rect.fromLTWH(0, 0, math.max(1, fill.width), settings.fontSize),
        );
      } else {
        strokePaint.color = Color(alpha << 24);
      }
      strokePainter = TextPainter(
        text: TextSpan(
          text: comment.text,
          style: TextStyle(
            fontSize: settings.fontSize,
            fontWeight: _fontWeight,
            foreground: strokePaint,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
    }
    final entry = _DanmuText(
      fill: fill,
      strokePainter: strokePainter,
      styleSig: sig,
      colorfulRgb: colorfulRgb,
    );
    _texts[index] = entry;
    return entry;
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
    final settings = state._settings;
    final fontSize = settings.fontSize;
    final scrollSeconds = settings.scrollSeconds;
    state._ensureLanes(size);
    final lanes = state._lanes;
    final now = state._mediaSecNow();
    final laneHeight = fontSize * 1.35;
    // 顶部留出状态栏/顶栏空间（横屏 safe 约 0、竖屏约 47，
    // 统一 8pt 起排，顶栏渐变在弹幕之上不遮挡阅读）。
    const topInset = 8.0;
    // 底部固定弹幕排在画面下部、进度条上方区域；本层是
    // 视频矩形时（竖屏矩形较矮）边距按高度比例收窄，
    // 不把底部弹幕顶到画面中部。
    final bottomMargin = math.min(110.0, size.height * 0.25);

    var drawn = 0;
    final stillActive = <int>{};
    // comments 已按时间排序：二分找窗口起点，避免全表扫描
    // （整集可达上万条）。
    var lo = 0;
    var hi = comments.length;
    final windowStart = now - scrollSeconds;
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
      if (age >
          (isFixed ? _DanmuOverlayState._fixedSeconds : scrollSeconds)) {
        continue;
      }
      if (drawn >= _DanmuOverlayState._maxOnScreen) break;
      final text = state._textFor(i, c);
      final double x;
      final double y;
      if (c.isTop) {
        x = (size.width - text.width) / 2;
        y = topInset + lane * laneHeight;
      } else if (c.isBottom) {
        x = (size.width - text.width) / 2;
        y = size.height - bottomMargin - (lane + 1) * laneHeight;
      } else {
        final travel = size.width + text.width;
        x = size.width - travel * (age / scrollSeconds);
        y = topInset + lane * laneHeight;
      }
      text.paint(canvas, Offset(x, y));
      stillActive.add(i);
      drawn++;
    }
    // 淘汰离屏条目的绘制缓存，缓存不随整集膨胀。
    if (state._texts.length > stillActive.length + 32) {
      state._texts.removeWhere((index, _) => !stillActive.contains(index));
    }
  }

  @override
  bool shouldRepaint(_DanmuPainter oldDelegate) =>
      !identical(oldDelegate.state.widget.comments, state.widget.comments) ||
      oldDelegate.state.widget.visible != state.widget.visible ||
      oldDelegate.state.widget.settings != state.widget.settings;
}
