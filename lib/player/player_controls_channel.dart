import 'package:flutter/services.dart';

/// R73 续轮：播放页系统级控制通道（原生 CatPlayerControlsPlugin）。
///
/// 承载 Dart 层没有的系统能力：
/// - 屏幕亮度读写（UIScreen.main.brightness）：播放手势位置 /
///   播放亮度设置；
/// - 系统音量读写（AVAudioSession.outputVolume + MPVolumeView
///   滑杆）：播放手势位置；
/// - 后台播放音频会话（AVAudioSession .playback）：后台播放
///   开关开时切后台/锁屏继续出声（Info.plist 已声明
///   UIBackgroundModes audio）。
///
/// 全部方法失败降级为 null/false 不抛错：原生未注册（旧包）/
/// 通道异常时手势与设置如实无动作，播放主链不受影响。
class PlayerControlsChannel {
  PlayerControlsChannel._();

  static const MethodChannel _channel =
      MethodChannel('com.catflix.catflix/playerControls');

  /// 当前屏幕亮度 0..1；取不到返回 null。
  static Future<double?> getBrightness() async {
    try {
      return await _channel.invokeMethod<double>('getBrightness');
    } catch (_) {
      return null;
    }
  }

  /// 设置屏幕亮度（0..1 钳制）；成功返回 true。
  static Future<bool> setBrightness(double value) async {
    try {
      return await _channel.invokeMethod<bool>(
            'setBrightness',
            <String, dynamic>{'value': value.clamp(0.0, 1.0).toDouble()},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 当前系统输出音量 0..1；取不到返回 null。
  static Future<double?> getVolume() async {
    try {
      return await _channel.invokeMethod<double>('getVolume');
    } catch (_) {
      return null;
    }
  }

  /// 设置系统输出音量（0..1 钳制，经 MPVolumeView 滑杆）；
  /// 成功返回 true。个别 iOS 版本可能伴随系统音量 HUD，
  /// 真机清单里核对。
  static Future<bool> setVolume(double value) async {
    try {
      return await _channel.invokeMethod<bool>(
            'setVolume',
            <String, dynamic>{'value': value.clamp(0.0, 1.0).toDouble()},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 后台播放音频会话：开时设 .playback 并激活。关时原生
  /// 不动作（切后台暂停由 player_session 生命周期监听做，
  /// 改 category 反而可能打断正在播放的声音）。
  static Future<bool> setBackgroundPlayback(bool enabled) async {
    try {
      return await _channel.invokeMethod<bool>(
            'setBackgroundPlayback',
            <String, dynamic>{'enabled': enabled},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }
}
