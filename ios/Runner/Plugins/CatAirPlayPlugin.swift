import Foundation
import UIKit
import AVKit
import AVFoundation
import Flutter

/// R46：AirPlay 投屏路由选择器插件。
///
/// MethodChannel `com.catflix.catflix/airplay`：
///   showRoutePicker -> Bool（是否成功触发系统路由选择器；
///   true 只表示选择器已弹出，不表示用户已选定设备）
///
/// 实现方式与边界：
/// - 系统没有公开的「程序化 present 路由选择器」API，公开控件
///   只有 AVRoutePickerView（AVKit，iOS 11+）：它本身是一个按钮，
///   用户点按后系统弹出附近 AirPlay 设备列表。本插件把一个
///   AVRoutePickerView 临时挂到 keyWindow 上（alpha 0.01，近乎
///   不可见），找到其内部的 UIButton 子视图并 sendActions
///   (.touchUpInside) 模拟点按，弹出后（delegate 回调或兜底
///   定时）移除该临时视图。
/// - 这只用了公开 API（AVRoutePickerView / UIButton.sendActions），
///   没有私有 selector / 私有类；风险点在于依赖 AVRoutePickerView
///   内部子视图里存在一个 UIButton 这一未公开的层级结构——若未来
///   iOS 改了内部实现，找不到按钮时本插件返回 false，Dart 侧
///   toast 如实提示，不会崩溃或假装成功。App Store 审核上同类
///   做法（临时挂载 + 模拟点按）在播放器类 App 中较常见，但它
///   不是 Apple 文档推荐的用法，审核口径无法保证；本 App 经
///   TrollStore 分发，该风险实际影响低，仍在此写明。
/// - prioritizesVideoDevices（iOS 13+）设 true：视频设备
///   （Apple TV 等）排在列表前面。
/// - 内核关系：AVPlayer（video_player）走 AVFoundation，选定
///   AirPlay 路由后系统做 external playback（画面+声音投到
///   接收端）；MPV（media_kit）画面走纹理渲染，AirPlay 只能
///   路由音频（或整屏镜像），画面投不过去——Dart 侧播放页在
///   MPV 内核时先提示并提供一键切 AVPlayer 再投，本插件只
///   负责弹选择器，不感知内核。
/// - 另一个如实边界：AVPlayer 当前播的是 Swift 本地代理
///   （127.0.0.1）改写的 HLS 时，接收端设备若需要自己拉流，
///   127.0.0.1 对它不可达，external playback 可能失败或回落
///   镜像；直连的 HLS 地址则可正常投。是否发生取决于流与
///   接收端，需真机验证（见 R46 回报）。同理，直连地址若靠
///   httpHeaders（Referer/UA/Cookie）才放行，接收端自己拉流
///   时不带这些头，可能被源站拒绝——本插件无从补头。
/// - 音频会话：现有代码没有显式设置 AVAudioSession（Info.plist
///   也没有 UIBackgroundModes audio），靠 media_kit/video_player
///   内部设置。弹选择器前若当前 category 不是 .playback，
///   这里补设 .playback/.moviePlayback（AirPlay 视频路由的
///   推荐配置，顺带不受静音开关影响）；已是 .playback 时不
///   动，避免打断正在播放的 MPV/AVPlayer。不 setActive，
///   不申请后台模式——锁屏/切后台继续投屏不在本轮范围。
final class CatAirPlayPlugin: NSObject, FlutterPlugin, AVRoutePickerViewDelegate {
    /// 当前临时挂载的选择器视图（弹出期间保留，结束后移除）。
    private var pickerView: AVRoutePickerView?
    /// 系统是否已开始呈现路由列表（delegate 回调置 true）；
    /// 兜底清理靠它区分「选择器开着」与「根本没弹出来」。
    private var pickerPresented = false

    static func register(with registrar: FlutterPluginRegistrar) {
        let instance = CatAirPlayPlugin()
        let channel = FlutterMethodChannel(
            name: "com.catflix.catflix/airplay",
            binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "showRoutePicker":
            // UIKit 操作必须在主线程；MethodChannel 回调默认主线程，
            // 这里仍显式切主队列兜底。
            DispatchQueue.main.async { [weak self] in
                result(self?.showRoutePicker() ?? false)
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - AVRoutePickerViewDelegate

    func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        pickerPresented = true
    }

    func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        removePickerView(routePickerView)
    }

    // MARK: - Route picker

    /// 挂载临时 AVRoutePickerView 并模拟点按其内部按钮。
    /// 返回是否找到按钮并触发；无 keyWindow / 无内部按钮返回 false。
    private func showRoutePicker() -> Bool {
        guard let window = keyWindow() else { return false }

        // 音频会话补设（见类注释）：仅在不是 .playback 时设置。
        let session = AVAudioSession.sharedInstance()
        if session.category != .playback {
            try? session.setCategory(.playback, mode: .moviePlayback)
        }

        // 清掉上一次可能残留的临时视图（delegate 未回调等边界）。
        if let old = pickerView {
            removePickerView(old)
        }

        let picker = AVRoutePickerView(
            frame: CGRect(x: window.bounds.midX - 22,
                          y: window.bounds.midY - 22,
                          width: 44, height: 44))
        picker.prioritizesVideoDevices = true
        picker.delegate = self
        // 近乎不可见但仍在层级内可触发；alpha 0 / isHidden 时
        // 系统可能不响应模拟点按，故用 0.01。
        picker.alpha = 0.01
        window.addSubview(picker)
        picker.layoutIfNeeded()
        pickerView = picker
        pickerPresented = false

        guard let button = findButton(in: picker) else {
            removePickerView(picker)
            return false
        }
        button.sendActions(for: .touchUpInside)

        // 兜底清理：选择器正常弹出时由 delegate 在关闭时移除；
        // 若 2 秒内系统都没开始呈现（如无可用设备直接不弹），
        // 移除临时视图，避免它留在 window 中央挡住点按。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let strongSelf = self, !strongSelf.pickerPresented else { return }
            strongSelf.removePickerView(picker)
        }
        return true
    }

    private func removePickerView(_ picker: AVRoutePickerView) {
        picker.removeFromSuperview()
        if pickerView === picker {
            pickerView = nil
            pickerPresented = false
        }
    }

    /// 递归找 AVRoutePickerView 内部的 UIButton（其点按动作
    /// 负责弹出系统路由列表）。找不到返回 nil，调用方降级 false。
    private func findButton(in view: UIView) -> UIButton? {
        if let button = view as? UIButton {
            return button
        }
        for subview in view.subviews {
            if let button = findButton(in: subview) {
                return button
            }
        }
        return nil
    }

    /// 当前 keyWindow（iOS 13+ connectedScenes 路径，部署目标
    /// 15.0 可用）；无 keyWindow 时退回第一个 scene 的首个窗口。
    private func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            if let window = scene.windows.first(where: { $0.isKeyWindow }) {
                return window
            }
        }
        return scenes.first?.windows.first
    }
}
