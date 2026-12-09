import Foundation
import UIKit
import UniformTypeIdentifiers
import Flutter

/// R47：本地导入文件选择器插件。
///
/// MethodChannel `com.catflix.catflix/document_picker`：
///   pickFiles {destDir: String, extensions: [String]}
///     -> [{name: String, path: String}]
///   用户取消 -> []（空数组，Dart 侧据此不提示）
///
/// 实现与边界：
/// - UIDocumentPickerViewController（iOS 14+ 的 UTType 初始化器，
///   部署目标 15.0 可用），allowsMultipleSelection 多选，
///   asCopy: false 拿到 security-scoped URL，逐个
///   startAccessingSecurityScopedResource 后复制到 Dart 传入的
///   destDir（应用容器内暂存目录），再 stopAccessing。只走路径、
///   不走 channel 传字节（源文件可达数 MB）。
/// - 只读用户在系统选择器里亲手选中的文件，不申请任何相册/
///   文件权限；extensions 经 UTType(filenameExtension:) 转类型
///   过滤（.js/.py/.md5 无系统 UTType 时得到动态类型，选择器
///   仍按扩展名放行——需真机验证，见 R47 回报）。
/// - 同名文件复制时加 -1/-2 后缀防覆盖；任一文件复制失败整批
///   返回 FlutterError（Dart 侧清理暂存目录并 toast 真实原因），
///   不静默丢文件假装成功。
/// - 选择器开着时重复调用返回 busy 错误，不叠弹两个选择器。
final class CatDocumentPickerPlugin: NSObject, FlutterPlugin, UIDocumentPickerDelegate {
    private var pendingResult: FlutterResult?
    private var destDir: String = ""

    static func register(with registrar: FlutterPluginRegistrar) {
        let instance = CatDocumentPickerPlugin()
        let channel = FlutterMethodChannel(
            name: "com.catflix.catflix/document_picker",
            binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "pickFiles":
            let args = call.arguments as? [String: Any]
            let dest = args?["destDir"] as? String ?? ""
            let extensions = args?["extensions"] as? [String] ?? []
            DispatchQueue.main.async { [weak self] in
                self?.presentPicker(destDir: dest, extensions: extensions, result: result)
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func presentPicker(destDir: String, extensions: [String], result: @escaping FlutterResult) {
        guard pendingResult == nil else {
            result(FlutterError(code: "busy", message: "文件选择器已打开", details: nil))
            return
        }
        guard !destDir.isEmpty else {
            result(FlutterError(code: "bad_args", message: "缺少目标目录", details: nil))
            return
        }
        guard let presenter = topViewController() else {
            result(FlutterError(code: "no_presenter", message: "找不到可呈现选择器的页面", details: nil))
            return
        }
        var types: [UTType] = []
        for ext in extensions {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        if types.isEmpty {
            types = [.data]
        }
        do {
            try FileManager.default.createDirectory(
                atPath: destDir, withIntermediateDirectories: true, attributes: nil)
        } catch {
            result(FlutterError(code: "io", message: "暂存目录创建失败：\(error.localizedDescription)", details: nil))
            return
        }
        self.destDir = destDir
        pendingResult = result
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: types, asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = true
        presenter.present(picker, animated: true, completion: nil)
    }

    // MARK: - UIDocumentPickerDelegate

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        let result = pendingResult
        pendingResult = nil
        var copied: [[String: String]] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            let name = url.lastPathComponent
            let destPath = uniqueDestPath(for: name)
            do {
                try FileManager.default.copyItem(atPath: url.path, toPath: destPath)
            } catch {
                result?(FlutterError(
                    code: "io",
                    message: "复制「\(name)」失败：\(error.localizedDescription)",
                    details: nil))
                return
            }
            // name 回原始文件名（Dart 按它归并成套，如两个不同
            // 文件夹的 index.js 各自成条）；path 是去重后的暂存
            // 路径，两者可以不同名。
            copied.append(["name": name, "path": destPath])
        }
        result?(copied)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let result = pendingResult
        pendingResult = nil
        result?([[String: String]]())
    }

    // MARK: - Helpers

    /// 暂存目录内同名防覆盖：name.js -> name-1.js -> name-2.js。
    private func uniqueDestPath(for name: String) -> String {
        let fm = FileManager.default
        var candidate = (destDir as NSString).appendingPathComponent(name)
        if !fm.fileExists(atPath: candidate) { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var i = 1
        while true {
            let renamed = ext.isEmpty ? "\(base)-\(i)" : "\(base)-\(i).\(ext)"
            candidate = (destDir as NSString).appendingPathComponent(renamed)
            if !fm.fileExists(atPath: candidate) { return candidate }
            i += 1
        }
    }

    /// 当前最上层 view controller（沿 presentedViewController 链
    /// 走到底），选择器从它 present，避免在已有弹层下被吞。
    private func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        var window: UIWindow?
        for scene in scenes {
            if let key = scene.windows.first(where: { $0.isKeyWindow }) {
                window = key
                break
            }
        }
        if window == nil {
            window = scenes.first?.windows.first
        }
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
