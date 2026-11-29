import Foundation
import Darwin

// MARK: - 崩溃报告数据

struct CrashReport {
    var timestamp: Date
    var kind: String
    var reason: String
    var backtrace: String
    var lastScreen: String
    var lastOperation: String
}

// MARK: - async-signal-safe 全局状态
//
// 以下全局变量全部在 install() 里、安装信号处理器「之前」完成分配与初始化，
// 保证信号/Mach 回调访问时不会触发 Swift 的 lazy 初始化（swift_once 加锁）。
// 回调内严禁：Foundation、ObjC、malloc、锁、Swift 数组/字符串分配 —— 只做
// 预开 fd 上的 write() + 静态缓冲里的手工整数/十六进制转换 + backtrace 原始地址。

private let kBufferCap = 8192
private let kOpCap = 1024
private let kFrameCount = 32

private var abuf: UnsafeMutablePointer<CChar>?
private var abufUsed = 0
private var lastOpBuf: UnsafeMutablePointer<CChar>?
private var frameBuf: UnsafeMutablePointer<UnsafeMutableRawPointer?>?
private var crashFD: Int32 = -1
private var crashHandled: Int32 = 0

// MARK: - 静态缓冲写入原语（全部 @inline(__always)，无分配）

@inline(__always)
private func asyncWrite(_ fd: Int32, _ bytes: UnsafePointer<CChar>, _ len: Int) {
    var remaining = len
    var ptr = bytes
    while remaining > 0 {
        let n = write(fd, ptr, remaining)
        if n <= 0 {
            if n < 0 && errno == EINTR { continue }
            break
        }
        ptr = ptr.advanced(by: n)
        remaining -= n
    }
}

@inline(__always)
private func aReset() { abufUsed = 0 }

@inline(__always)
private func aByte(_ c: CChar) {
    guard let buf = abuf, abufUsed < kBufferCap - 1 else { return }
    buf[abufUsed] = c
    abufUsed += 1
}

/// 写入编译期静态文本（不分配内存）。
@inline(__always)
private func aText(_ s: StaticString) {
    s.withUTF8Buffer { bytes in
        var i = 0
        while i < bytes.count {
            aByte(CChar(bitPattern: bytes[i]))
            i += 1
        }
    }
}

/// 逐字节拷贝 C 字符串（上限保护，避免畸形长串撑爆缓冲）。
@inline(__always)
private func aRaw(_ p: UnsafePointer<CChar>?) {
    guard let p = p else { return }
    var i = 0
    while p[i] != 0 && i < 4096 {
        aByte(p[i])
        i += 1
    }
}

/// 十进制（在静态缓冲尾部的工作区反向生成，再拷到写入游标）。
@inline(__always)
private func aDec(_ value: UInt64) {
    guard let buf = abuf else { return }
    let workStart = kBufferCap - 32
    let end = kBufferCap - 2
    var v = value
    let wasZero = value == 0
    var cur = end
    if wasZero {
        buf[cur] = 48
    } else {
        while v > 0 && cur > workStart {
            buf[cur] = CChar(48 + Int(v % 10))
            v /= 10
            cur -= 1
        }
    }
    let start = wasZero ? cur : cur + 1
    var i = start
    while i <= end {
        aByte(buf[i])
        i += 1
    }
}

/// 十六进制地址（纯整数运算，无格式化函数）。
@inline(__always)
private func aHex(_ value: UInt) {
    guard let buf = abuf else { return }
    let workStart = kBufferCap - 32
    let end = kBufferCap - 2
    var v = value
    let wasZero = value == 0
    var cur = end
    if wasZero {
        buf[cur] = 48
    } else {
        while v > 0 && cur > workStart {
            let d = Int(v & 0xF)
            buf[cur] = d < 10 ? CChar(48 + d) : CChar(87 + d)
            v >>= 4
            cur -= 1
        }
    }
    let start = wasZero ? cur : cur + 1
    var i = start
    while i <= end {
        aByte(buf[i])
        i += 1
    }
}

@inline(__always)
private func aFlush() {
    guard let buf = abuf, crashFD >= 0, abufUsed > 0 else {
        abufUsed = 0
        return
    }
    asyncWrite(crashFD, buf, abufUsed)
    abufUsed = 0
}

private func signalName(_ sig: Int32) -> StaticString {
    switch sig {
    case SIGABRT: return "SIGABRT"
    case SIGSEGV: return "SIGSEGV"
    case SIGBUS:  return "SIGBUS"
    case SIGFPE:  return "SIGFPE"
    case SIGILL:  return "SIGILL"
    case SIGPIPE: return "SIGPIPE"
    default:      return "SIGUNKNOWN"
    }
}

/// 信号回调主体：只做静态缓冲写入 + 预开 fd 落盘 + backtrace 原始地址。
@inline(__always)
private func writeSignalCrash(_ sig: Int32) {
    guard crashHandled == 0 else { return }
    crashHandled = 1

    aReset()
    aText("=== CATFLIX CRASH ===\nkind: signal\nreason: ")
    aText(signalName(sig))
    aText("(")
    aDec(UInt64(bitPattern: Int64(sig)))
    aText(")\ntime: ")
    aDec(UInt64(time(nil)))
    aText("\nop: ")
    aRaw(lastOpBuf)
    aText("\n")
    aFlush()

    if let fb = frameBuf {
        let n = backtrace(fb, Int32(kFrameCount))
        if n > 0 {
            aReset()
            var i = 0
            while i < Int(n) {
                aText("bt: 0x")
                if let p = fb[i] { aHex(UInt(bitPattern: p)) }
                aText("\n")
                i += 1
            }
            aFlush()
        }
    }

    aReset()
    aText("=== END ===\n")
    aFlush()
}

/// @convention(c) 不能捕获上下文，只能调用全局函数。
private let cfxSignalHandler: @convention(c) (Int32) -> Void = { sig in
    writeSignalCrash(sig)
}

// MARK: - CrashReporter 公共接口

enum CrashReporter {

    /// 在 didFinishLaunching 最早期调用。
    static func install() {
        initGlobalsIfNeeded()

        // 打开崩溃文件 fd（追加写）；路径一律用 NSSearchPathForDirectoriesInDomains。
        if crashFD < 0 {
            let base = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
                ?? FileManager.default.temporaryDirectory.path
            let path = (base as NSString).appendingPathComponent("catflix-crash.txt")
            crashFD = path.withCString { open($0, O_WRONLY | O_CREAT | O_APPEND, mode_t(0o644)) }
        }

        installExceptionHandler()

        // 6 类信号；signal() 底层即 sigaction，签名稳定、编译可靠。
        let signals: [Int32] = [SIGABRT, SIGSEGV, SIGBUS, SIGFPE, SIGILL, SIGPIPE]
        for sig in signals {
            _ = signal(sig, cfxSignalHandler)
        }
    }

    /// 由 AppLogger 在正常上下文更新「最后操作」，供崩溃时写入现场。
    static func setLastOperation(_ text: String) {
        guard let buf = lastOpBuf else { return }
        text.withCString { src in
            var i = 0
            while src[i] != 0 && i < kOpCap - 1 {
                buf[i] = src[i]
                i += 1
            }
            buf[i] = 0
        }
    }

    /// Mach 异常最简落盘入口（Q4：只落盘+去重，不做完整异常端口转发）。
    /// iOS 上 EXC_BAD_ACCESS 等 Mach 异常默认会转成 SIGSEGV/SIGBUS，已由信号路覆盖；
    /// 此函数保留为可选入口，供需要时接入，签名最小化以保证编译稳定。
    static func handleMach(excType: Int32, code: Int) {
        guard crashHandled == 0 else { return }
        crashHandled = 1
        aReset()
        aText("=== CATFLIX CRASH ===\nkind: mach\nexc: ")
        aDec(UInt64(bitPattern: Int64(excType)))
        aText("\ncode: ")
        aDec(UInt64(bitPattern: Int64(code)))
        aText("\ntime: ")
        aDec(UInt64(time(nil)))
        aText("\nop: ")
        aRaw(lastOpBuf)
        aText("\n=== END ===\n")
        aFlush()
    }

    static func hasPendingReport() -> Bool {
        FileManager.default.fileExists(atPath: crashFileURL().path)
    }

    static func lastReport() -> CrashReport? {
        guard let text = try? String(contentsOf: crashFileURL(), encoding: .utf8) else { return nil }
        let blocks = text.components(separatedBy: "=== CATFLIX CRASH ===")
        guard blocks.count > 1, let last = blocks.last,
              last.contains("=== END ===") else { return nil } // 半写文件直接忽略
        let body = last.components(separatedBy: "=== END ===").first ?? ""

        var kind = ""
        var reason = ""
        var operation = ""
        var frames: [String] = []
        var ts: TimeInterval = 0
        for rawLine in body.split(separator: "\n") {
            let line = String(rawLine)
            if line.hasPrefix("kind: ") { kind = String(line.dropFirst(6)) }
            else if line.hasPrefix("reason: ") { reason = String(line.dropFirst(8)) }
            else if line.hasPrefix("time: ") { ts = Double(String(line.dropFirst(6))) ?? 0 }
            else if line.hasPrefix("op: ") { operation = String(line.dropFirst(4)) }
            else if line.hasPrefix("bt: ") { frames.append(String(line.dropFirst(4))) }
        }

        return CrashReport(
            timestamp: ts > 0 ? Date(timeIntervalSince1970: ts) : Date(),
            kind: kind.isEmpty ? "未知" : kind,
            reason: reason,
            backtrace: frames.joined(separator: "\n"),
            lastScreen: WatchdogSnapshot.shared.snapshot().phase.rawValue,
            lastOperation: operation
        )
    }

    static func clearReport() {
        try? FileManager.default.removeItem(at: crashFileURL())
        crashHandled = 0
    }

    // MARK: - 内部

    private static func crashFileURL() -> URL {
        let base = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? FileManager.default.temporaryDirectory.path
        return URL(fileURLWithPath: base).appendingPathComponent("catflix-crash.txt")
    }

    private static func initGlobalsIfNeeded() {
        if abuf == nil {
            abuf = UnsafeMutablePointer<CChar>.allocate(capacity: kBufferCap)
            abuf?.initialize(repeating: 0, count: kBufferCap)
        }
        if lastOpBuf == nil {
            lastOpBuf = UnsafeMutablePointer<CChar>.allocate(capacity: kOpCap)
            lastOpBuf?.initialize(repeating: 0, count: kOpCap)
        }
        if frameBuf == nil {
            frameBuf = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: kFrameCount)
            frameBuf?.initialize(repeating: nil, count: kFrameCount)
        }
        abufUsed = 0
        crashHandled = 0
    }

    /// NSException 走符号化堆栈（callStackSymbols），在非信号上下文可用 Foundation。
    private static func installExceptionHandler() {
        NSSetUncaughtExceptionHandler { exception in
            guard crashHandled == 0 else { return }
            crashHandled = 1

            aReset()
            aText("=== CATFLIX CRASH ===\nkind: NSException\nreason: ")
            (exception.reason ?? "(none)").withCString { aRaw($0) }
            aText("\ntime: ")
            aDec(UInt64(time(nil)))
            aText("\nop: ")
            aRaw(lastOpBuf)
            aText("\n")
            aFlush()

            for line in exception.callStackSymbols {
                aReset()
                aText("bt: ")
                line.withCString { aRaw($0) }
                aText("\n")
                aFlush()
            }

            aReset()
            aText("=== END ===\n")
            aFlush()
        }
    }
}
