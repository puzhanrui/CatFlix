import Foundation
import UIKit

/// 日志导出器：聚合运行日志 + 崩溃报告 + 看门狗快照 + 引擎诊断日志，
/// 统一脱敏后提供「一键复制」与「系统分享面板」双通道（PRD L04）。
final class LogExporter {

    static let shared = LogExporter()

    private init() {}

    /// 聚合全文（脱敏）。崩溃段置顶，其后按时间排序的运行日志/引擎细节。
    func buildText() -> String {
        var sections: [String] = []

        // 1) 崩溃报告（最醒目）
        if let report = CrashReporter.lastReport() {
            var crash = "====== 崩溃报告 ======\n"
            crash += "时间：\(Self.displayTime(report.timestamp))\n"
            crash += "类型：\(report.kind)\n"
            crash += "原因：\(report.reason)\n"
            crash += "最后页面/阶段：\(report.lastScreen)\n"
            crash += "最后操作：\(report.lastOperation)\n"
            if !report.backtrace.isEmpty {
                crash += "堆栈（端上地址，需用 dSYM 符号化）：\n\(report.backtrace)\n"
            }
            sections.append(crash)
        }

        // 2) 看门狗快照（Jetsam 定位关键）
        let wd = WatchdogSnapshot.shared.snapshot()
        let wf = ISO8601DateFormatter()
        var watchdog = "====== 最后现场快照 ======\n"
        watchdog += "阶段：\(wd.phase.rawValue)\n"
        watchdog += "引擎状态：\(wd.engineState)\n"
        watchdog += "最后操作：\(wd.lastOperation)\n"
        watchdog += "更新时间：\(wf.string(from: wd.updatedAt))\n"
        sections.append(watchdog)

        // 3) 运行日志（已脱敏）
        let runLog = AppLogger.shared.exportRedacted()
        if !runLog.isEmpty {
            sections.append("====== 运行日志 ======\n" + runLog)
        }

        // 4) 引擎诊断日志（引擎细节，统一聚合，避免两处查找）
        let diag = NodeRunner.shared.diagnosticLog()
        if !diag.isEmpty {
            sections.append("====== 引擎诊断 ======\n" + diag)
        }

        let full = sections.joined(separator: "\n\n")
        // 二次兜底脱敏：确保聚合进来的引擎日志等也经过统一处理。
        return LogRedactor.redact(full)
    }

    /// 写分享文件到 Documents（UIFileSharing 可见），返回 URL。
    @discardableResult
    func writeShareFile() -> URL {
        let base = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? FileManager.default.temporaryDirectory.path
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "catflix-export-\(formatter.string(from: Date())).txt"
        let url = URL(fileURLWithPath: base).appendingPathComponent(name)
        try? buildText().write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// 系统分享面板（iOS 15 API，UIKit 桥接）。
    func presentShare(from viewController: UIViewController? = nil) {
        let url = writeShareFile()
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        if let viewController = viewController {
            activity.popoverPresentationController?.sourceView = viewController.view
            activity.popoverPresentationController?.sourceRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            viewController.present(activity, animated: true)
        } else if let top = Self.topViewController() {
            activity.popoverPresentationController?.sourceView = top.view
            activity.popoverPresentationController?.sourceRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            top.present(activity, animated: true)
        }
    }

    /// 一键复制全文到剪贴板。
    func copyToPasteboard() {
        UIPasteboard.general.string = buildText()
    }

    // MARK: - 内部

    private static func displayTime(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone.current
        return f.string(from: date)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows where window.isKeyWindow {
                var top = window.rootViewController
                while let presented = top?.presentedViewController, !presented.isBeingDismissed {
                    top = presented
                }
                return top
            }
        }
        return nil
    }
}
