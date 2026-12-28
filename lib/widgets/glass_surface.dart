import 'dart:ui';

import 'package:flutter/material.dart';

import '../core/app_settings.dart';
import 'theme.dart';

/// R46：全 App 统一的毛玻璃表面（详情页按钮/菜单、选集胶囊、
/// sheet、播放页按钮共用），对齐 biecuile 参考图：半透明罩 +
/// 背景模糊 + 细边，而不是实心底。
///
/// R87 浅色适配：默认罩/边随主题——深色黑罩白边（与历史
/// 完全一致，深色零回退），浅色白罩黑边，配语义色文字
/// （context.text1 等）可读。调用方显式传 [tintColor]/
/// [borderColor] 时尊重调用方、不随主题：压在海报/视频上
/// 且子项是固定白字/白图标的调用点应显式传 Colors.black
/// 黑罩（如播放页圆钮），否则浅色白罩 + 白字不可读。
///
/// 布局安全（R39 教训）：本组件不自带尺寸，宽高由调用方用
/// SizedBox/固定 padding 写死；内部无 Center/Align 裸撑满，
/// ClipRRect 半径与装饰半径一致，避免 BackdropFilter 溢出裁切区。
///
/// R46 设置 → 外观 → 液态玻璃：关时不用 BackdropFilter，改实心罩
/// （tint 不透明度抬到至少 0.85 保可读），布局尺寸与开时完全一致；
/// 开关经 AppSettings 监听即时生效。注意底栏胶囊是 main_shell 自有
/// BackdropFilter、不走本组件，不受此开关影响。
class GlassSurface extends StatelessWidget {
  const GlassSurface({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(Radius.circular(20)),
    this.tintOpacity = 0.32,
    this.tintColor,
    this.sigma = 18,
    this.borderOpacity = 0.18,
    this.borderColor,
    this.borderWidth = 0.8,
    this.padding,
    this.minLightTintOpacity = 0.72,
    this.blur = true,
  });

  final Widget child;
  final BorderRadius borderRadius;

  /// 罩层不透明度：按钮类 ~0.30，菜单/sheet 类 ~0.42 保可读。
  final double tintOpacity;

  /// 罩层颜色：null（默认）随主题（深黑/浅白）；显式传
  /// 则尊重调用方（选中态粉色、海报/视频上固定黑罩等）。
  final Color? tintColor;
  final double sigma;
  final double borderOpacity;

  /// 描边颜色：null（默认）随主题（深白/浅黑）；显式传
  /// 则尊重调用方。
  final Color? borderColor;
  final double borderWidth;
  final EdgeInsetsGeometry? padding;

  /// R114：浅色面板白罩下限（R88 默认 0.72 防面板
  /// 发灰）。顶部胶囊等小面积毛玻璃传更低值（如
  /// 0.50），让模糊透出来不发实；面板类不传保持
  /// 0.72。深色不受影响。
  final double minLightTintOpacity;

  /// R166：长列表网格卡传 false——每卡一个 BackdropFilter
  /// (sigma 18) 滚动时逐帧重模糊，资源页几十张卡全建在
  /// Stack 里，滑动卡顿且吃内存。关模糊只留半透明罩+细边，
  /// 压在氛围光晕上观感接近，滚动不再逐卡模糊。
  final bool blur;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: AppSettings.instance,
      builder: (context, _) {
        final liquidGlass = AppSettings.instance.liquidGlass;
        // R87：未显式传色时随主题；显式传色原样尊重。
        final effectiveTintColor =
            tintColor ?? (context.isDark ? Colors.black : Colors.white);
        final effectiveBorderColor =
            borderColor ?? (context.isDark ? Colors.white : Colors.black);
        // R129：dong 真机反馈毛玻璃/所有按钮不够透明——
        // 液态玻璃开时罩层统一乘 0.65（按钮 0.32→0.21、
        // sheet 0.42→0.27、强罩 0.55→0.36），模糊与细边
        // 不变保轮廓；关液态玻璃仍实心罩至少 0.85 保可读。
        var effectiveTintOpacity = liquidGlass
            ? tintOpacity * 0.65
            : (tintOpacity >= 0.85 ? tintOpacity : 0.85);
        // R88：浅色下面板类（tint>0.4 的 sheet/菜单）白罩
        // 0.42 压在深色遮罩+内容上发灰发蒙（真机截图：
        // 切换资源/切换平台面板），统一提到至少
        // minLightTintOpacity（默认 0.72）白毛玻璃；
        // R114 顶部胶囊传 0.50 让模糊透出；按钮类
        // ≤0.4 不动，深色全档不动。
        // R129：浅色下限同乘 0.65（面板 0.72→0.47、胶囊
        // 0.50→0.33），否则下限会把透明度顶回去。
        final lightFloor = liquidGlass
            ? minLightTintOpacity * 0.65
            : minLightTintOpacity;
        if (!context.isDark &&
            tintOpacity > 0.4 &&
            effectiveTintOpacity < lightFloor) {
          effectiveTintOpacity = lightFloor;
        }
        final surface = Container(
          padding: padding,
          decoration: BoxDecoration(
            color: effectiveTintColor.withValues(alpha: effectiveTintOpacity),
            borderRadius: borderRadius,
            border: Border.all(
              color: effectiveBorderColor.withValues(alpha: borderOpacity),
              width: borderWidth,
            ),
          ),
          child: child,
        );
        return ClipRRect(
          borderRadius: borderRadius,
          child: liquidGlass && blur
              ? BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
                  child: surface,
                )
              : surface,
        );
      },
    );
  }
}

/// R132：分组/资源卡片专用毛玻璃卡。dong 真机反馈资源页
/// 资源卡片、设置页通用/账号与服务等分组卡片实心灰底
/// 不好看，要求改毛玻璃透明。本组件 = GlassSurface
/// （半透明罩 + BackdropFilter 模糊 + 细亮边），罩层
/// 0.50（液态玻璃开时实际约 0.33），压在
/// AmbientGlowBackground 的淡光晕上透出颜色，不再是
/// 一块死灰；关液态玻璃时 GlassSurface 自动退实心罩
/// 保可读。布局尺寸由 child 决定，本组件不自带尺寸。
class GlassCard extends StatelessWidget {
  const GlassCard({
    super.key,
    required this.child,
    this.radius = 20,
    this.borderColor,
    this.borderWidth = 0.8,
    this.blur = true,
  });

  final Widget child;
  final double radius;
  final bool blur;

  /// 显式描边色（如资源卡当前使用态蓝边）；null 走
  /// GlassSurface 随主题的细亮边。
  final Color? borderColor;
  final double borderWidth;

  @override
  Widget build(BuildContext context) {
    return GlassSurface(
      borderRadius: BorderRadius.circular(radius),
      tintOpacity: 0.50,
      borderOpacity: borderColor == null ? 0.16 : 1.0,
      borderColor: borderColor,
      borderWidth: borderWidth,
      blur: blur,
      child: child,
    );
  }
}

/// R137：设置子页面统一页壳（dong 反馈子页面「还是显
/// 灰色」）：氛围光晕底 + 内容，半透明卡片透出淡色不再
/// 是实心灰。配合 Scaffold extendBodyBehindAppBar +
/// 透明 AppBar 使用时传 [topInset]，内容下移状态栏 +
/// 工具栏高度，光晕延伸到顶栏后；自带 SafeArea 页眉的
/// 页面不传。
class AmbientPage extends StatelessWidget {
  const AmbientPage({
    super.key,
    required this.child,
    this.topInset = false,
  });

  final Widget child;
  final bool topInset;

  @override
  Widget build(BuildContext context) {
    final content = topInset
        ? Padding(
            padding: EdgeInsets.only(
              top: MediaQuery.paddingOf(context).top + kToolbarHeight,
            ),
            child: child,
          )
        : child;
    return Stack(
      children: [
        const Positioned.fill(child: AmbientGlowBackground()),
        Positioned.fill(child: content),
      ],
    );
  }
}

/// R140：dong 反馈按钮底部泛红，光晕整体压淡一档
/// （粉 0.20→0.10、蓝紫 0.16→0.09、底部橙 0.13→0.06），
/// 毛玻璃只透一点淡色不再在底部堆红晕。
/// R132：页面氛围光晕底。纯黑底上毛玻璃透出来还是黑，
/// 看不出玻璃感，故在资源/设置页底下垫两团很淡的品牌
/// 色光晕（粉橙 + 蓝紫），GlassCard 模糊后透出淡淡
/// 颜色；浅色下光晕更淡。只做背景、不挡触摸，内容
/// 由调用方叠在上层（Stack）。
class AmbientGlowBackground extends StatelessWidget {
  const AmbientGlowBackground({super.key});

  @override
  Widget build(BuildContext context) {
    final dark = context.isDark;
    return IgnorePointer(
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: context.pageBg),
          Positioned(
            top: -140,
            right: -100,
            child: _glow(
              340,
              AppTheme.pink.withValues(alpha: dark ? 0.10 : 0.06),
            ),
          ),
          Positioned(
            top: 220,
            left: -160,
            child: _glow(
              380,
              const Color(0xFF6C5CE7)
                  .withValues(alpha: dark ? 0.09 : 0.05),
            ),
          ),
          Positioned(
            bottom: -160,
            right: -80,
            child: _glow(
              360,
              AppTheme.orange.withValues(alpha: dark ? 0.06 : 0.04),
            ),
          ),
        ],
      ),
    );
  }

  Widget _glow(double size, Color color) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(
          colors: [color, color.withValues(alpha: 0)],
        ),
      ),
    );
  }
}
