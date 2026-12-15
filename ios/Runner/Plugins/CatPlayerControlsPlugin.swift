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
    /// R88：音频会话只激活一次。旧版每次 Dart 同步（切歌/
    /// 元数据变化都触发）都无条件 setCategory+setActive，
    /// 切歌瞬间重设会话会打断 WKWebView 正在播的网页音频
    /// （真机：切歌播 1-2 秒自停）。激活后同步只保证静音
    /// 循环在跑，不再碰会话；中断结束才清标记重激活。
    private var sessionActivated = false
    /// R88：暂停后延迟停静音的计时（切音质/切歌瞬间
    /// playing 会短暂翻 false，立即停再启同样打断网页
    /// 音频；延迟 30 秒，期间恢复播放则取消）。
    private var silentStopWork: DispatchWorkItem?
    private var remoteCommandsReady = false
    /// R92：进后台启动窗口的后台任务桥接（beginBackgroundTask
    /// 给静音保活/会话激活争取系统时间，避免刚切后台进程
    /// 就被挂起、静音没起来网页音频先停）。静音确认在播
    /// 后延迟结束，靠 UIBackgroundModes audio 持续。
    private var bgTaskId: UIBackgroundTaskIdentifier = .invalid
    private var bgTaskEndWork: DispatchWorkItem?
    /// R92：原生侧后台检查定时（Dart Timer 进后台可能被
    /// 系统节流/挂起，bg-resume 不执行；原生 DispatchWorkItem
    /// 在音频后台模式下仍可触发，经通道叫 Dart 探针恢复）。
    private var bgCheckWorks: [DispatchWorkItem] = []
    private var artworkCacheUrl = ""
    private var artworkCacheImage: UIImage?
    // R108：NowPlaying 防消失缓存（切歌 metadata 变空时
    // 沿用上一首非空标题/艺人，不清空锁屏信息）。
    private var lastNowPlayingTitle = ""
    private var lastNowPlayingArtist = ""
    // R109：原生 AVPlayer 接管音乐播放。网页只负责选歌/
    // 解析 URL，探针把 audio src 交原生播放，网页元素
    // pause+muted 防双声；播完/失败/进度经通道回 Dart，
    // Dart 触发页面下一首或回退网页播放。URL 只在内存，
    // 日志（Dart 侧）只记 host。
    private var nativePlayer: AVPlayer?
    private var nativeItem: AVPlayerItem?
    private var nativeTimeObserver: Any?
    private var nativeStatusObservation: NSKeyValueObservation?
    private var nativeActive = false
    private var nativeTitle = ""
    private var nativeArtist = ""
    private var nativeArtworkUrl = ""
    // R111：页面标题（NowPlaying metadata 为空兜底）、
    // 原生播放意图（缓冲期 rate 仍为 0 时发布 rate=1，
    // 控制中心/锁屏第一次下拉就有播放界面）、发布
    // 日志去重键（tick 每秒发布只在状态变化时记）。
    private var nativePageTitle = ""
    // R112：原生独占会话标记。mixWithOthers 表示不做主
    // 音频，系统不把本 App 当 Now Playing 应用显示
    // （R111 真机：信息发了锁屏/控制中心无界面）。
    private var nativeSessionExclusive = false
    private var nativeIntendedPlaying = false
    private var lastNowPlayingPublishKey = ""
    private var nativeStartPosition: Double = 0
    private var nativeStallWork: DispatchWorkItem?
    private var nativeEndedObserver: NSObjectProtocol?
    private var nativeFailedObserver: NSObjectProtocol?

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
                result(self.startMusicKeepAliveState())
            case "keepAliveState":
                result(self.keepAliveState())
            case "scheduleBgChecks":
                self.scheduleBgChecks()
                result(true)
            case "stopSilent":
                self.stopSilent()
                result(true)
            case "foregroundRelease":
                self.foregroundRelease()
                result(true)
            case "stop":
                self.stopMusicKeepAlive()
                result(true)
            case "updateNowPlaying":
                self.updateNowPlaying(args)
                result(true)
            case "nativePlay":
                result(self.nativePlay(args))
            case "nativePause":
                self.nativeIntendedPlaying = false
                self.nativePlayer?.pause()
                self.updateNativeNowPlaying(reason: "pause")
                self.sendNativeEvent("paused", reason: "dart")
                result(true)
            case "nativeResume":
                self.activateSessionForNative()
                self.nativeIntendedPlaying = true
                self.nativePlayer?.play()
                self.updateNativeNowPlaying(
                    reason: "resume", forcePlaying: true)
                self.sendNativeEvent("playing", reason: "dart")
                result(true)
            case "publishNowPlaying":
                // R111：Dart 切后台/inactive 补发。真实曲目
                // 字段非空才覆盖，页面标题只作兜底。
                if let t = args["title"] as? String, !t.isEmpty {
                    self.nativeTitle = t
                }
                if let a = args["artist"] as? String, !a.isEmpty {
                    self.nativeArtist = a
                }
                if let art = args["artworkUrl"] as? String,
                   !art.isEmpty {
                    self.nativeArtworkUrl = art
                }
                if let pt = args["pageTitle"] as? String,
                   !pt.isEmpty {
                    self.nativePageTitle = pt
                }
                if self.nativeActive {
                    self.activateSessionForNative()
                }
                self.updateNativeNowPlaying(
                    reason: args["reason"] as? String ?? "publish")
                result(true)
            case "nativeSeek":
                let pos = (args["position"] as? NSNumber)?.doubleValue ?? 0
                self.nativePlayer?.seek(
                    to: CMTime(seconds: max(pos, 0),
                               preferredTimescale: 600))
                result(true)
            case "nativeStop":
                self.nativeStop()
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

    /// R92：start 回传状态字典，Dart 记 bg-keepalive-state
    /// 日志，真机能区分会话没激活/静音没播/都正常。
    private func keepAliveState() -> [String: Any] {
        [
            "sessionActive": sessionActivated,
            "silentPlaying": silentPlayer?.isPlaying ?? false,
            "silentWanted": silentWanted,
        ]
    }

    private func startMusicKeepAliveState() -> [String: Any] {
        _ = startMusicKeepAlive()
        return keepAliveState()
    }

    private func startMusicKeepAlive() -> Bool {
        silentWanted = true
        beginBgBridge()
        silentStopWork?.cancel()
        silentStopWork = nil
        setupRemoteCommands()
        // R88：会话只在首次（或中断后）激活；之后切歌/
        // 元数据同步绝不重复 setCategory/setActive，避免
        // 打断 WKWebView 网页音频（自停主嫌疑）。
        // R91：加 .mixWithOthers——静音保活与网页音频
        // 混音共存，进后台启动静音那一刻不打断网页
        // 正在播的声音（R90 前台零介入后启动点移到
        // 进后台瞬间，真机表现为切后台就暂停）。
        // 视频后台播放的 setBackgroundPlayback 不改，
        // 避免其它 App 声音与视频重叠。
        // R112：原生接管期间不重启静音保活、不把独占
        // 会话降回 mixWithOthers；原生本身保活，两个
        // 播放器竞争会让系统不认 Now Playing 应用。
        if nativeActive {
            silentPlayer?.stop()
            return true
        }
        if !sessionActivated {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .default,
                                        options: [.mixWithOthers])
                try session.setActive(true)
                sessionActivated = true
            } catch {
                return false
            }
        }
        if silentPlayer == nil {
            silentPlayer = makeSilentPlayer()
        }
        guard let player = silentPlayer else { return false }
        player.numberOfLoops = -1
        if !player.isPlaying {
            player.play()
        }
        if player.isPlaying {
            scheduleBgBridgeEnd()
        }
        return player.isPlaying
    }

    /// R92：后台任务桥接。beginBackgroundTask 只争取有限
    /// 窗口（约 30 秒量级），用途是切后台瞬间把会话激活+
    /// 静音循环真正跑起来；持续保活仍靠 audio 后台模式+
    /// 静音循环本身。过期回调必须 end，否则系统杀进程。
    private func beginBgBridge() {
        guard bgTaskId == .invalid else { return }
        bgTaskId = UIApplication.shared.beginBackgroundTask(
            withName: "catflix-music-keepalive") { [weak self] in
            self?.endBgBridge()
        }
    }

    private func scheduleBgBridgeEnd() {
        bgTaskEndWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.endBgBridge()
        }
        bgTaskEndWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 25,
                                      execute: work)
    }

    private func endBgBridge() {
        bgTaskEndWork?.cancel()
        bgTaskEndWork = nil
        if bgTaskId != .invalid {
            UIApplication.shared.endBackgroundTask(bgTaskId)
            bgTaskId = .invalid
        }
    }

    /// R92：原生定时在进后台后 1/3/8 秒经通道叫 Dart 做
    /// bg-check（探针+必要时恢复）。Dart Timer 后台可能
    /// 不跑，原生定时在音频后台模式下可触发；Dart 侧
    /// 有去重护栏，双通道不会双重恢复。
    /// R93：再扩周期检查——之后约每 5 秒叫一次（静音
    /// 保活期间），歌曲播完 ended 靠它及时发现触发
    /// 下一首；foregroundRelease/stop 取消全部。
    private func scheduleBgChecks() {
        for work in bgCheckWorks { work.cancel() }
        bgCheckWorks = []
        for delay in [1.0, 3.0, 8.0] {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.silentWanted else { return }
                self.musicChannel?.invokeMethod(
                    "bgCheck", arguments: ["delay": delay])
            }
            bgCheckWorks.append(work)
            DispatchQueue.main.asyncAfter(
                deadline: .now() + delay, execute: work)
        }
        scheduleBgCheckTick(after: 13.0)
    }

    /// R93：周期 bg-check 自续排（每 5 秒），静音保活
    /// 停止（silentWanted=false）或被取消即不再续。
    private func scheduleBgCheckTick(after delay: Double) {
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.silentWanted else { return }
            self.musicChannel?.invokeMethod(
                "bgCheck", arguments: ["delay": -1])
            self.scheduleBgCheckTick(after: 5.0)
        }
        // 长时间后台周期续排不让数组无限长（旧项均已执行）。
        if bgCheckWorks.count > 8 {
            bgCheckWorks.removeFirst(bgCheckWorks.count - 8)
        }
        bgCheckWorks.append(work)
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay, execute: work)
    }

    private func stopSilent() {
        silentWanted = false
        // R88：不立即停静音，延迟 30 秒（真暂停省电与
        // 切歌/切音质瞬间 playing 短暂翻 false 不启停
        // 打断之间取舍）；期间 start 会取消本计时。
        silentStopWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, !self.silentWanted else { return }
            self.silentPlayer?.stop()
        }
        silentStopWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 30,
                                      execute: work)
    }

    /// R90 前台不介入：回前台（Dart 延迟 2 秒防抖后
    /// 调）立即停静音并清 NowPlaying，交还网页自身
    /// 的媒体会话；不 setActive(false) 反向打断。
    /// 遥控命令注册保留（无写入副作用，后台仍可用），
    /// 前台 Dart 不再下发 start/updateNowPlaying。
    private func foregroundRelease() {
        silentWanted = false
        endBgBridge()
        for work in bgCheckWorks { work.cancel() }
        bgCheckWorks = []
        silentStopWork?.cancel()
        silentStopWork = nil
        silentPlayer?.stop()
        // R109：原生接管播放中回前台不清除锁屏信息，
        // 原生进度观察者持续维护 NowPlaying。
        if !nativeActive {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    private func stopMusicKeepAlive() {
        // R109：关闭音乐会话同时停原生播放器。
        nativeStop()
        endBgBridge()
        for work in bgCheckWorks { work.cancel() }
        bgCheckWorks = []
        // R88：关闭音乐立即停静音；不 setActive(false)——
        // 停用会话（尤其带 notifyOthersOnDeactivation）
        // 会反向打断其它音频，且旧版从不停用，保持一致。
        silentWanted = false
        silentStopWork?.cancel()
        silentStopWork = nil
        silentPlayer?.stop()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        artworkCacheUrl = ""
        artworkCacheImage = nil
        lastNowPlayingTitle = ""
        lastNowPlayingArtist = ""
    }

    /// R92：极低音量非零采样 1 秒 WAV（8kHz/16bit/单声道，
    /// 440Hz 正弦、振幅 24/32767≈-63dB，听不见）内存生成。
    /// 旧版全零采样：部分系统判定无实际音频输出，进后台
    /// 仍挂起进程（真机 R91 回后台控制中心「未在播放」、
    /// 音乐停）。非零样本让系统认有音频输出，循环撑住
    /// 后台音频会话与进程。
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
        // R92：非零极低振幅正弦样本（见上），逐帧小端写入。
        for frame in 0..<frames {
            let phase = 2.0 * Double.pi * 440.0
                * Double(frame) / Double(sampleRate)
            let sample = Int16(24.0 * sin(phase))
            var v = sample.littleEndian
            data.append(Data(bytes: &v, count: 2))
        }
        do {
            let player = try AVAudioPlayer(data: data)
            player.volume = 1
            player.prepareToPlay()
            return player
        } catch {
            return nil
        }
    }

    private func updateNowPlaying(
        _ args: [String: Any], logReason: String? = "sync") {
        setupRemoteCommands()
        var title = args["title"] as? String ?? ""
        var artist = args["artist"] as? String ?? ""
        let artworkUrl = args["artworkUrl"] as? String ?? ""
        let playing = (args["playing"] as? NSNumber)?.boolValue ?? false
        let elapsed = (args["elapsed"] as? NSNumber)?.doubleValue ?? 0
        let duration = (args["duration"] as? NSNumber)?.doubleValue ?? 0
        // R108：切歌后 metadata 变空/ct=0 冻结时不清空：
        // 标题/艺人沿用缓存非空值；全空且已有信息则
        // 保留现有 nowPlayingInfo 只更新 rate/elapsed，
        // 锁屏不显示「未在播放」。
        if !title.isEmpty { lastNowPlayingTitle = title }
        if !artist.isEmpty { lastNowPlayingArtist = artist }
        if title.isEmpty { title = lastNowPlayingTitle }
        if artist.isEmpty { artist = lastNowPlayingArtist }
        if title.isEmpty,
           var existing = MPNowPlayingInfoCenter.default().nowPlayingInfo,
           !existing.isEmpty {
            existing[MPNowPlayingInfoPropertyPlaybackRate] =
                playing ? 1.0 : 0.0
            existing[MPNowPlayingInfoPropertyElapsedPlaybackTime] =
                max(elapsed, 0)
            MPNowPlayingInfoCenter.default().nowPlayingInfo = existing
            MPNowPlayingInfoCenter.default().playbackState =
                playing ? .playing : .paused
            if let logReason = logReason {
                self.logNowPlayingPublish(
                    reason: logReason, info: existing,
                    rate: playing ? 1.0 : 0.0)
            }
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(elapsed, 0),
            MPNowPlayingInfoPropertyIsLiveStream: false,
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if artworkUrl == artworkCacheUrl, let image = artworkCacheImage {
            info[MPMediaItemPropertyArtwork] =
                MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState =
            playing ? .playing : .paused
        if let logReason = logReason {
            logNowPlayingPublish(
                reason: logReason, info: info,
                rate: playing ? 1.0 : 0.0)
        }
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
                    guard var current =
                        MPNowPlayingInfoCenter.default().nowPlayingInfo,
                        !current.isEmpty else { return }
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
        center.previousTrackCommand.isEnabled = true
        // R109：原生接管时播放/暂停直接控制 AVPlayer 并
        // 经 nativeEvent 同步 Dart 闩锁；下一首/上一首仍
        // 回 Dart 触发页面 handler，页面换 src 后原生
        // 自动接新 URL。非原生时维持旧转发路径。
        center.playCommand.addTarget { [weak self] _ in
            guard let self = self else { return .success }
            if self.nativeActive {
                self.activateSessionForNative()
                self.nativeIntendedPlaying = true
                self.nativePlayer?.play()
                self.updateNativeNowPlaying(
                    reason: "remote-play", forcePlaying: true)
                self.sendNativeEvent("playing", reason: "remote")
            } else {
                self.sendRemote("play")
            }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .success }
            if self.nativeActive {
                self.nativeIntendedPlaying = false
                self.nativePlayer?.pause()
                self.updateNativeNowPlaying(reason: "remote-pause")
                self.sendNativeEvent("paused", reason: "remote")
            } else {
                self.sendRemote("pause")
            }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .success }
            if self.nativeActive {
                if self.nativeIntendedPlaying {
                    self.nativeIntendedPlaying = false
                    self.nativePlayer?.pause()
                    self.updateNativeNowPlaying(
                        reason: "remote-pause")
                    self.sendNativeEvent("paused", reason: "remote")
                } else {
                    self.activateSessionForNative()
                    self.nativeIntendedPlaying = true
                    self.nativePlayer?.play()
                    self.updateNativeNowPlaying(
                        reason: "remote-play", forcePlaying: true)
                    self.sendNativeEvent("playing", reason: "remote")
                }
            } else {
                self.sendRemote("toggle")
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.sendRemote("next")
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.sendRemote("prev")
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
            // R88：中断后会话已被系统停用，清激活标记让
            // start 重新 setCategory/setActive 一次。
            self.sessionActivated = false
            self.nativeSessionExclusive = false
            if self.nativeActive {
                self.activateSessionForNative()
                if self.nativeIntendedPlaying {
                    self.nativePlayer?.play()
                }
            } else {
                _ = self.startMusicKeepAlive()
            }
        }
    }

    private func sendRemote(_ action: String) {
        musicChannel?.invokeMethod(
            "remoteCommand", arguments: ["action": action])
    }


    // MARK: - R109 原生 AVPlayer 接管

    /// R112：原生播放用独占会话 .playback/default
    /// 不带 mixWithOthers，系统才把本 App 当 Now
    /// Playing 应用在锁屏/控制中心显示；同时停静音
    /// 保活避免竞争。远程命令/beginReceiving 在首次
    /// publish 前完成（setupRemoteCommands）。
    private func activateSessionForNative() {
        setupRemoteCommands()
        silentStopWork?.cancel()
        silentStopWork = nil
        silentPlayer?.stop()
        let session = AVAudioSession.sharedInstance()
        if !nativeSessionExclusive ||
            session.categoryOptions.contains(.mixWithOthers) ||
            session.category != .playback {
            do {
                try session.setCategory(.playback, mode: .default,
                                        options: [])
                try session.setActive(true)
                sessionActivated = true
                nativeSessionExclusive = true
            } catch {
                // 激活失败仍尝试播放，失败由 item 状态回传。
            }
        } else {
            try? session.setActive(true)
        }
    }

    /// R112：原生停止/回退网页后恢复 mixWithOthers
    /// 策略并按需重启静音保活（网页音频共存口径）。
    private func restoreWebAudioSession() {
        guard nativeSessionExclusive else { return }
        nativeSessionExclusive = false
        guard silentWanted else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default,
                                    options: [.mixWithOthers])
            try session.setActive(true)
            sessionActivated = true
        } catch {
            sessionActivated = false
        }
        _ = startMusicKeepAlive()
    }

    /// Dart 交接：url 为探针读到的 audio src（内存传递，
    /// 不落日志），position 为页面当前进度（同曲续播/
    /// 新曲 0），referer/origin 为音乐页 origin、cookie
    /// 为页面 document.cookie 非 HttpOnly 部分（防盗链/
    /// 短时效链接校验，同样不落日志）。返回 false 表示
    /// 参数不可用，Dart 走失败重探/重试；格式/网络
    /// 失败经 nativeEvent failed 回传。
    private func nativePlay(_ args: [String: Any]) -> Bool {
        guard let urlString = args["url"] as? String,
              let url = URL(string: urlString),
              url.scheme == "https" || url.scheme == "http" else {
            return false
        }
        activateSessionForNative()
        nativeTitle = args["title"] as? String ?? ""
        nativeArtist = args["artist"] as? String ?? ""
        nativeArtworkUrl = args["artworkUrl"] as? String ?? ""
        nativePageTitle = args["pageTitle"] as? String ?? ""
        nativeIntendedPlaying = true
        nativeStartPosition =
            (args["position"] as? NSNumber)?.doubleValue ?? 0
        // R110：请求头补全，尽量与页面 audio 请求同
        // 口径（UA/Referer/Origin/Accept/Cookie），
        // 短时效/防盗链链接不因原生请求缺头被拒
        // （-1100）。Range 给初始 bytes=0- 兼容只认
        // Range 请求的音频 CDN；AVPlayer 后续分段
        // 请求由系统接管。全部只内存传递、不落日志。
        var headers: [String: String] = [
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS "
                + "15_3 like Mac OS X) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) Version/15.3 "
                + "Mobile/15E148 Safari/604.1",
            "Accept": "audio/*,*/*;q=0.8",
            "Accept-Language": "zh-CN,zh;q=0.9",
            "Range": "bytes=0-",
        ]
        if let referer = args["referer"] as? String,
           !referer.isEmpty {
            headers["Referer"] = referer
        }
        if let origin = args["origin"] as? String,
           !origin.isEmpty {
            headers["Origin"] = origin
        }
        if let cookie = args["cookie"] as? String,
           !cookie.isEmpty {
            headers["Cookie"] = cookie
        }
        let asset = AVURLAsset(
            url: url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)
        // 换曲：旧 item 观察者先拆，避免旧事件串扰新曲。
        teardownNativeItemObservers()
        nativeItem = item
        if nativePlayer == nil {
            nativePlayer = AVPlayer(playerItem: item)
            nativePlayer?.automaticallyWaitsToMinimizeStalling = true
            addNativeTimeObserver()
        } else {
            nativePlayer?.replaceCurrentItem(with: item)
        }
        nativeActive = true
        nativeEndedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item, queue: .main) { [weak self] _ in
            guard let self = self, self.nativeItem === item else { return }
            self.nativeIntendedPlaying = false
            self.updateNativeNowPlaying(reason: "ended")
            self.sendNativeEvent("ended", reason: "finished")
        }
        nativeFailedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item, queue: .main) { [weak self] note in
            guard let self = self, self.nativeItem === item else { return }
            self.nativeIntendedPlaying = false
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey]
                as? NSError
            self.sendNativeEvent(
                "failed",
                reason: "play-to-end-\(err?.domain ?? "unknown")-\(err?.code ?? 0)")
        }
        nativeStatusObservation = item.observe(
            \.status, options: [.new]) { [weak self] observed, _ in
            DispatchQueue.main.async {
                guard let self = self,
                      self.nativeItem === observed else { return }
                if observed.status == .failed {
                    self.nativeIntendedPlaying = false
                    let err = observed.error as NSError?
                    self.sendNativeEvent(
                        "failed",
                        reason: "item-\(err?.domain ?? "unknown")-\(err?.code ?? 0)")
                } else if observed.status == .readyToPlay {
                    // R111：ready 后立即再发布一次（此时
                    // 时长已知），控制中心/锁屏不空白。
                    self.updateNativeNowPlaying(
                        reason: "ready",
                        forcePlaying: self.nativeIntendedPlaying)
                    self.sendNativeEvent("ready", reason: "ready")
                }
            }
        }
        if nativeStartPosition > 1 {
            nativePlayer?.seek(
                to: CMTime(seconds: nativeStartPosition,
                           preferredTimescale: 600))
        }
        nativePlayer?.play()
        // R111：handoff 后立即发布 NowPlaying，不等
        // ready/探针/进度观察者；缓冲期 rate 强制 1，
        // metadata 空用缓存/页面标题兜底（见
        // updateNativeNowPlaying）。
        updateNativeNowPlaying(
            reason: "handoff", forcePlaying: true)
        sendNativeEvent("playing", reason: "handoff")
        scheduleNativeStallCheck(item: item)
        return true
    }

    /// 15 秒内进度未推进（缓冲卡死/格式不兼容未报错）
    /// 判定失败回 Dart 回退网页播放，不无限等。
    private func scheduleNativeStallCheck(item: AVPlayerItem) {
        nativeStallWork?.cancel()
        let startPos = nativeStartPosition
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.nativeActive,
                  self.nativeItem === item,
                  let player = self.nativePlayer else { return }
            let ct = player.currentTime().seconds
            if ct.isFinite, ct - startPos < 0.5,
               player.rate == 0 || item.status != .readyToPlay {
                self.sendNativeEvent("failed", reason: "stall")
            }
        }
        nativeStallWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15,
                                      execute: work)
    }

    private func addNativeTimeObserver() {
        guard let player = nativePlayer else { return }
        nativeTimeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600),
            queue: .main) { [weak self] _ in
            guard let self = self, self.nativeActive else { return }
            self.updateNativeNowPlaying()
            self.sendNativeEvent("progress", reason: "tick")
        }
    }

    /// R111：原生 NowPlaying 发布。handoff/ready 后
    /// 立即调用（不等探针/进度观察者），切后台/
    /// inactive 由 Dart publishNowPlaying 补发；
    /// metadata 为空时标题按缓存上一首→页面标题
    /// 兜底、歌手/封面沿用缓存，rate 以播放意图
    /// 为准（缓冲期 player.rate 仍为 0 也发布 1），
    /// 第一次下拉控制中心/锁屏就有播放界面。每次
    /// 非 tick 发布经 nativeEvent 回执 Dart 记
    /// nowplaying-publish（只记 hasTitle/hasArtwork/
    /// rate，不记内容）。
    private func updateNativeNowPlaying(
        reason: String = "tick",
        forcePlaying: Bool? = nil) {
        guard let player = nativePlayer else { return }
        setupRemoteCommands()
        let ct = player.currentTime().seconds
        let dur = player.currentItem?.duration.seconds ?? 0
        var info = MPNowPlayingInfoCenter.default()
            .nowPlayingInfo ?? [:]
        let title = !nativeTitle.isEmpty
            ? nativeTitle
            : (!lastNowPlayingTitle.isEmpty
                ? lastNowPlayingTitle : nativePageTitle)
        if !title.isEmpty {
            info[MPMediaItemPropertyTitle] = title
            lastNowPlayingTitle = title
        }
        let artist = !nativeArtist.isEmpty
            ? nativeArtist : lastNowPlayingArtist
        if !artist.isEmpty {
            info[MPMediaItemPropertyArtist] = artist
            lastNowPlayingArtist = artist
        }
        // 封面：缓存图与当前曲目匹配、或新曲封面未到
        // 时沿用缓存封面兜底，不让界面空白。
        if let image = artworkCacheImage,
           nativeArtworkUrl.isEmpty ||
            nativeArtworkUrl == artworkCacheUrl ||
            info[MPMediaItemPropertyArtwork] == nil {
            info[MPMediaItemPropertyArtwork] =
                MPMediaItemArtwork(boundsSize: image.size) {
                    _ in image
                }
        }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] =
            ct.isFinite ? max(ct, 0) : max(nativeStartPosition, 0)
        if dur.isFinite, dur > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = dur
        }
        let playing = forcePlaying ?? nativeIntendedPlaying
        let rate = playing ? 1.0 : 0.0
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        info[MPNowPlayingInfoPropertyDefaultPlaybackRate] = 1.0
        info[MPNowPlayingInfoPropertyIsLiveStream] = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState =
            playing ? .playing : .paused
        logNowPlayingPublish(
            reason: reason, info: info, rate: rate)
        // 封面复用既有缓存拉取路径（updateNowPlaying
        // 内）；该路径重建 info 时标题走缓存兜底，
        // 不覆盖页面标题兜底结果（已写入缓存）。
        if !nativeArtworkUrl.isEmpty,
           nativeArtworkUrl != artworkCacheUrl {
            updateNowPlaying([
                "title": title,
                "artist": artist,
                "artworkUrl": nativeArtworkUrl,
                "playing": playing,
                "elapsed": ct.isFinite ? max(ct, 0) : 0,
                "duration": dur.isFinite ? dur : 0,
            ], logReason: nil)
        }
    }

    /// R111：NowPlaying 发布回执。tick（进度观察者
    /// 每秒）只在 hasTitle/hasArtwork/rate 变化时记，
    /// 其余 reason（handoff/ready/background/
    /// inactive/pause/resume/remote/ended/sync）每次
    /// 都记，真机能证明发布时机。只记有无与 rate，
    /// 不记标题/歌手/封面内容。
    private func logNowPlayingPublish(
        reason: String, info: [String: Any], rate: Double) {
        let hasTitle =
            !(info[MPMediaItemPropertyTitle] as? String ?? "")
                .isEmpty
        let hasArtwork =
            info[MPMediaItemPropertyArtwork] != nil
        let session = AVAudioSession.sharedInstance()
        let mix = session.categoryOptions.contains(.mixWithOthers)
        let infoNonEmpty =
            !(MPNowPlayingInfoCenter.default()
                .nowPlayingInfo?.isEmpty ?? true)
        let key = "\(hasTitle)|\(hasArtwork)|\(rate)|\(mix)|\(infoNonEmpty)"
        if reason == "tick", key == lastNowPlayingPublishKey {
            return
        }
        lastNowPlayingPublishKey = key
        musicChannel?.invokeMethod("nativeEvent", arguments: [
            "type": "nowplaying",
            "reason": reason,
            "hasTitle": hasTitle,
            "hasArtwork": hasArtwork,
            "rate": rate,
            "sessionCategory": session.category.rawValue,
            "mixWithOthers": mix,
            "infoNonEmpty": infoNonEmpty,
            "ct": 0,
            "dur": 0,
            "playing": rate > 0,
        ])
    }

    private func sendNativeEvent(_ type: String, reason: String) {
        let ct = nativePlayer?.currentTime().seconds ?? 0
        let dur = nativePlayer?.currentItem?.duration.seconds ?? 0
        musicChannel?.invokeMethod("nativeEvent", arguments: [
            "type": type,
            "reason": reason,
            "ct": ct.isFinite ? max(ct, 0) : 0,
            "dur": dur.isFinite ? max(dur, 0) : 0,
            "playing": (nativePlayer?.rate ?? 0) > 0,
        ])
    }

    private func teardownNativeItemObservers() {
        nativeStallWork?.cancel()
        nativeStallWork = nil
        nativeStatusObservation?.invalidate()
        nativeStatusObservation = nil
        if let observer = nativeEndedObserver {
            NotificationCenter.default.removeObserver(observer)
            nativeEndedObserver = nil
        }
        if let observer = nativeFailedObserver {
            NotificationCenter.default.removeObserver(observer)
            nativeFailedObserver = nil
        }
    }

    private func nativeStop() {
        teardownNativeItemObservers()
        nativeActive = false
        nativePlayer?.pause()
        nativePlayer?.replaceCurrentItem(with: nil)
        nativeItem = nil
        nativeTitle = ""
        nativeArtist = ""
        nativeArtworkUrl = ""
        nativePageTitle = ""
        nativeIntendedPlaying = false
        // R112：回退网页/停止后恢复原会话策略+静音。
        restoreWebAudioSession()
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
