import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../widgets/glass_surface.dart';
import '../widgets/theme.dart';

import 'root_messenger.dart';

/// 全 App 统一提示（R42，对标 biecuile 的黑药丸）：
/// 贴合文字宽度的小黑 pill，居中浮在底栏上方，短提示约 2 秒消失。
///
/// R41 的切源提示是 floating SnackBar + 左右各 24pt margin，真机上
/// 几乎通栏成一条宽黑框，用户明确不要那个框；TMDB 保存等处还是旧的
/// 浅色通栏 SnackBar。本文件是全 App 唯一提示入口，旧 SnackBar
/// 构造全部收敛到这里。
///
/// 实现：透明外层 SnackBar + 居中 shrink-wrap 内容。
/// - 外层 SnackBar 背景透明、elevation 0、padding 0，无可见宽框；
///   margin 左右按屏宽算到内容区正好居中、宽 ≤ 屏宽 80%，
///   bottom 92pt 浮在底栏（占屏底 8+62=70pt）上方 22pt。
/// - 内层深色圆角容器只包文字：Row(mainAxisSize.min) + 文字
///   ConstrainedBox 限宽，短文案 pill 就短，长文案在上限内换行。
///   不用 Flexible 包文字——flex 子项会把 pill 撑到内容区全宽，
///   正是 R41 宽黑框的成因。
/// - 仍挂根 ScaffoldMessenger（MaterialApp 的 scaffoldMessengerKey，
///   见 root_messenger.dart）：弹层 pop 前调用、pop 后提示仍留满
///   时长；连点先 hideCurrentSnackBar，不排队。
/// - [isError] 只加一个克制的红色小图标 + 淡红描边，主体仍黑药丸。
/// - [actionLabel]/[onAction] 给了才渲染按钮，点击先收提示再回调。
///
/// 时长规则（[duration] 显式传入时以它为准）：短提示 2 秒；
/// 文案越长停留越久以便读完——>28 字 3 秒、>56 字 4 秒、
/// >96 字 5 秒封顶；错误提示至少 3 秒；带 action 至少 4 秒
/// （留出点按时间）。
void showAppToast(
  BuildContext context,
  String message, {
  bool isError = false,
  String? actionLabel,
  VoidCallback? onAction,
  Duration? duration,
}) {
  final messenger = ScaffoldMessenger.of(context);
  // 连点不排队：先收上一条（带退出动画），新的一条随即顶上。
  messenger.hideCurrentSnackBar();

  final screenWidth = MediaQuery.sizeOf(context).width;
  // pill 最大宽度：屏宽 80%，宽屏（横屏/平板）封顶 520pt，
  // 免得长错误文案拉成一条长带。
  final maxPillWidth = math.min(screenWidth * 0.8, 520.0);
  // 外层内容区与 pill 上限同宽并居中，透明区域不向两侧多占。
  final sideMargin = math.max(0.0, (screenWidth - maxPillWidth) / 2);
  final label =
      (actionLabel != null && actionLabel.isNotEmpty) ? actionLabel : null;
  final hasAction = label != null;
  // 文字可用宽 = pill 上限 - 左右内边距 - 图标位 - action 位。
  final textMaxWidth = math.max(
    80.0,
    maxPillWidth - 32 - (isError ? 24 : 0) - (hasAction ? 104 : 0),
  );

  messenger.showSnackBar(
    SnackBar(
      content: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // R46：toast 药丸改毛玻璃（原黑 0.88 实心），tint 0.70 保可读。
          // R87：选浅色玻璃方案——不传 tintColor，GlassSurface
          // 默认随主题（深黑罩/浅白罩），文字/描边走语义色，
          // 两档都可读；错误红边/红图标不变。
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxPillWidth),
            child: GlassSurface(
              borderRadius: BorderRadius.circular(20),
              tintOpacity: 0.70,
              borderColor: isError ? const Color(0xFFFF6B6B) : context.text1,
              borderOpacity: isError ? 0.45 : 0.08,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isError) ...[
                  const Icon(
                    Icons.error_outline,
                    size: 16,
                    color: Color(0xFFFF6B6B),
                  ),
                  const SizedBox(width: 8),
                ],
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: textMaxWidth),
                  child: Text(
                    message,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: context.text1,
                      fontSize: 14,
                      height: 1.3,
                    ),
                  ),
                ),
                if (label != null) ...[
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 96),
                    child: TextButton(
                      style: TextButton.styleFrom(
                        // 深色黑罩上淡粉可读；浅色白罩改 App 粉保对比。
                        foregroundColor: context.isDark
                            ? const Color(0xFFFF8FA3)
                            : AppTheme.pink,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        minimumSize: Size.zero,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () {
                        messenger.hideCurrentSnackBar();
                        onAction?.call();
                      },
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
              ),
            ),
          ),
        ],
      ),
      backgroundColor: Colors.transparent,
      elevation: 0,
      padding: EdgeInsets.zero,
      behavior: SnackBarBehavior.floating,
      margin: EdgeInsets.fromLTRB(sideMargin, 0, sideMargin, 92),
      duration: duration ?? _defaultToastDuration(message, isError, hasAction),
    ),
  );
}

/// 收掉当前提示（若有）。详情页 dispose 用：播放失败的报错条挂在
/// 根 ScaffoldMessenger 上，页面 pop 后仍按原时长停留、盖住下一页
/// （R41 视频实证），离开详情页时必须主动收掉。
void hideAppToast() {
  rootMessengerKey.currentState?.hideCurrentSnackBar();
}

/// 默认时长：见 [showAppToast] 的时长规则。
Duration _defaultToastDuration(String message, bool isError, bool hasAction) {
  final length = message.runes.length;
  var seconds = 2;
  if (length > 28) seconds = 3;
  if (length > 56) seconds = 4;
  if (length > 96) seconds = 5;
  if (isError && seconds < 3) seconds = 3;
  if (hasAction && seconds < 4) seconds = 4;
  return Duration(seconds: seconds);
}
