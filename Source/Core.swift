import Foundation
import Darwin

struct ToolError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct CommandResult { let status: Int32; let output: String; let error: String }

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ value: Data) { lock.lock(); defer { lock.unlock() }; data = value }
    func string() -> String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}

// 所有命令均使用固定可执行文件与独立参数，不经过 shell。
func runCommand(_ path: String, _ arguments: [String], timeout: TimeInterval = 5) throws -> CommandResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
    let output = Pipe(), error = Pipe()
    process.standardOutput = output; process.standardError = error
    try process.run()
    let group = DispatchGroup(), out = DataBox(), err = DataBox()
    group.enter()
    DispatchQueue.global().async { out.set(output.fileHandleForReading.readDataToEndOfFile()); group.leave() }
    group.enter()
    DispatchQueue.global().async { err.set(error.fileHandleForReading.readDataToEndOfFile()); group.leave() }
    group.enter()
    DispatchQueue.global().async { process.waitUntilExit(); group.leave() }
    if group.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        if group.wait(timeout: .now() + 0.5) == .timedOut { Darwin.kill(process.processIdentifier, SIGKILL) }
        throw ToolError(message: "读取进程信息超时，请稍后重试。")
    }
    return CommandResult(status: process.terminationStatus, output: out.string(), error: err.string().trimmingCharacters(in: .whitespacesAndNewlines))
}

struct ProcessIdentity: Equatable, Codable, Sendable {
    let pid: Int32
    let uid: UInt32
    let seconds: UInt64
    let microseconds: UInt64
    static func read(_ pid: Int32) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return ProcessIdentity(pid: pid, uid: info.pbi_uid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}

struct Listener: Identifiable, Codable, Sendable {
    let pid: Int32
    let command: String
    let port: Int
    var addresses: [String]
    var identity: ProcessIdentity?
    var id: String { "\(pid):\(identity?.seconds ?? 0):\(identity?.microseconds ?? 0):\(port)" }
    var external: Bool { addresses.contains { !Self.isLoopback($0) } }
    static func isLoopback(_ address: String) -> Bool {
        guard let colon = address.lastIndex(of: ":") else { return false }
        let host = String(address[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        return host.hasPrefix("127.") || host == "::1" || host.hasPrefix("::ffff:127.")
    }
    func matches(_ search: String) -> Bool {
        search.isEmpty || "\(port) \(pid) \(command) \(addresses.joined(separator: " "))".localizedCaseInsensitiveContains(search)
    }
}

struct ScanResult: Sendable { let listeners: [Listener]; let warning: String? }

enum Scanner {
    static func parse(_ text: String) -> [Listener] {
        var pid: Int32 = 0, command = "未知进程"
        var rows: [String: Listener] = [:]
        for line in text.split(separator: "\n") {
            guard let field = line.first else { continue }
            let value = String(line.dropFirst())
            switch field {
            case "p": pid = Int32(value) ?? 0; command = "未知进程"
            case "c": command = value
            case "n":
                guard pid > 0, let colon = value.lastIndex(of: ":"),
                      let port = Int(value[value.index(after: colon)...]), (1...65535).contains(port) else { continue }
                let key = "\(pid):\(port)"
                if var row = rows[key] {
                    if !row.addresses.contains(value) { row.addresses.append(value); rows[key] = row }
                } else {
                    rows[key] = Listener(pid: pid, command: command, port: port, addresses: [value])
                }
            default: break
            }
        }
        return rows.values.sorted { $0.port == $1.port ? $0.pid < $1.pid : $0.port < $1.port }
    }
    static func scan() throws -> ScanResult {
        let result = try runCommand("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpcfn"])
        // lsof 在没有匹配记录时返回 1；有诊断输出则必须展示。
        guard result.status == 0 || (result.status == 1 && result.output.isEmpty && result.error.isEmpty) else {
            throw ToolError(message: "扫描失败（\(result.status)）：\(result.error.isEmpty ? "lsof 未正常完成" : result.error)")
        }
        var identities: [Int32: ProcessIdentity] = [:]
        let rows = parse(result.output).map { row in
            var row = row
            if identities[row.pid] == nil { identities[row.pid] = ProcessIdentity.read(row.pid) }
            row.identity = identities[row.pid]
            return row
        }
        return ScanResult(listeners: rows, warning: result.error.isEmpty ? nil : result.error)
    }
}

struct ProcessDetails: Sendable {
    let executable: String
    let directory: String?
    let arguments: String
    let warning: String?
    static func load(_ row: Listener) throws -> ProcessDetails {
        guard let identity = row.identity, ProcessIdentity.read(row.pid) == identity else {
            throw ToolError(message: "进程已退出或 PID 已被复用，请返回列表刷新。")
        }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(row.pid, &buffer, UInt32(buffer.count))
        let executable = length > 0 ? String(cString: buffer) : "无法读取（权限不足或进程已退出）"
        let cwd = try runCommand("/usr/sbin/lsof", ["-a", "-p", String(row.pid), "-d", "cwd", "-Fn"])
        let directory = cwd.output.split(separator: "\n").first(where: { $0.first == "n" }).map { String($0.dropFirst()) }
        let args = try runCommand("/bin/ps", ["-p", String(row.pid), "-o", "command="])
        guard ProcessIdentity.read(row.pid) == identity else { throw ToolError(message: "进程信息已变化，请重新选择。") }
        var warnings: [String] = []
        if directory == nil { warnings.append("工作目录不可用：\(cwd.error.isEmpty ? "权限不足或进程已退出" : cwd.error)") }
        if !cwd.error.isEmpty && directory != nil { warnings.append(cwd.error) }
        if args.status != 0 || args.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { warnings.append("启动命令不可用：\(args.error.isEmpty ? "进程已退出或权限不足" : args.error)") }
        return ProcessDetails(executable: executable, directory: directory,
            arguments: args.output.trimmingCharacters(in: .whitespacesAndNewlines), warning: warnings.isEmpty ? nil : warnings.joined(separator: "\n"))
    }
}

enum ProcessControl {
    static func terminate(_ row: Listener) throws {
        guard row.pid > 1, row.pid != getpid(), let identity = row.identity,
              identity.uid == getuid(), ProcessIdentity.read(row.pid) == identity else {
            throw ToolError(message: "无法结束：进程已变化，或不属于当前用户。请刷新列表。")
        }
        // 确认后再次检查当前监听关系，降低旧列表误操作的风险。
        let current = try Scanner.scan()
        guard current.listeners.contains(where: { $0.pid == row.pid && $0.port == row.port && $0.identity == identity }),
              ProcessIdentity.read(row.pid) == identity else {
            throw ToolError(message: "该进程已不再监听此端口，请刷新列表。")
        }
        guard Darwin.kill(row.pid, SIGTERM) == 0 else {
            let reason = String(cString: strerror(errno))
            throw ToolError(message: "结束进程失败：\(reason)")
        }
    }
}
