import Foundation
import JavaScriptCore
import CryptoKit

enum SpiderError: LocalizedError {
    case loadFailed(String)
    case callFailed(String)
    case serverScript(String)

    var errorDescription: String? {
        switch self {
        case .loadFailed(let m): return "加载爬虫失败：\(m)"
        case .callFailed(let m): return "调用爬虫失败：\(m)"
        case .serverScript(let m): return "该脚本不是客户端爬虫：\(m)"
        }
    }
}

// 用 iOS 原生 JavaScriptCore 运行标准 CatVod / drpy 猫源爬虫脚本。
// 宿主向 JS 环境注入：print / request(同步) / fetch / base64 / md5 等宿主函数。
final class JSSpiderEngine {
    private let context: JSContext
    private let queue = DispatchQueue(label: "catflix.spider.js")
    private var methods = Set<String>()

    init(jsCode: String) throws {
        guard let ctx = JSContext() else {
            throw SpiderError.loadFailed("无法创建 JSContext")
        }
        context = ctx
        context.exceptionHandler = { _, exc in
            if let e = exc {
                let line = e.objectForKeyedSubscript("line")?.toInt32() ?? 0
                print("[spider JS 异常] \(e) @line \(line)")
            }
        }
        installHostAPI()

        let wrapper = """
        (function(){
        \(jsCode)
        if (typeof module !== 'undefined' && module.exports) { return module.exports; }
        if (typeof spider !== 'undefined') { return spider; }
        if (typeof __spider !== 'undefined') { return __spider; }
        return null;
        })();
        """
        var captured: JSValue?
        queue.sync { captured = context.evaluateScript(wrapper) }
        guard let spider = captured, !spider.isNull, !spider.isUndefined else {
            throw SpiderError.loadFailed("未找到导出的 spider（需要 module.exports 或全局 spider）")
        }
        context.setObject(spider, forKeyedSubscript: "spider" as NSString)
        for name in ["homeContent", "categoryContent", "detailContent",
                     "searchContent", "playerContent"] {
            if let fn = spider.objectForKeyedSubscript(name),
               !fn.isUndefined, !fn.isNull {
                methods.insert(name)
            }
        }

        // 诊断：脚本导出了对象，却没有任何 spider 接口，且带 start/stop —— 典型的 Node 服务端程序
        // （如 kstore 那种把整个后端打包成 index.js 的源），手机 JS 引擎无法当爬虫执行。
        if methods.isEmpty {
            let hasStart = spider.objectForKeyedSubscript("start")?.isObject ?? false
            let hasStop = spider.objectForKeyedSubscript("stop")?.isObject ?? false
            if hasStart && hasStop {
                throw SpiderError.serverScript(
                    "这是 Node.js 服务端程序（导出 start/stop），不是 CatVod 爬虫脚本。" +
                    "它需要部署在服务器上运行，无法在 App 内执行。请换用正规 spider 脚本（含 homeContent/searchContent）。"
                )
            }
            throw SpiderError.loadFailed("脚本未导出任何 spider 接口（homeContent/searchContent/detailContent/playerContent）")
        }
    }

    func hasMethod(_ name: String) -> Bool { methods.contains(name) }

    // MARK: - 宿主 API
    private func installHostAPI() {
        let printFn: @convention(block) (String) -> Void = { msg in
            print("[spider] \(msg)")
        }
        context.setObject(printFn, forKeyedSubscript: "print" as NSString)

        let requestFn: @convention(block) (String, JSValue) -> JSValue = { [weak self] url, opts in
            return self?.nativeRequest(url: url, opts: opts) ?? JSValue(nullIn: self?.context)
        }
        context.setObject(requestFn, forKeyedSubscript: "request" as NSString)

        let fetchJS = """
        function fetch(url, options){
          options = options || {};
          return new Promise(function(resolve, reject){
            try {
              var r = request(url, options || {});
              var body = (r && r.body) ? r.body : "";
              var status = (r && r.code) ? r.code : 200;
              resolve({
                ok: status >= 200 && status < 300,
                status: status,
                text: function(){ return Promise.resolve(body); },
                json: function(){ return Promise.resolve(JSON.parse(body)); }
              });
            } catch(e){ reject(e); }
          });
        }
        """
        context.evaluateScript(fetchJS)

        let b64enc: @convention(block) (String) -> String = { s in
            Data(s.utf8).base64EncodedString()
        }
        let b64dec: @convention(block) (String) -> String = { s in
            guard let d = Data(base64Encoded: s) else { return "" }
            return String(data: d, encoding: .utf8) ?? ""
        }
        context.setObject(b64enc, forKeyedSubscript: "base64Encode" as NSString)
        context.setObject(b64dec, forKeyedSubscript: "base64Decode" as NSString)

        let md5fn: @convention(block) (String) -> String = { s in
            guard let d = s.data(using: .utf8) else { return "" }
            return Insecure.MD5.hash(data: d).map { String(format: "%02x", $0) }.joined()
        }
        context.setObject(md5fn, forKeyedSubscript: "md5" as NSString)

        // console.log -> print（不少脚本用 console.log 调试）
        let console = JSValue(newObjectIn: context)
        console?.setObject(printFn, forKeyedSubscript: "log" as NSString)
        context.setObject(console, forKeyedSubscript: "console" as NSString)

        // 同步版 setTimeout / clearTimeout：爬虫接口需同步返回结果，
        // 这里立即执行回调（忽略延时）以保证脚本流程不被打断。
        let setTimeoutFn: @convention(block) (JSValue, Double) -> JSValue = { [weak self] fn, _ in
            if fn.isObject { _ = fn.call(withArguments: []) }
            return JSValue(nullIn: self?.context)
        }
        context.setObject(setTimeoutFn, forKeyedSubscript: "setTimeout" as NSString)
        let noop: @convention(block) (JSValue) -> Void = { _ in }
        context.setObject(noop, forKeyedSubscript: "clearTimeout" as NSString)
        context.setObject(noop, forKeyedSubscript: "clearInterval" as NSString)
    }

    private func nativeRequest(url: String, opts: JSValue) -> JSValue {
        let method = opts.objectForKeyedSubscript("method")?.toString() ?? "GET"
        var headers: [String: String] = [:]
        if let h = opts.objectForKeyedSubscript("headers"), !h.isUndefined, !h.isNull,
           let dict = h.toDictionary() as? [String: Any] {
            for (k, v) in dict { headers[k] = "\(v)" }
        }
        var bodyData: Data?
        if let data = opts.objectForKeyedSubscript("data"), !data.isUndefined, !data.isNull {
            if data.isObject {
                if let s = context.evaluateScript("JSON.stringify")?
                    .call(withArguments: [data])?.toString() {
                    bodyData = s.data(using: .utf8)
                }
            } else if let s = data.toString() {
                bodyData = s.data(using: .utf8)
            }
        }

        let sem = DispatchSemaphore(value: 0)
        var result: [String: Any] = ["body": "", "code": 0, "headers": [:]]
        guard let u = URL(string: url) else { sem.signal(); return bridge(result) }

        // 使用 NSMutableURLRequest（Objective-C 属性）而不是 Swift URLRequest 结构体，
        // 避免引入 iOS 16 才有的 Swift Foundation 符号（URLRequest.httpMethod 等）。
        let r = NSMutableURLRequest(url: u)
        r.httpMethod = method
        r.timeoutInterval = 30
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if let bd = bodyData { r.httpBody = bd }

        let task = URLSession.shared.dataTask(with: r as URLRequest) { data, resp, _ in
            var code = 0
            var hdrs: [String: String] = [:]
            if let http = resp as? HTTPURLResponse {
                code = http.statusCode
                for (k, v) in http.allHeaderFields { hdrs["\(k)"] = "\(v)" }
            }
            let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            result = ["body": body, "code": code, "headers": hdrs]
            sem.signal()
        }
        task.resume()
        sem.wait()
        return bridge(result)
    }

    private func bridge(_ dict: [String: Any]) -> JSValue {
        return JSValue(object: dict, in: context) ?? JSValue(nullIn: context)
    }

    private func call(_ name: String, args: [Any]) throws -> JSValue {
        guard methods.contains(name) else {
            throw SpiderError.callFailed("spider 未实现 \(name)")
        }
        guard let spider = context.objectForKeyedSubscript("spider"),
              let fn = spider.objectForKeyedSubscript(name), !fn.isUndefined else {
            throw SpiderError.callFailed("\(name) 不可调用")
        }
        var result: JSValue?
        queue.sync { result = fn.call(withArguments: args) }
        guard let r = result, !r.isNull, !r.isUndefined else {
            throw SpiderError.callFailed("\(name) 返回空")
        }
        return r
    }

    // MARK: - 高层接口（返回 JSON 字符串）
    func home() throws -> String { try call("homeContent", args: []).toString() ?? "{}" }

    func category(tid: String, page: Int) throws -> String {
        try call("categoryContent", args: [tid, page, "", [:]]).toString() ?? "{}"
    }

    func search(keyword: String) throws -> String {
        try call("searchContent", args: [keyword]).toString() ?? "{}"
    }

    func detail(ids: String) throws -> String {
        try call("detailContent", args: [ids]).toString() ?? "{}"
    }

    func play(flag: String, id: String) throws -> String {
        try call("playerContent", args: [flag, id, ""]).toString() ?? "{}"
    }
}
