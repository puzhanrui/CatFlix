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
///   部署目标 15.0 可用），R50 起 asCopy: true（import 模式）：
///   系统先把选中文件复制进 App 沙盒临时目录再回调 delegate，
///   iCloud/第三方文件提供方的文件由系统物化，不依赖
///   security-scoped 访问是否成功；回调后经 NSFileCoordinator
///   复制到 Dart 传入的 destDir（应用容器内暂存目录）。只走
///   路径、不走 channel 传字节（源文件可达数 MB）。
/// - R50 类型表审计（用户澄清：选择器里点 PY/JS 文件本身
///   没反应，不能只归因于点错多选行）：四类系统 UTType 逐项
///   核对——.py = public.python-script（.pythonScript，iOS 14+）、
///   .js = com.netscape.javascript-source（.javaScript，iOS 14+）、
///   .json = public.json（.json）、.zip = com.pkware.zip-archive
///   （无 iOS 15 可用的 .zip 常量，iOS 17+ 才有，故用
///   identifier 字符串 + filenameExtension 构造，禁用 .zip）。
///   选择器按「文件类型 conforms to 表中任一类型」放行（并集），
///   表里含物理层级根 .item（public.item）+ .data（public.data）
///   即最宽放行：四类文件（含提供方给的 dyn.* 动态类型）都在
///   其下，理论上全亮；再叠四类系统类型与扩展名类型做双保险。
///   过滤仍在 Dart 导入期按扩展名做，不支持的逐条 toast。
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
///   R49 起默认单选（点选即回调、立即导入，与 biecuile 一致）；
///   R50 Dart 侧已删多选入口（真机日志实证用户点了多选行后
///   取消），allowMultiple 参数保留但 UI 不再传 true，恒单选。
///   类型表同时做宽：.item（物理层级根，动态类型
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

    /// R104：分享/「打开方式」进来的文件暂存队列。冷启动时
    /// Dart 还没注册 handler，先把文件复制进沙盒暂存目录并
    /// 排队；Dart 就绪后经 getPendingSharedFiles 拉取（拉取
    /// 即清空）。热启动时经同一 channel 主动推送 sharedFiles。
    /// 两条路都只传 {name, path}，与 pickFiles 同形态。
    private var pendingShared: [[String: String]] = []
    /// 冷启动 launchOptions 与 open url 回调可能送同一文件
    /// 两次：按「文件名+字节数」在 10 秒窗口内去重，只排队
    /// 一次；之后用户再分享同一文件照常接收（Dart md5 判重）。
    private var seenSharedAt: [String: Date] = [:]
    private var channel: FlutterMethodChannel?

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
        shared.channel = channel
        registrar.addMethodCallDelegate(shared, channel: channel)
    }

    /// R104：AppDelegate 收到 file URL（分享面板选 CatFlix /
    /// 文件 App「打开方式」）时调用。安全作用域内经
    /// NSFileCoordinator 复制到沙盒
    /// ApplicationSupport/shared-inbox/<uuid>/，不长期引用
    /// Inbox/外部路径；复制成功才排队并通知 Dart。返回是否
    /// 已接收（复制失败返回 false，AppDelegate 如实回系统）。
    @discardableResult
    static func handleIncoming(urls: [URL]) -> Bool {
        var accepted = false
        var copied: [[String: String]] = []
        for url in urls where url.isFileURL {
            if let item = shared.copySharedFile(url) {
                copied.append(item)
                accepted = true
            }
        }
        if !copied.isEmpty {
            shared.pendingShared.append(contentsOf: copied)
            // 热启动 Dart 已在监听则立即推送；冷启动 handler
            // 未注册时推送无人接，靠 getPendingSharedFiles 拉取
            // 兜底（队列在拉取前不清空，不丢）。
            shared.channel?.invokeMethod("sharedFiles", arguments: copied)
        }
        return accepted
    }

    private func copySharedFile(_ url: URL) -> [String: String]? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let name = url.lastPathComponent
        guard !name.isEmpty else { return nil }
        let isDirectory = (try? url.resourceValues(
            forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        if isDirectory {
            NSLog("[CatDocumentPicker] shared directory ignored name=%@", name)
            return nil
        }
        guard let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = support
            .appendingPathComponent("shared-inbox", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true, attributes: nil)
        } catch {
            NSLog("[CatDocumentPicker] shared inbox mkdir failed %@",
                  error.localizedDescription)
            return nil
        }
        let size = (try? url.resourceValues(
            forKeys: [.fileSizeKey]))?.fileSize ?? -1
        let key = "\(name)|\(size)"
        if let seen = seenSharedAt[key],
           Date().timeIntervalSince(seen) < 10 {
            NSLog("[CatDocumentPicker] shared duplicate ignored name=%@", name)
            return nil
        }
        seenSharedAt[key] = Date()
        let dest = dir.appendingPathComponent(name)
        var copyError: Error?
        var coordinatorError: NSError?
        NSFileCoordinator().coordinate(
            readingItemAt: url, options: .withoutChanges,
            error: &coordinatorError) { readURL in
            do {
                try FileManager.default.copyItem(at: readURL, to: dest)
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
            NSLog("[CatDocumentPicker] shared copy failed name=%@ error=%@",
                  name, failure.localizedDescription)
            return nil
        }
        NSLog("[CatDocumentPicker] shared received name=%@", name)
        return ["name": name, "path": dest.path]
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "getPendingSharedFiles":
            // R104：Dart 就绪后拉取冷启动暂存的分享文件，
            // 拉取即清空（热启动推送过的也在队列里，Dart 侧
            // 按 path 去重，重复导入有 md5 判重兜底）。
            let pending = pendingShared
            pendingShared = []
            result(pending)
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
        // R50：asCopy: true（import 模式，见文件头审计说明）。
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        // R49/R50：恒单选点选即导入（Dart 不再传 allowMultiple=true）。
        picker.allowsMultipleSelection = allowMultiple
        // 始终显示扩展名，用户能确认点的是 .py/.js 本体。
        picker.shouldShowFileExtensions = true
        NSLog("[CatDocumentPicker] present allowMultiple=%@ types=%@ presenter=%@",
              allowMultiple ? "true" : "false",
              types.map { $0.identifier }.joined(separator: ","),
              String(describing: type(of: presenter)))
        presenter.present(picker, animated: true, completion: nil)
    }

    /// R50 放行类型表（审计结论见文件头）：.item 是物理层级根
    /// （public.item），所有文件类型（含文件提供方给的动态类型
    /// dyn.*）都在其下；.data/.content 覆盖字节流与文档内容
    /// 两棵层级；四类目标系统类型明示——.pythonScript
    /// （public.python-script）/.javaScript
    /// （com.netscape.javascript-source）/.json（public.json）/
    /// .plainText，.zip 无 iOS 15 常量（.zip 是 iOS 17+，禁用），
    /// 用 identifier com.pkware.zip-archive 构造；再补
    /// js/py/json/md5/zip 的 filenameExtension 类型，md5 这类
    /// 无系统类型的扩展名得到动态类型也一并放行。并集放行，
    /// 多列类型只会更宽、不会把文件灰掉。按 identifier 去重。
    private static func allowedTypes() -> [UTType] {
        var types: [UTType] = [.item, .data, .content,
                               .pythonScript, .javaScript,
                               .json, .plainText]
        for identifier in ["public.python-script",
                           "com.netscape.javascript-source",
                           "public.json",
                           "com.pkware.zip-archive"] {
            if let t = UTType(identifier) { types.append(t) }
        }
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
            // .item 放行后文件夹理论上也可能被选中：明确报错
            // 指回点进文件夹选文件，不把目录当文件复制。单选
            // 模式下点文件夹是导航进入，不会误触导入；此守卫
            // 兜底文件提供方把目录当文件回调的形态。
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
