import Foundation
import Darwin

struct ProjectMatch: Equatable, Sendable {
    let root: String
    let name: String
    let reason: String
    var manual = false
}

struct ProjectRule: Codable, Equatable, Sendable {
    let root: String
    let name: String
}

enum ProjectRules {
    static var fileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/PortLens/projects.json")
    }
    static func load(from url: URL) throws -> [ProjectRule] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let rules = try JSONDecoder().decode([ProjectRule].self, from: Data(contentsOf: url))
        guard rules.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && $0.name.count <= 40 && !$0.name.contains(where: \.isNewline)
            && $0.root.hasPrefix("/") && !ProjectResolver.isBroadDirectory($0.root)
            && $0.root == URL(fileURLWithPath: $0.root).standardizedFileURL.path }),
              Set(rules.map(\.root)).count == rules.count else {
            throw ToolError(message: "项目归属文件包含无效或重复规则：\(url.path)")
        }
        return rules
    }
    static func save(_ rules: [ProjectRule], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(rules)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
    static func match(paths: [String], rules: [ProjectRule]) -> ProjectMatch? {
        // 最具体的目录优先，按路径边界匹配，避免把 peis-old 归到 peis。
        guard let rule = rules.sorted(by: { $0.root.count > $1.root.count }).first(where: { rule in
            paths.contains { $0 == rule.root || $0.hasPrefix(rule.root + "/") }
        }) else { return nil }
        return ProjectMatch(root: rule.root, name: rule.name, reason: "手动指定，匹配目录：\(rule.root)", manual: true)
    }
    static func validated(name: String, root: String) throws -> ProjectRule {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 40, !name.contains(where: \.isNewline) else {
            throw ToolError(message: "项目名称需要为 1–40 个字符，且不能换行。")
        }
        let expanded = (root.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { throw ToolError(message: "请选择或输入完整的目录路径。") }
        let path = URL(fileURLWithPath: expanded).standardizedFileURL.resolvingSymlinksInPath().path
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ToolError(message: "目录不存在或不可读取：\(path)")
        }
        guard !ProjectResolver.isBroadDirectory(path) else { throw ToolError(message: "目录范围过大，请选择这个项目或服务专用的目录。") }
        return ProjectRule(root: path, name: name)
    }
}

enum ProjectResolver {
    static let markers = [".git", "package.json", "pyproject.toml", "go.mod", "Cargo.toml", "pom.xml", "composer.json", "Package.swift", "settings.gradle", "settings.gradle.kts"]
    static func isBroadDirectory(_ path: String) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/", "/Users", "/Applications", "/System", "/Library", "/usr", "/usr/local", "/opt", "/opt/homebrew", home,
                home + "/Desktop", home + "/Documents", home + "/Library", home + "/Library/Application Support", home + "/.local/share"].contains(path)
    }
    static func automatic(paths: [String], application: Bool) -> ProjectMatch? {
        // 应用 Helper 保留应用归属；不以编辑器所在目录推断用户项目。
        guard !application else { return nil }
        for path in paths {
            if let root = projectRoot(path) {
                return ProjectMatch(root: root, name: URL(fileURLWithPath: root).lastPathComponent,
                                    reason: "根据项目标记与进程路径识别：\(root)")
            }
        }
        return nil
    }
    static func projectRoot(_ path: String, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String? {
        guard path.hasPrefix("/"), !path.contains(".app/") else { return nil }
        var url = URL(fileURLWithPath: path).standardizedFileURL
        // 从依赖路径回到宿主项目，避免识别成 node_modules 中的包。
        let parts = url.pathComponents
        if let index = parts.firstIndex(where: { ["node_modules", ".venv", "venv", "Pods"].contains($0) }) {
            url = URL(fileURLWithPath: NSString.path(withComponents: Array(parts.prefix(index))))
        }
        for _ in 0..<16 {
            if isBroadDirectory(url.path) { return nil }
            if markers.contains(where: { exists(url.appendingPathComponent($0).path) }) { return url.path }
            let parent = url.deletingLastPathComponent()
            guard parent.path != url.path else { return nil }
            url = parent
        }
        return nil
    }
    static func context(pid: Int32, executable: String, application: Bool) -> (paths: [String], note: String) {
        var paths: [String] = []
        var diagnostics: [String] = []
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        if proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size {
            let cwd = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            if cwd.hasPrefix("/") { paths.append(cwd) }
        } else { diagnostics.append("工作目录不可读取") }
        if !application, automatic(paths: paths, application: false) == nil {
            do { paths += try argumentPaths(pid: pid, directory: paths.first) }
            catch { diagnostics.append(error.localizedDescription) }
        }
        paths.append(executable)
        var seen = Set<String>()
        paths = paths.map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }.filter { seen.insert($0).inserted }
        return (paths, diagnostics.isEmpty ? "未找到明确的项目目录，可手动指定归属。" : diagnostics.joined(separator: "；") + "。可手动指定归属。")
    }
    private static func argumentPaths(pid: Int32, directory: String?) throws -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 1048576 else {
            throw ToolError(message: "启动路径不可读取")
        }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { throw ToolError(message: "启动路径不可读取") }
        bytes = Array(bytes.prefix(size))
        let argc = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argc > 0, argc <= 16384 else { throw ToolError(message: "启动参数格式不可识别") }
        var index = MemoryLayout<Int32>.size
        while index < bytes.count && bytes[index] != 0 { index += 1 }
        while index < bytes.count && bytes[index] == 0 { index += 1 }
        var paths: [String] = []
        // 仅遍历 argc 个参数，不读取参数之后的环境变量。
        for _ in 0..<argc {
            let start = index
            while index < bytes.count && bytes[index] != 0 { index += 1 }
            guard index < bytes.count else { throw ToolError(message: "启动参数已变化，请刷新重试") }
            let argument = String(decoding: bytes[start..<index], as: UTF8.self)
            index += 1
            let value = argument.hasPrefix("-") ? argument.split(separator: "=", maxSplits: 1).dropFirst().first.map(String.init) : argument
            guard let value, !value.isEmpty, !value.contains("://") else { continue }
            let candidate: String
            if value.hasPrefix("/") { candidate = value }
            else if let directory, ["js", "mjs", "cjs", "ts", "py", "rb", "jar", "conf", "json", "toml", "yaml", "yml"].contains((value as NSString).pathExtension) {
                candidate = URL(fileURLWithPath: directory).appendingPathComponent(value).path
            } else { continue }
            if FileManager.default.fileExists(atPath: candidate) { paths.append(candidate) }
        }
        return paths
    }
}

struct ServiceRuntime: Sendable {
    let startedAt: Date
    let source: String
    var note: String?

    static func process(_ identity: ProcessIdentity?, now: Date = Date()) -> ServiceRuntime? {
        guard let identity, identity.seconds > 0 else { return nil }
        let start = Date(timeIntervalSince1970: Double(identity.seconds) + Double(identity.microseconds) / 1_000_000)
        guard start <= now else { return nil }
        return ServiceRuntime(startedAt: start, source: "进程启动时间")
    }
    static func redis(_ value: String?, now: Date = Date()) -> ServiceRuntime? {
        guard let value, let seconds = UInt64(value), Double(seconds) <= now.timeIntervalSince1970 else { return nil }
        return ServiceRuntime(startedAt: now.addingTimeInterval(-Double(seconds)), source: "Redis 服务启动时间")
    }
    func label(at now: Date) -> String {
        let elapsed = now.timeIntervalSince(startedAt)
        guard elapsed >= 0, elapsed.isFinite else { return "时间待确认" }
        let minutes = Int(elapsed / 60)
        if minutes < 1 { return "已运行 不足1分" }
        if minutes < 60 { return "已运行 \(minutes)分" }
        if minutes < 1440 { return "已运行 \(minutes / 60)小时" + (minutes % 60 > 0 ? "\(minutes % 60)分" : "") }
        return "已运行 \(minutes / 1440)天" + (minutes % 1440 / 60 > 0 ? "\(minutes % 1440 / 60)小时" : "")
    }
    var help: String {
        "\(source)：\(startedAt.formatted(date: .numeric, time: .standard))。不代表端口开始监听的准确时间。" + (note.map { "\n" + $0 } ?? "")
    }
}

struct ListenerGroup: Identifiable {
    let id: String
    let name: String
    let root: String?
    var rows: [Listener]
}
