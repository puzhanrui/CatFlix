import Foundation
import UIKit
import AVFoundation
import MediaPlayer
import Flutter

/// R73 续轮：播放页系统级控制插件。
///
/// MethodChannel `com.catflix.catflix/playerControls`：
///   getBrightness        -> Double（UIScreen.main.brightness 0..1）
///   setBrightness{value} -> Bool
///   getVolume            -> Double（AVAudioSession.outputVolume 0..1）
///   setVolume{value}     -> Bool（MPVolumeView 滑杆，公开 API）
///   setBackgroundPlayback{enabled} -> Bool
///     开时把 AVAudioSession 设为 .playback/.moviePlayback 并
///     激活，配合 Info.plist UIBackgroundModes audio，切后台/
///     锁屏继续出声；关时不动作（切后台暂停由 Dart 侧
///     player_session 生命周期监听做，改 category 可能打断
///     正在播放的声音）。
///
/// 边界：MPVolumeView 滑杆是系统音量的公开调节路径；个别
/// iOS 版本设置时可能伴随系统音量 HUD，真机核对。全部方法
/// 失败返回 false/nil 不崩溃，Dart 侧如实降级。
final class CatPlayerControlsPlugin: NSObject, FlutterPlugin {
    /// 常驻 MPVolumeView（滑杆须在视图层级内才可靠生效）：
    /// 挂在 keyWindow 屏幕外，近乎不可见，不挡点按。
    private var volumeView: MPVolumeView?

    static func register(with registrar: FlutterPluginRegistrar) {
        let instance = CatPlayerControlsPlugin()
        let channel = FlutterMethodChannel(
            name: "com.catflix.catflix/playerControls",
            binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]
        // UIKit/AVAudioSession 操作切主队列兜底（MethodChannel
        // 回调默认主线程）。
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                result(false)
                return
            }
            switch call.method {
            case "getBrightness":
                result(Double(UIScreen.main.brightness))
            case "setBrightness":
                let value = (args["value"] as? NSNumber)?.doubleValue ?? -1
                guard value >= 0 else {
                    result(false)
                    return
                }
                UIScreen.main.brightness = CGFloat(min(max(value, 0), 1))
                result(true)
            case "getVolume":
                result(Double(AVAudioSession.sharedInstance().outputVolume))
            case "setVolume":
                let value = (args["value"] as? NSNumber)?.doubleValue ?? -1
                guard value >= 0 else {
                    result(false)
                    return
                }
                result(self.setSystemVolume(Float(min(max(value, 0), 1))))
            case "setBackgroundPlayback":
                let enabled = (args["enabled"] as? NSNumber)?.boolValue ?? false
                result(self.setBackgroundPlayback(enabled))
            default:
                result(FlutterMethodNotImplemented)
            }
        }
    }

    private func setSystemVolume(_ value: Float) -> Bool {
        if volumeView == nil {
            let view = MPVolumeView(frame: CGRect(x: -100, y: -100,
                                                  width: 1, height: 1))
            view.alpha = 0.01
            view.isUserInteractionEnabled = false
            keyWindow()?.addSubview(view)
            volumeView = view
        }
        guard let view = volumeView else { return false }
        for subview in view.subviews {
            if let slider = subview as? UISlider {
                slider.setValue(value, animated: false)
                return true
            }
        }
        return false
    }

    private func setBackgroundPlayback(_ enabled: Bool) -> Bool {
        guard enabled else { return true }
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playback {
                try session.setCategory(.playback, mode: .moviePlayback)
            }
            try session.setActive(true)
            return true
        } catch {
            return false
        }
    }

    private func keyWindow() -> UIWindow? {
        // iOS 15 部署目标：connectedScenes 路径可用，旧
        // keyWindow 属性已废弃不用。
        for scene in UIApplication.shared.connectedScenes {
            if let windowScene = scene as? UIWindowScene {
                for window in windowScene.windows where window.isKeyWindow {
                    return window
                }
            }
        }
        return nil
    }
}
