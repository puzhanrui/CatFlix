import 'package:media_kit/media_kit.dart';

import '../core/logging/app_logger.dart';

/// R43：MPV 原生属性访问的唯一隔离层。
///
/// media_kit 的 Dart 层（Player.stream / setRate / seek 等）不暴露
/// hwdec（硬解开关）、brightness/contrast/saturation（画面调节）、
/// video-codec/audio-codec/video-bitrate/cache-speed（信息面板与
/// 加载速度）这些 mpv 属性，只能经 NativePlayer.getProperty /
/// setProperty 走 libmpv 的 property 接口。
///
/// 风险隔离原则：全工程只有本文件引用 NativePlayer。属性名写错、
/// 当前 mpv 构建不支持该属性、platform 不是 NativePlayer（理论上
/// iOS 恒为 NativePlayer）时，一律 try/catch 吞掉并返回 null/false，
/// 调用方据此诚实降级（不显示该行/提示不支持），绝不让属性访问
/// 异常打断播放主链路。
class MpvProps {
  MpvProps._();

  /// 读一个 mpv 属性；取不到/不支持/异常返回 null。
  /// mpv 对未知属性抛错，对已知但当前无值的属性可能返回空串，
  /// 空串同样按取不到处理。
  static Future<String?> get(Player player, String name) async {
    try {
      final platform = player.platform;
      if (platform is! NativePlayer) return null;
      final value = await platform.getProperty(name);
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    } catch (e) {
      AppLogger.instance.info('[stage=mpv-prop-get-failed] $name: $e',
          screen: '播放', operation: 'mpv-props');
      return null;
    }
  }

  /// 写一个 mpv 属性；成功返回 true，失败（不支持/异常）返回 false，
  /// 调用方据此提示用户，而不是假装已生效。
  static Future<bool> set(Player player, String name, String value) async {
    try {
      final platform = player.platform;
      if (platform is! NativePlayer) return false;
      await platform.setProperty(name, value);
      return true;
    } catch (e) {
      AppLogger.instance.warn('[stage=mpv-prop-set-failed] $name=$value: $e',
          screen: '播放', operation: 'mpv-props');
      return false;
    }
  }

  /// 批量读属性（信息面板用）：只保留取到的项，取不到的不进 map，
  /// UI 只渲染 map 里真实存在的行，绝不编造编码/码率。
  static Future<Map<String, String>> getAll(
      Player player, List<String> names) async {
    final result = <String, String>{};
    for (final name in names) {
      final value = await get(player, name);
      if (value != null) result[name] = value;
    }
    return result;
  }
}
