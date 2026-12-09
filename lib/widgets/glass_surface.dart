import 'dart:ui';

import 'package:flutter/material.dart';

import '../core/app_settings.dart';

/// R46：全 App 统一的深色毛玻璃表面（详情页按钮/菜单、选集胶囊、
/// sheet、播放页按钮共用），对齐 biecuile 参考图：半透明深底 +
/// 背景模糊 + 细亮边，而不是实心黑底。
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
    this.tintColor = Colors.black,
    this.sigma = 18,
    this.borderOpacity = 0.18,
    this.borderColor = Colors.white,
    this.padding,
  });

  final Widget child;
  final BorderRadius borderRadius;

  /// 深色罩层不透明度：按钮类 ~0.30，菜单/sheet 类 ~0.42 保可读。
  final double tintOpacity;

  /// 罩层颜色：默认黑；选中态可传粉色等。
  final Color tintColor;
  final double sigma;
  final double borderOpacity;
  final Color borderColor;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: AppSettings.instance,
      builder: (context, _) {
        final liquidGlass = AppSettings.instance.liquidGlass;
        // 关液态玻璃：实心罩，tint 至少 0.85 保文字可读。
        final effectiveTintOpacity =
            liquidGlass || tintOpacity >= 0.85 ? tintOpacity : 0.85;
        final surface = Container(
          padding: padding,
          decoration: BoxDecoration(
            color: tintColor.withValues(alpha: effectiveTintOpacity),
            borderRadius: borderRadius,
            border: Border.all(
              color: borderColor.withValues(alpha: borderOpacity),
              width: 0.8,
            ),
          ),
          child: child,
        );
        return ClipRRect(
          borderRadius: borderRadius,
          child: liquidGlass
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
