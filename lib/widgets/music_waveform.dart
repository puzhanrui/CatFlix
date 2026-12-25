import 'dart:math' as math;

import 'package:flutter/material.dart';

/// R142：音乐音波条（dong 选 B 白玻璃版）：右上角音乐
/// 入口中心与底部播放条中间共用。播放时各条按相位错开
/// 上下跳动，暂停/未播放停在静止高度；纯装饰动画，
/// 不读真实音频电平（无电平数据源，不造假数据口径，
/// 只是播放状态指示）。
class MusicWaveform extends StatefulWidget {
  const MusicWaveform({
    super.key,
    required this.playing,
    required this.color,
    this.barCount = 4,
    this.height = 14,
    this.barWidth = 2.4,
    this.gap = 2.2,
  });

  final bool playing;
  final Color color;
  final int barCount;
  final double height;
  final double barWidth;
  final double gap;

  @override
  State<MusicWaveform> createState() => _MusicWaveformState();
}

class _MusicWaveformState extends State<MusicWaveform>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    if (widget.playing) _controller.repeat();
  }

  @override
  void didUpdateWidget(covariant MusicWaveform oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playing && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!widget.playing && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final t = _controller.value * math.pi * 2;
        return SizedBox(
          height: widget.height,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              for (var i = 0; i < widget.barCount; i++) ...[
                if (i > 0) SizedBox(width: widget.gap),
                _bar(i, t),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _bar(int index, double t) {
    // 静止高度错落（中间高两边低）；播放时叠加相位
    // 错开的正弦起伏，每条节奏不同。
    final center = (widget.barCount - 1) / 2;
    final base = 1.0 - (index - center).abs() / (center + 1) * 0.45;
    final wave = widget.playing
        ? 0.62 + 0.38 * math.sin(t + index * 1.35)
        : 0.72;
    final h = (widget.height * base * wave)
        .clamp(3.0, widget.height)
        .toDouble();
    return Container(
      width: widget.barWidth,
      height: h,
      decoration: BoxDecoration(
        color: widget.color,
        borderRadius: BorderRadius.circular(widget.barWidth / 2),
      ),
    );
  }
}
