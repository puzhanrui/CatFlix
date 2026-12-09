import Foundation
import UIKit
import UniformTypeIdentifiers
import Flutter

/// R47：本地导入文件选择器插件。
///
/// MethodChannel `com.catflix.catflix/document_picker`：
///   pickFiles {destDir: String, allowMultiple: Bool}
///     -> [{name: String, path: String}]
///   用户取消 -> []（空数组，Dart 侧据此不提示）
///
/// 实现与边界：
/// - UIDocumentPickerViewController（iOS 14+ 的 UTType 初始化器，
///   部署目标 15.0 可用），asCopy: false 拿到 security-scoped
///   URL，逐个 startAccessingSecurityScopedResource 后经
///   NSFileCoordinator 复制到 Dart 传入的 destDir（应用容器内
///   暂存目录），再 stopAccessing。只走路径、不走 channel 传
///   字节（源文件可达数 MB）。
/// - 只读用户在系统选择器里亲手选中的文件，不申请任何相册/
///   文件权限。
/// - R49 真因修正（逐帧复核 py-upload-compare-73s.mp4）：R47
///   选择器里 泥视频.py 与 .json 是亮的（可选）、.ipa/.zip 才是
///   灰的——.py 本就有系统 UTType public.python-script，R48
///   「无系统 UTType 被灰掉」的判断不成立，改 UTType.data 后
///   用户仍报点不动也印证了这点。真正的卡点是
///   allowsMultipleSelection=true：多选模式下点文件只是勾选、
///   还要点右上角「打开」才回调 delegate，用户按 biecuile 的
///   单选习惯反复点（勾上又取消），表现为「点着没反应」。
///   R49 起默认单选（点选即回调、立即导入，与 biecuile 一致），
///   只有 Dart 明确传 allowMultiple=true 的「多选成套导入」才
///   开多选。类型表同时做宽：.item（物理层级根，动态类型
///   dyn.* 也在其下）+ .data + .content + .pythonScript/.json/
///   .plainText + js/py/json/md5/zip 的 filenameExtension 类型
///   （含 conformingTo .item 的动态兜底），过滤仍在 Dart 导入
///   期按扩展名做，不支持的逐条 toast 说明。
/// - 同名文件复制时加 -1/-2 后缀防覆盖；任一文件复制失败整批
///   返回 FlutterError（Dart 侧清理暂存目录并 toast 真实原因），
///   不静默丢文件假装成功。
/// - 选择器开着时重复调用返回 busy 错误，不叠弹两个选择器。
final class CatDocumentPickerPlugin: NSObject, FlutterPlugin, UIDocumentPickerDelegate {
    private var pendingResult: FlutterResult?
    private var destDir: String = ""

    /// R49：静态持有实例。UIDocumentPickerDelegate 是弱引用，
    /// 不能只靠 registrar 的保留语义兜底——delegate 若在选择器
    /// 打开期间被释放，用户点选后无人回调，Dart 侧永远等不到
    /// 结果（静默没反应）。静态实例与 App 同寿，pendingResult
    /// 也随之稳定。
    private static let shared = CatDocumentPickerPlugin()

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(
            name: "com.catflix.catflix/document_picker",
            binaryMessenger: registrar.messenger())
        registrar.addMethodCallDelegate(shared, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "pickFiles":
            let args = call.arguments as? [String: Any]
            let dest = args?["destDir"] as? String ?? ""
            // 缺省单选：点选即回调（R49，见文件头真因说明）。
            let allowMultiple = args?["allowMultiple"] as? Bool ?? false
            DispatchQueue.main.async { [weak self] in
                self?.presentPicker(destDir: dest,
                                    allowMultiple: allowMultiple,
                                    result: result)
            }
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func presentPicker(destDir: String, allowMultiple: Bool,
                               result: @escaping FlutterResult) {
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
        // R49：类型表做宽（见文件头注释），过滤在 Dart 导入期。
        let types = Self.allowedTypes()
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
        // R49：默认单选点选即导入；多选仅「多选成套导入」行。
        picker.allowsMultipleSelection = allowMultiple
        // 始终显示扩展名，用户能确认点的是 .py/.js 本体。
        picker.shouldShowFileExtensions = true
        NSLog("[CatDocumentPicker] present allowMultiple=%@ types=%@ presenter=%@",
              allowMultiple ? "true" : "false",
              types.map { $0.identifier }.joined(separator: ","),
              String(describing: type(of: presenter)))
        presenter.present(picker, animated: true, completion: nil)
    }

    /// R49 放行类型表：.item 是物理层级根（public.item），
    /// 所有文件类型（含文件提供方给的动态类型 dyn.*）都在其
    /// 下；.data/.content 覆盖字节流与文档内容两棵层级；
    /// .pythonScript（public.python-script，.py 的系统类型）/
    /// .json/.plainText 明示目标类型；再补 js/py/json/md5/zip
    /// 的 filenameExtension 类型，md5 这类无系统类型的扩展名
    /// 得到动态类型也一并放行。按 identifier 去重。
    private static func allowedTypes() -> [UTType] {
        var types: [UTType] = [.item, .data, .content,
                               .pythonScript, .json, .plainText]
        for ext in ["js", "py", "json", "md5", "zip"] {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
            if let t = UTType(filenameExtension: ext, conformingTo: .item) {
                types.append(t)
            }
        }
        var seen = Set<String>()
        return types.filter { seen.insert($0.identifier).inserted }
    }

    // MARK: - UIDocumentPickerDelegate

    func documentPicker(_ controller: UIDocumentPickerViewController,
                        didPickDocumentsAt urls: [URL]) {
        let result = pendingResult
        pendingResult = nil
        NSLog("[CatDocumentPicker] didPick count=%d names=%@",
              urls.count,
              urls.map { $0.lastPathComponent }.joined(separator: ","))
        var copied: [[String: String]] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            let name = url.lastPathComponent
            // .item 放行后文件夹理论上也可能被选中（多选勾选）：
            // 明确报错指回点进文件夹选文件，不把目录当文件复制。
            let isDirectory = (try? url.resourceValues(
                forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                result?(FlutterError(
                    code: "directory",
                    message: "「\(name)」是文件夹，请点进文件夹后选具体的 .py/.js/.json/.zip 文件",
                    details: nil))
                return
            }
            let destPath = uniqueDestPath(for: name)
            // Apple 推荐 security-scoped 文件经 NSFileCoordinator
            // 读取（文件提供方可能需要先物化 iCloud 文件），
            // 直 copyItem 在部分提供方下会失败或读到占位。
            var copyError: Error?
            var coordinatorError: NSError?
            NSFileCoordinator().coordinate(
                readingItemAt: url, options: .withoutChanges,
                error: &coordinatorError) { readURL in
                do {
                    try FileManager.default.copyItem(
                        atPath: readURL.path, toPath: destPath)
                } catch {
                    copyError = error
                }
            }
            let failure: Error?
            if let copyError = copyError {
                failure = copyError
            } else {
                failure = coordinatorError
            }
            if let failure = failure {
                NSLog("[CatDocumentPicker] copy failed name=%@ error=%@",
                      name, failure.localizedDescription)
                result?(FlutterError(
                    code: "io",
                    message: "复制「\(name)」失败：\(failure.localizedDescription)",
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
        NSLog("[CatDocumentPicker] cancelled")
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
