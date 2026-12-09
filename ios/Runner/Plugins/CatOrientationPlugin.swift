import Foundation
import Flutter
import CoreMotion

/// R44：重力方向传感器插件（播放页重力旋转）。
///
/// MethodChannel `com.catflix.catflix/orientation`：
///   start       -> Bool（传感器是否可用；可用则开始 10Hz 推送，幂等）
///   stop        -> Bool（停止推送，幂等）
///   isAvailable -> Bool（CMMotionManager.isDeviceMotionAvailable）
/// EventChannel `com.catflix.catflix/orientationEvents`：
///   每帧发送 ["x": Double, "y": Double, "z": Double]（deviceMotion.gravity，
///   单位 g；设备坐标 x 向右边缘、y 向摄像头端、z 出屏，gravity 向下：
///   竖屏正握 y≈-1，倒置 y≈+1，摄像头在右的横屏 x≈+1，摄像头在左的
///   横屏 x≈-1，平放 z≈∓1。Dart 侧分类器据此下发界面方向——注意 iOS
///   界面方向与设备姿态互逆命名，映射推演见 orientation_sensor.dart）。
///
/// 设计要点：
/// - 10Hz 足够方向判定（Dart 侧还要连续 3 样本确认），不费电；
/// - 回调队列用主队列，sink 在主线程调用，满足 FlutterEventSink 线程要求；
/// - onCancel（Dart 取消订阅）即停传感器，不依赖 Dart 再调 stop；
/// - start/stop 幂等：重复 start 不重复注册更新，重复 stop 无副作用；
/// - 不申请任何权限：CoreMotion deviceMotion 无需 Info.plist 用途说明。
final class CatOrientationPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
    private let motionManager = CMMotionManager()
    private var eventSink: FlutterEventSink?
    private var running = false

    static func register(with registrar: FlutterPluginRegistrar) {
        let instance = CatOrientationPlugin()
        let methodChannel = FlutterMethodChannel(
            name: "com.catflix.catflix/orientation",
            binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: methodChannel)
        let eventChannel = FlutterEventChannel(
            name: "com.catflix.catflix/orientationEvents",
            binaryMessenger: registrar.messenger())
        eventChannel.setStreamHandler(instance)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "start":
            result(startMotion())
        case "stop":
            stopMotion()
            result(true)
        case "isAvailable":
            result(motionManager.isDeviceMotionAvailable)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - FlutterStreamHandler

    func onListen(withArguments arguments: Any?,
                  eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        // Dart 侧顺序是先订阅后 start；若 start 先到（running 已 true），
        // 这里补上 sink 后后续帧即可送达，无需重启传感器。
        return nil
    }

    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        stopMotion()
        return nil
    }

    // MARK: - CoreMotion

    /// 开始推送；返回传感器是否可用。已在运行则直接返回 true（幂等）。
    private func startMotion() -> Bool {
        guard motionManager.isDeviceMotionAvailable else { return false }
        if running { return true }
        running = true
        motionManager.deviceMotionUpdateInterval = 0.1 // 10Hz
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let strongSelf = self, let gravity = motion?.gravity else { return }
            strongSelf.eventSink?([
                "x": gravity.x,
                "y": gravity.y,
                "z": gravity.z,
            ])
        }
        return true
    }

    /// 停止推送（幂等）。
    private func stopMotion() {
        if running {
            motionManager.stopDeviceMotionUpdates()
            running = false
        }
    }
}
