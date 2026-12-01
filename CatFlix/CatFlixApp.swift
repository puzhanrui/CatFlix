import SwiftUI

@main
struct CatFlixApp: App {
    @StateObject private var sourceManager = SourceManager.shared
    @StateObject private var library = LibraryStore.shared
    @StateObject private var selection = SelectionManager()
    @AppStorage("appearanceMode") private var appearanceMode = 0

    @State private var showLogCenter = false
    @State private var showAbnormalAlert = false
    @State private var didSchedulePrewarm = false
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // T01：崩溃捕获必须在 didFinishLaunching 最早期安装（此时还没起 Node、没大量分配）。
        CrashReporter.install()
        WatchdogSnapshot.shared.mark(.launch, operation: "App 启动", engineState: "idle")
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(sourceManager)
                .environmentObject(library)
                .environmentObject(selection)
                .preferredColorScheme(colorScheme)
                .onAppear {
                    // 先读「上次」遗留状态判定异常退出，再写本次 active；
                    // 否则读到本次刚写的 active 会恒判异常、每次误弹。
                    checkAbnormalExit()
                    WatchdogSnapshot.shared.setLifecycle(.active)
                    AppLogger.shared.log(.info, "App 进入首页", screen: "首页", operation: "onAppear")
                    WatchdogSnapshot.shared.mark(.homeReady, operation: "首页渲染完成")
                    schedulePrewarm()
                }
                .onChange(of: scenePhase) { phase in
                    switch phase {
                    case .active:
                        WatchdogSnapshot.shared.setLifecycle(.active)
                    case .background:
                        // 正常退到后台写 cleanExit，避免误报（退出提示仅提示，可接受少量误报）。
                        WatchdogSnapshot.shared.setLifecycle(.cleanExit)
                        WatchdogSnapshot.shared.mark(.idle, operation: "App 进入后台")
                    default:
                        break
                    }
                }
                .sheet(isPresented: $showLogCenter) {
                    // 用户看完日志中心再清除：onDisappear 晚于 onAppear 的 buildText()，
                    // 崩溃报告已被读进内存后删文件，保证「看得到」且「下次不误弹」。
                    LogCenterView()
                        .onDisappear { markAbnormalHandled() }
                }
                .alert("上次异常退出", isPresented: $showAbnormalAlert) {
                    Button("查看日志") {
                        showAbnormalAlert = false
                        // 此处不清除：让 LogCenterView.onAppear 先从文件读到崩溃报告。
                        showLogCenter = true
                    }
                    Button("忽略", role: .cancel) {
                        // 用户不需要看日志，立即清除并复位生命周期。
                        markAbnormalHandled()
                    }
                } message: {
                    Text("上次运行时 App 意外退出。是否打开日志中心，导出崩溃现场给开发者？")
                }
        }
    }

    private var colorScheme: ColorScheme? {
        switch appearanceMode {
        case 1: return .light
        case 2: return .dark
        default: return nil
        }
    }

    /// 检测到上次异常退出（生命周期未正常结束 / 有崩溃报告）→ 弹提示（PRD L05）。
    private func checkAbnormalExit() {
        let abnormal = WatchdogSnapshot.shared.wasAbnormalExit() || CrashReporter.hasPendingReport()
        guard abnormal else { return }
        // 延后一帧，避免与首屏转场冲突。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            showAbnormalAlert = true
        }
    }

    /// 用户处理完异常提示后调用：删除崩溃报告 + 复位生命周期为 cleanExit（PRD L05）。
    /// 双保险：报告文件删除使 hasPendingReport() 为 false；cleanExit 使 wasAbnormalExit() 为 false。
    private func markAbnormalHandled() {
        CrashReporter.clearReport()
        WatchdogSnapshot.shared.setLifecycle(.cleanExit)
    }

    /// 空闲预热：首屏稳定后延迟 5s 预热（主理人拍板开启）。
    /// 绝不在 launch 期同步启动 Node（v11 教训）；内存水位由 engine-boot.js 与 Watchdog 保护。
    private func schedulePrewarm() {
        // 首页 onAppear 会在模态关闭 / 场景恢复时重复触发；只排一次定时器，
        // 避免空闲预热反复重启引擎（Jetsam 风险）。按需启动仍由 ensureStarted 保证。
        guard !didSchedulePrewarm else { return }
        didSchedulePrewarm = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
            Task {
                // 预热统一走 NodeRunner.waitReady（/health 首选 → /config 兜底 + tag 校验），
                // 不再用 engineState/nodeLaunchGuard 猜进程是否活着。
                await NodeRunner.shared.prewarmIfIdle()
                // 覆盖安装 / 冷启动后 no node 源：引擎就绪后自动补拉 /config 注入订阅站点。
                // 幂等；Safe Mode 的 0 站点不会清空用户现有源列表。
                await SubscriptionManager.shared.ensureSubscriptionSourcesReady()
            }
        }
    }
}
