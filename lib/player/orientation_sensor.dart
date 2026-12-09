import 'dart:async';

import 'package:flutter/services.dart';

/// R44：重力方向传感器（播放页重力旋转）的 Dart 侧通道 + 分类器。
///
/// 原生侧 CatOrientationPlugin（CoreMotion deviceMotion.gravity，10Hz）：
/// - MethodChannel `com.catflix.catflix/orientation`：start/stop/isAvailable；
/// - EventChannel `com.catflix.catflix/orientationEvents`：{x, y, z}（单位 g）。
///
/// 分类规则（R46 修正横屏左右，推演见下）：
/// - gy < -0.78          -> portraitUp（竖屏正握）
/// - gx >  0.78          -> landscapeLeft
/// - gx < -0.78          -> landscapeRight
/// - 倒置（gy > 0.78）/ 平放（|gz| 主导）/ 死区（各轴都未过阈值）
///   -> 无候选（null），保持当前方向不动；永不下发 portraitDown。
///
/// 为什么横屏左右与直觉相反（R44 写反、真机实测「朝下他就
/// 朝上」后修正）：分类器输出不是「设备姿态名」，而是喂给
/// SystemChrome.setPreferredOrientations 的「要下发的界面
/// 方向」。iOS 上界面方向与设备方向互逆命名（同名直映射到
/// UIInterfaceOrientationMask）：UIInterfaceOrientation
/// LandscapeLeft = 前置摄像头在右/Home 在左，LandscapeRight
/// = 摄像头在左/Home 在右。CoreMotion 设备坐标 x 向右（竖屏
/// 右边缘）、y 向上（摄像头端），gravity 向下：
/// - 竖屏正握：gravity 朝下边缘，gy≈-1 -> portraitUp；
/// - 设备顺时针转 90°（摄像头在右、Home 在左）：gravity 朝
///   右边缘，gx≈+1；内容要正对观看者，界面方向正是
///   LandscapeLeft（摄像头在右）-> 下发 landscapeLeft；
/// - 设备逆时针转 90°（摄像头在左、Home 在右）：gravity 朝
///   左边缘，gx≈-1；界面方向 LandscapeRight -> 下发
///   landscapeRight；
/// - 倒置：gy≈+1 -> 无候选（永不 portraitDown，保持不动）。
/// R44 写成 gx<0->landscapeLeft、gx>0->landscapeRight，
/// 与上面推演正好互逆（Flutter 枚举文档同样定义
/// landscapeLeft 为自 portraitUp 顺时针 90°，即摄像头在
/// 右），横屏画面上下颠倒、真机实测「朝下他就朝上」；R46
/// 交换左右，竖屏与倒置行为不变。勿再按 UIDeviceOrientation
/// 的同名值（LandscapeLeft = 摄像头在左）改回——下发的是
/// 界面方向，不是设备姿态名。
///
/// 迟滞：已确认方向的保持阈值降到 0.68（手持微晃不丢方向），
/// 新方向仍须过 0.78 且与次强轴拉开 0.10 的轴差（对角握持
/// 落在死区，不来回横跳）。连续样本确认与下发节流在播放页
/// 状态机里做，本类只做单帧分类。

/// 一帧重力向量（单位 g）。
class GravitySample {
  const GravitySample(this.x, this.y, this.z);

  final double x;
  final double y;
  final double z;

  static GravitySample? fromEvent(dynamic event) {
    if (event is! Map) return null;
    final x = event['x'];
    final y = event['y'];
    final z = event['z'];
    if (x is! num || y is! num || z is! num) return null;
    return GravitySample(x.toDouble(), y.toDouble(), z.toDouble());
  }
}

/// 单帧分类器（带迟滞状态）。[reset] 后回到无确认方向状态，
/// 下一帧按全新判定（锁屏解锁、重开重力时用，要求重新确认）。
class OrientationClassifier {
  /// 新方向进入阈值。
  static const double enterThreshold = 0.78;

  /// 已确认方向的保持阈值（迟滞下限）。
  static const double keepThreshold = 0.68;

  /// 新方向与次强轴的最小轴差（对角死区）。
  static const double axisMargin = 0.10;

  DeviceOrientation? _current;

  /// 最近一次分类确认的方向（无候选帧不清除，仅供迟滞判定）。
  DeviceOrientation? get current => _current;

  void reset() => _current = null;

  /// 分类一帧；无候选（倒置/平放/死区）返回 null。
  DeviceOrientation? classify(GravitySample sample) {
    // 三个候选方向各自的「贴合度」：重力分量越接近 1 越贴合。
    // 横屏左右按「下发的界面方向」取分（R46，推演见文件头）：
    // gx≈+1（摄像头在右）-> landscapeLeft，
    // gx≈-1（摄像头在左）-> landscapeRight。
    final scores = <(DeviceOrientation, double)>[
      (DeviceOrientation.portraitUp, -sample.y),
      (DeviceOrientation.landscapeLeft, sample.x),
      (DeviceOrientation.landscapeRight, -sample.x),
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    final (best, bestScore) = scores.first;
    final secondScore = scores[1].$2;

    final isCurrent = best == _current;
    final threshold = isCurrent ? keepThreshold : enterThreshold;
    if (bestScore < threshold) {
      // 连保持阈值都守不住：确认方向失效，回到无候选。
      if (isCurrent) _current = null;
      return null;
    }
    // 轴差迟滞：新方向须明显压过次强轴才算数；已确认方向
    // 保持时不查轴差（微晃时次强轴短暂接近不丢方向）。
    if (!isCurrent && bestScore - secondScore < axisMargin) {
      return null;
    }
    _current = best;
    return best;
  }
}

/// 原生传感器通道封装。所有方法吞掉 MissingPlugin/Platform 异常：
/// 传感器不可用（模拟器/老设备/插件未注册）统一按「不可用」降级，
/// 由播放页改用系统自动旋转，绝不抛错打断播放。
class OrientationSensor {
  const OrientationSensor();

  static const MethodChannel _method =
      MethodChannel('com.catflix.catflix/orientation');
  static const EventChannel _events =
      EventChannel('com.catflix.catflix/orientationEvents');

  /// 传感器硬件是否可用。
  Future<bool> isAvailable() async {
    try {
      return await _method.invokeMethod<bool>('isAvailable') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 开始推送（幂等）；返回传感器是否可用。
  Future<bool> start() async {
    try {
      return await _method.invokeMethod<bool>('start') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 停止推送（幂等）。取消 [samples] 订阅时原生侧也会停，
  /// 这里再显式 stop 一次是双保险（start 后未订阅等边界）。
  Future<void> stop() async {
    try {
      await _method.invokeMethod<bool>('stop');
    } catch (_) {}
  }

  /// 重力帧流（10Hz）。格式异常的帧直接丢弃。
  Stream<GravitySample> get samples => _events
      .receiveBroadcastStream()
      .map(GravitySample.fromEvent)
      .where((sample) => sample != null)
      .cast<GravitySample>();
}
