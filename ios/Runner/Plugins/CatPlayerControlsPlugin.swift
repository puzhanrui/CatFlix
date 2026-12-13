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
/// R86 音乐后台续播（第二条通道
/// `com.catflix.catflix/musicKeepAlive`）：网页音乐播放中
/// Dart 调 start——静音音频循环（全零采样 WAV 内存生成，
/// 无声）+ AVAudioSession .playback 激活，配合
/// UIBackgroundModes audio 撑住 App 与 WKWebView 内容
/// 进程，后台/锁屏歌曲播完页面 JS 还在、自动下一首；
/// stopSilent 停静音（暂停时），stop 全停并清锁屏信息
/// （关闭时）。updateNowPlaying{title,artist,artworkUrl,
/// playing} 写 MPNowPlayingInfoCenter 锁屏信息（真实
/// 曲目来自 Dart 探针，不编造）；MPRemoteCommandCenter
/// 播放/暂停/切换/下一首经通道回 Dart 转发页面。
/// 诚实边界：静音保活费电，极端内存压力系统仍可杀。
///
/// 边界：MPVolumeView 滑杆是系统音量的公开调节路径；个别
/// iOS 版本设置时可能伴随系统音量 HUD，真机核对。全部方法
/// 失败返回 false/nil 不崩溃，Dart 侧如实降级。
final class CatPlayerControlsPlugin: NSObject, FlutterPlugin {
    /// 常驻 MPVolumeView（滑杆须在视图层级内才可靠生效）：
    /// 挂在 keyWindow 屏幕外，近乎不可见，不挡点按。
    private var volumeView: MPVolumeView?

    // R86 音乐保活状态
    private var musicChannel: FlutterMethodChannel?
    private var silentPlayer: AVAudioPlayer?
    private var silentWanted = false
    private var remoteCommandsReady = false
    private var artworkCacheUrl = ""
    private var artworkCacheImage: UIImage?

    static func register(with registrar: FlutterPluginRegistrar) {
        let instance = CatPlayerControlsPlugin()
        let channel = FlutterMethodChannel(
            name: "com.catflix.catflix/playerControls",
            binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: channel)
        // R86：音乐保活第二条通道，同一实例处理。
        let musicChannel = FlutterMethodChannel(
            name: "com.catflix.catflix/musicKeepAlive",
            binaryMessenger: registrar.messenger())
        instance.musicChannel = musicChannel
        registrar.addMethodCallDelegate(instance, channel: musicChannel)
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
            case "start":
                result(self.startMusicKeepAlive())
            case "stopSilent":
                self.stopSilent()
                result(true)
            case "stop":
                self.stopMusicKeepAlive()
                result(true)
            case "updateNowPlaying":
                self.updateNowPlaying(args)
                result(true)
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

    // MARK: - R86 音乐后台续播

    private func startMusicKeepAlive() -> Bool {
        silentWanted = true
        setupRemoteCommands()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            return false
        }
        if silentPlayer == nil {
            silentPlayer = makeSilentPlayer()
        }
        guard let player = silentPlayer else { return false }
        player.numberOfLoops = -1
        if !player.isPlaying {
            player.play()
        }
        return player.isPlaying
    }

    private func stopSilent() {
        silentWanted = false
        silentPlayer?.stop()
    }

    private func stopMusicKeepAlive() {
        stopSilent()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        artworkCacheUrl = ""
        artworkCacheImage = nil
    }

    /// 全零采样 1 秒 WAV（8kHz/16bit/单声道）内存生成，
    /// 循环播放无声，只为撑住后台音频会话与进程。
    private func makeSilentPlayer() -> AVAudioPlayer? {
        let sampleRate = 8000
        let frames = sampleRate
        let dataBytes = frames * 2
        var data = Data()
        func appendString(_ value: String) {
            data.append(value.data(using: .ascii) ?? Data())
        }
        func appendUInt32(_ value: UInt32) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 4))
        }
        func appendUInt16(_ value: UInt16) {
            var v = value.littleEndian
            data.append(Data(bytes: &v, count: 2))
        }
        appendString("RIFF")
        appendUInt32(UInt32(36 + dataBytes))
        appendString("WAVE")
        appendString("fmt ")
        appendUInt32(16)
        appendUInt16(1)
        appendUInt16(1)
        appendUInt32(UInt32(sampleRate))
        appendUInt32(UInt32(sampleRate * 2))
        appendUInt16(2)
        appendUInt16(16)
        appendString("data")
        appendUInt32(UInt32(dataBytes))
        data.append(Data(count: dataBytes))
        do {
            let player = try AVAudioPlayer(data: data)
            player.volume = 1
            player.prepareToPlay()
            return player
        } catch {
            return nil
        }
    }

    private func updateNowPlaying(_ args: [String: Any]) {
        setupRemoteCommands()
        let title = args["title"] as? String ?? ""
        let artist = args["artist"] as? String ?? ""
        let artworkUrl = args["artworkUrl"] as? String ?? ""
        let playing = (args["playing"] as? NSNumber)?.boolValue ?? false
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
        ]
        if artworkUrl == artworkCacheUrl, let image = artworkCacheImage {
            info[MPMediaItemPropertyArtwork] =
                MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        // 封面异步拉取，回来且仍是当前曲目才补上；失败就
        // 无封面，不编造。只拉 https/http 探针给的地址。
        if !artworkUrl.isEmpty, artworkUrl != artworkCacheUrl,
           let url = URL(string: artworkUrl),
           url.scheme == "https" || url.scheme == "http" {
            artworkCacheUrl = artworkUrl
            URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
                guard let self = self, let data = data,
                      let image = UIImage(data: data) else { return }
                DispatchQueue.main.async {
                    guard self.artworkCacheUrl == artworkUrl else { return }
                    self.artworkCacheImage = image
                    var current =
                        MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                    current[MPMediaItemPropertyArtwork] =
                        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = current
                }
            }.resume()
        }
    }

    private func setupRemoteCommands() {
        guard !remoteCommandsReady else { return }
        remoteCommandsReady = true
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.nextTrackCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            self?.sendRemote("play")
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.sendRemote("pause")
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.sendRemote("toggle")
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.sendRemote("next")
            return .success
        }
        // 音频中断（来电等）结束且系统建议恢复、且仍想保活
        // 时，重新激活会话并续上静音循环。
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] note in
            guard let self = self, self.silentWanted,
                  let info = note.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey]
                      as? UInt,
                  AVAudioSession.InterruptionType(rawValue: typeValue)
                      == .ended,
                  let optionsValue =
                      info[AVAudioSessionInterruptionOptionKey] as? UInt,
                  AVAudioSession.InterruptionOptions(
                      rawValue: optionsValue).contains(.shouldResume)
            else { return }
            _ = self.startMusicKeepAlive()
        }
    }

    private func sendRemote(_ action: String) {
        musicChannel?.invokeMethod(
            "remoteCommand", arguments: ["action": action])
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
