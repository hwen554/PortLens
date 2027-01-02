import Foundation
import Darwin
import Network

struct ServiceInfo: Sendable {
    var name: String
    var subtitle: String
    var applicationPath: String?
    var isRedis = false
    var note: String?
    var projectPaths: [String] = []
    var automaticProject: ProjectMatch?
    var projectNote = "正在识别项目归属…"
    var redisConfigPath: String?
    var runtime: ServiceRuntime?

    func matches(_ query: String) -> Bool {
        let alias = name == "Visual Studio Code" ? "VS Code vscode" : ""
        return "\(name) \(subtitle) \(alias)".localizedCaseInsensitiveContains(query)
    }

    static func identify(_ row: Listener) -> ServiceInfo {
        var result = ServiceInfo(name: row.command, subtitle: "应用归属待识别", runtime: ServiceRuntime.process(row.identity))
        guard let identity = row.identity, ProcessIdentity.read(row.pid) == identity else {
            result.note = "无法确认当前进程身份，请刷新后重试。"
            result.projectNote = result.note!
            return result
        }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(row.pid, &buffer, UInt32(buffer.count)) > 0 else {
            result.note = "无法读取程序路径，应用归属暂未识别。"
            result.projectNote = result.note!
            return result
        }
        let path = String(cString: buffer)
        guard ProcessIdentity.read(row.pid) == identity else {
            result.note = "进程信息已变化，请刷新后重试。"
            result.projectNote = result.note!
            return result
        }
        result.applicationPath = applicationPath(for: path)
        result.subtitle = "后台进程"
        result.note = "未识别到所属应用，保留原始进程名。程序路径：\(path)"
        if let applicationPath = result.applicationPath, let bundle = Bundle(path: applicationPath) {
            let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
                ?? URL(fileURLWithPath: applicationPath).deletingPathExtension().lastPathComponent
            result.name = bundle.bundleIdentifier == "com.microsoft.VSCode" ? "Visual Studio Code" : name
            result.subtitle = name.caseInsensitiveCompare(row.command) == .orderedSame ? "" : row.command
            result.note = "根据程序所在的应用识别：\(applicationPath)"
        }
        let executable = URL(fileURLWithPath: path).lastPathComponent
        result.isRedis = executable == "redis-server" || executable == "redis-sentinel"
        if result.isRedis {
            result.name = "Redis"
            result.subtitle = "正在识别模式…"
            result.note = "根据可执行文件识别：\(path)"
        }
        let context = ProjectResolver.context(pid: row.pid, executable: path, application: result.applicationPath != nil)
        guard ProcessIdentity.read(row.pid) == identity else {
            result.projectNote = "进程已变化，项目归属待确认。"
            return result
        }
        result.projectPaths = context.paths
        result.projectNote = context.note
        result.resolveProject()
        return result
    }

    mutating func resolveProject() {
        let paths = (redisConfigPath.map { [$0] } ?? []) + projectPaths
        automaticProject = ProjectResolver.automatic(paths: paths, application: applicationPath != nil)
    }

    var allProjectPaths: [String] { (redisConfigPath.map { [$0] } ?? []) + projectPaths }

    // 从外层应用归属识别嵌套 Helper，避免把 Code Helper 当作独立应用。
    static func applicationPath(for executable: String) -> String? {
        var url = URL(fileURLWithPath: executable).deletingLastPathComponent()
        var application: String?
        while url.path != "/" {
            if url.pathExtension.lowercased() == "app" { application = url.path }
            url.deleteLastPathComponent()
        }
        return application
    }

    static func redisFields(_ info: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in info.components(separatedBy: .newlines) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            fields[String(line[..<colon])] = String(line[line.index(after: colon)...])
        }
        return fields
    }

    static func redisDescription(_ info: String) throws -> (subtitle: String, note: String?) {
        let fields = redisFields(info)
        let mode: String
        switch fields["redis_mode"] {
        case "standalone": mode = "普通模式"
        case "cluster": mode = "集群节点"
        case "sentinel": return ("哨兵服务", "运行模式由 Redis INFO 返回。")
        default: throw ToolError(message: "Redis 未返回可识别的运行模式。")
        }
        let role: String?
        switch fields["role"] {
        case "master": role = "主节点"
        case "slave", "replica": role = "副本"
        default: role = nil
        }
        var note = "运行模式由 Redis INFO 返回。"
        if fields["redis_mode"] == "standalone" { note += "哨兵管理关系尚未确认。" }
        if role == nil { note += "当前角色信息不可用。" }
        return (mode + (role.map { " · \($0)" } ?? ""), note)
    }
}

enum RedisProbe {
    static func describe(_ row: Listener, service: ServiceInfo) async -> ServiceInfo {
        var result = service
        guard let identity = row.identity, ProcessIdentity.read(row.pid) == identity else {
            result.subtitle = "模式暂未识别"
            result.note = "进程已变化，请刷新后重试。"
            return result
        }
        guard let address = row.addresses.first, let colon = address.lastIndex(of: ":") else {
            result.subtitle = "模式暂未识别"
            result.note = "没有可查询的监听地址。"
            return result
        }
        var host = String(address[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "*" || host == "0.0.0.0" { host = "127.0.0.1" }
        if host == "::" { host = "::1" }
        do {
            let response = try await RedisInfoRequest(host: host, port: row.port).run()
            guard ProcessIdentity.read(row.pid) == identity else { throw ToolError(message: "进程已变化，请刷新后重试。") }
            let fields = ServiceInfo.redisFields(response)
            guard fields["process_id"] == String(row.pid) else { throw ToolError(message: "Redis 返回的进程身份不匹配，请刷新后重试。") }
            result.runtime = ServiceRuntime.redis(fields["uptime_in_seconds"]) ?? ServiceRuntime.process(row.identity)
            if result.runtime?.source != "Redis 服务启动时间" {
                result.runtime?.note = "Redis 未返回有效运行时间，已按进程启动时间计算。"
            }
            if let config = fields["config_file"], config.hasPrefix("/") {
                result.redisConfigPath = URL(fileURLWithPath: config).standardizedFileURL.resolvingSymlinksInPath().path
            }
            result.resolveProject()
            let description = try ServiceInfo.redisDescription(response)
            result.subtitle = description.subtitle
            result.note = description.note
        } catch {
            result.subtitle = error.localizedDescription.contains("认证") ? "需要认证" : "模式暂未识别"
            result.note = error.localizedDescription
            if result.runtime?.source != "Redis 服务启动时间" {
                result.runtime?.note = "Redis 运行时间读取失败，已按进程启动时间计算。\(error.localizedDescription)"
            }
        }
        return result
    }
}

// 只对已识别的 Redis 发送两条 INFO 命令，限定响应长度和总耗时。
final class RedisInfoRequest: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "PortLens.RedisInfo")
    private var continuation: CheckedContinuation<String, Error>?
    private var timeout: DispatchWorkItem?
    private var data = Data()

    init(host: String, port: Int) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
    }

    func run() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.continuation = continuation
                let timeout = DispatchWorkItem { self.finish(.failure(ToolError(message: "Redis 模式查询超时，请稍后刷新。"))) }
                self.timeout = timeout
                self.queue.asyncAfter(deadline: .now() + 1.5, execute: timeout)
                self.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        self.connection.send(content: Data("INFO server\r\nINFO replication\r\n".utf8), completion: .contentProcessed { error in
                            if let error { self.finish(.failure(error)) }
                            else { self.receive() }
                        })
                    case .failed(let error): self.finish(.failure(error))
                    default: break
                    }
                }
                self.connection.start(queue: self.queue)
            }
        }
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32768) { content, _, complete, error in
            if let content { self.data.append(content) }
            do {
                if let result = try Self.decode(self.data) { self.finish(.success(result)); return }
                if let error { throw error }
                if complete { throw ToolError(message: "Redis 在返回完整信息前关闭了连接。") }
                self.receive()
            } catch { self.finish(.failure(error)) }
        }
    }

    // 使用完整的 RESP 边界，兼容分包响应；错误不会伪装成普通模式。
    static func decode(_ data: Data) throws -> String? {
        guard data.count <= 262144 else { throw ToolError(message: "Redis 响应超过模式查询的大小限制。") }
        var offset = 0
        var result = ""
        for _ in 0..<2 {
            guard let end = data.range(of: Data([13, 10]), in: offset..<data.count) else { return nil }
            let header = String(decoding: data[offset..<end.lowerBound], as: UTF8.self)
            if header.hasPrefix("-") {
                if header.contains("NOAUTH") || header.contains("WRONGPASS") { throw ToolError(message: "Redis 需要认证，暂时无法读取运行模式。") }
                if header.contains("NOPERM") { throw ToolError(message: "Redis 当前账号无权读取 INFO，模式暂未识别。") }
                throw ToolError(message: "Redis 模式查询失败：\(header.dropFirst())")
            }
            guard header.hasPrefix("$"), let length = Int(header.dropFirst()), (0...262144).contains(length) else {
                throw ToolError(message: "Redis 模式查询返回了无法识别的响应。")
            }
            let start = end.upperBound, finish = start + length
            guard data.count >= finish + 2 else { return nil }
            guard data[finish] == 13, data[finish + 1] == 10 else { throw ToolError(message: "Redis 响应边界不完整。") }
            result += String(decoding: data[start..<finish], as: UTF8.self) + "\n"
            offset = finish + 2
        }
        return result
    }

    private func finish(_ result: Result<String, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(with: result)
    }
}
