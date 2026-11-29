import Foundation

// MARK: - 日志级别

enum LogLevel: String, Codable {
    case debug
    case info
    case warn
    case error
    case fatal
}

// MARK: - 单条日志

/// 运行日志条目。时间戳统一 ISO8601 + 毫秒（UTC 存储，本地展示时由 formatter 处理）。
struct LogEntry: Identifiable, Codable {
    let id: UUID
    let timestamp: Date
    let level: LogLevel
    let screen: String
    let operation: String
    let message: String

    init(id: UUID = UUID(),
         timestamp: Date = Date(),
         level: LogLevel,
         screen: String,
         operation: String,
         message: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.screen = screen
        self.operation = operation
        self.message = message
    }

    /// 供日志中心展示 / 导出的一行文本。
    func rendered() -> String {
        let ts = Self.formatter.string(from: timestamp)
        let context = operation.isEmpty ? screen : "\(screen)/\(operation)"
        return "[\(ts)] [\(level.rawValue.uppercased())] [\(context)] \(message)"
    }

    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

// MARK: - 运行日志器

/// 全局唯一运行日志入口（§9 日志唯一入口）。
/// 串行队列写 `Documents/catflix-runlog.txt`，JSON Lines 格式，512KB 上限，超出保留尾部并轮转 `.1`。
/// 所有敏感值（apikey/token/cookie/Authorization）在导出时经 `LogRedactor` 掩码，订阅地址保留。
final class AppLogger {

    static let shared = AppLogger()

    private let queue = DispatchQueue(label: "catflix.app.logger", qos: .utility)
    private let logURL: URL
    private let rotatedURL: URL
    private let maxBytes: Int64 = 512 * 1024
    private var currentScreen = "启动"
    private var currentOperation = ""

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private init() {
        let base = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? FileManager.default.temporaryDirectory.path
        let dir = URL(fileURLWithPath: base)
        logURL = dir.appendingPathComponent("catflix-runlog.txt")
        rotatedURL = dir.appendingPathComponent("catflix-runlog.txt.1")
    }

    /// 设置当前页面上下文（后续日志默认带此 screen）。
    func setScreen(_ name: String) {
        queue.sync { currentScreen = name }
    }

    /// 设置当前操作上下文（后续日志默认带此 operation）。
    func setOperation(_ name: String) {
        queue.sync { currentOperation = name }
    }

    /// 写一条日志。screen / operation 省略时沿用当前上下文。
    func log(_ level: LogLevel = .info,
             _ message: String,
             screen: String? = nil,
             operation: String? = nil) {
        queue.sync {
            let entry = LogEntry(
                level: level,
                screen: screen ?? currentScreen,
                operation: operation ?? currentOperation,
                message: message
            )
            append(entry)
            let context = "\(entry.screen)/\(entry.operation): \(entry.message)"
            CrashReporter.setLastOperation(context)
            WatchdogSnapshot.shared.recordOperation(context)
        }
    }

    // MARK: - 读取 / 导出

    /// 返回全部日志条目（含轮转文件），按时间升序。
    func entries() -> [LogEntry] {
        queue.sync {
            var result: [LogEntry] = []
            result.append(contentsOf: readEntries(from: rotatedURL))
            result.append(contentsOf: readEntries(from: logURL))
            return result.sorted { $0.timestamp < $1.timestamp }
        }
    }

    /// 导出脱敏后的全文（供日志中心 / 系统分享）。
    func exportRedacted() -> String {
        let lines = entries().map { LogRedactor.redact($0.rendered()) }
        return lines.isEmpty ? "（暂无运行日志）" : lines.joined(separator: "\n")
    }

    /// 清空运行日志（设置页手动清理时可选调用）。
    func clear() {
        queue.sync {
            try? FileManager.default.removeItem(at: logURL)
            try? FileManager.default.removeItem(at: rotatedURL)
        }
    }

    // MARK: - 内部

    private func readEntries(from url: URL) -> [LogEntry] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard let data = String(line).data(using: .utf8) else { return nil }
            return try? Self.decoder.decode(LogEntry.self, from: data)
        }
    }

    private func append(_ entry: LogEntry) {
        rotateIfNeeded()
        guard let data = try? Self.encoder.encode(entry) else { return }
        var line = data
        line.append(0x0A) // 换行
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            try? handle.write(contentsOf: line)
            try? handle.close()
        } else {
            try? line.write(to: logURL)
        }
    }

    /// 超过 512KB：把当前内容尾部 256KB 写入 `.1`，主文件清空后继续写。
    private func rotateIfNeeded() {
        let attrs = try? FileManager.default.attributesOfItem(atPath: logURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > maxBytes else { return }
        if let data = try? Data(contentsOf: logURL) {
            let keepCount = Int(maxBytes / 2)
            let tail = keepCount < data.count ? data.suffix(keepCount) : data
            try? tail.write(to: rotatedURL)
        }
        try? Data().write(to: logURL)
    }
}
