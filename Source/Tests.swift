import Foundation
import Darwin

func fixtureListener() throws -> Never {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ToolError(message: "测试 socket 创建失败") }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let result = withUnsafePointer(to: &address) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard result == 0, listen(fd, 1) == 0 else { throw ToolError(message: "测试监听创建失败") }
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let named = withUnsafeMutablePointer(to: &address) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
    }
    guard named == 0 else { throw ToolError(message: "测试端口读取失败") }
    print(UInt16(bigEndian: address.sin_port)); fflush(stdout)
    while true { sleep(1) }
}

func runTests() throws {
    var assertions = 0
    func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw ToolError(message: message) }
        assertions += 1
    }
    let text = "p123\ncnode\nf8\nn127.0.0.1:5173\nf9\nn[::1]:5173\nf10\nn127.0.0.1:5173\np456\ncserver\nf3\nn*:8080\nf4\nn[::]:8080\nf5\nn10.0.0.2:9000\np789\ncother\nf6\nn127.0.0.2:5173\nnmalformed\nn*:99999"
    let rows = Scanner.parse(text)
    try check(rows.count == 4, "同一进程与端口应合并，不同进程不得合并")
    try check(rows[0].port == 5173 && rows[0].addresses.count == 2, "IPv4/IPv6 地址应正确去重")
    try check(!rows[0].external && !rows[1].external, "127/8 与 ::1 应识别为本机")
    try check(rows[2].external && rows[3].external, "通配与具体网卡地址应标记为非回环")
    try check(Listener.isLoopback("[::ffff:127.0.0.1]:80"), "IPv4 映射地址判断失败")
    try check(rows[0].matches("NODE") && rows[0].matches("123") && !rows[0].matches("no-match"), "搜索规则失败")
    try check(Scanner.parse("").isEmpty, "空数据解析失败")
    // 新的展示识别必须保留真实归属和未确认状态，不能靠端口号推断部署。
    let helper = "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)"
    try check(ServiceInfo.applicationPath(for: helper) == "/Applications/Visual Studio Code.app", "Helper 应归到外层应用")
    try check(ServiceInfo.applicationPath(for: "/opt/homebrew/bin/node") == nil, "独立程序不得虚构应用归属")
    let ordinary = try ServiceInfo.redisDescription("redis_mode:standalone\r\nrole:master\r\nconnected_slaves:0\r\n")
    try check(ordinary.subtitle == "普通模式 · 主节点" && ordinary.note?.contains("尚未确认") == true, "普通主节点不得被误标为独立部署")
    let cluster = try ServiceInfo.redisDescription("redis_mode:cluster\r\nrole:slave\r\n")
    try check(cluster.subtitle == "集群节点 · 副本", "集群副本识别失败")
    let sentinel = try ServiceInfo.redisDescription("redis_mode:sentinel\r\n")
    try check(sentinel.subtitle == "哨兵服务", "哨兵服务识别失败")
    let missingRole = try ServiceInfo.redisDescription("redis_mode:standalone\r\n")
    try check(missingRole.subtitle == "普通模式", "缺少角色字段时不得猜测主节点")
    do {
        _ = try ServiceInfo.redisDescription("role:master\r\n")
        throw ToolError(message: "缺少运行模式时应报告错误")
    } catch let error as ToolError { try check(error.message.contains("未返回"), "模式缺失错误不正确") }
    let body = "redis_mode:standalone\r\n"
    let reply = Data("$\(body.utf8.count)\r\n\(body)\r\n$0\r\n\r\n".utf8)
    try check(try RedisInfoRequest.decode(reply) == body + "\n\n", "RESP 完整响应解析失败")
    for length in 0..<reply.count {
        try check(try RedisInfoRequest.decode(Data(reply.prefix(length))) == nil, "分包响应不应提前完成")
    }
    do {
        _ = try RedisInfoRequest.decode(Data("-NOAUTH Authentication required.\r\n".utf8))
        throw ToolError(message: "需要认证时应报告错误")
    } catch let error as ToolError { try check(error.message.contains("认证"), "认证提示不正确") }
    let editor = ServiceInfo(name: "Visual Studio Code", subtitle: "Code Helper (Plugin)")
    try check(editor.matches("vscode") && editor.matches("VS Code"), "编辑器别名搜索失败")
    // 项目规则不能依赖 PID/端口，也不能用字符串前缀误匹配相邻项目。
    let projectRules = [ProjectRule(root: "/work/peis", name: "PEIS"), ProjectRule(root: "/work/peis/tools", name: "工具")]
    try check(ProjectRules.match(paths: ["/work/peis/data"], rules: projectRules)?.name == "PEIS", "项目目录匹配失败")
    try check(ProjectRules.match(paths: ["/work/peis-old/data"], rules: projectRules) == nil, "相邻目录不得误归类")
    try check(ProjectRules.match(paths: ["/work/peis/tools/server.js"], rules: projectRules)?.name == "工具", "更具体的目录规则应优先")
    let projectFiles: Set<String> = ["/work/peis/.git", "/work/peis/node_modules/vite/package.json"]
    try check(ProjectResolver.projectRoot("/work/peis/node_modules/vite/bin/vite.js", exists: projectFiles.contains) == "/work/peis", "依赖应归到宿主项目")
    try check(ProjectResolver.projectRoot("/opt/homebrew/bin/redis-server", exists: { _ in false }) == nil, "公共安装目录不得虚构项目")
    try check(ProjectResolver.automatic(paths: [helper], application: true) == nil, "应用 Helper 不应被当作用户项目")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    try check(ServiceRuntime.redis("1090907", now: now)?.label(at: now) == "已运行 12天15小时", "Redis 时长格式错误")
    try check(ServiceRuntime.redis("1920", now: now)?.label(at: now) == "已运行 32分", "分钟时长格式错误")
    try check(ServiceRuntime.redis("11520", now: now)?.label(at: now) == "已运行 3小时12分", "小时与分钟格式错误")
    try check(ServiceRuntime.redis("0", now: now)?.label(at: now) == "已运行 不足1分", "刚启动服务的时长不正确")
    try check(ServiceRuntime.redis("-1", now: now) == nil && ServiceRuntime.redis(nil, now: now) == nil, "缺失或无效时间不能伪装成零")
    try check(ServiceRuntime.redis("18446744073709551615", now: now) == nil, "异常大时长应拒绝")
    let identity = ProcessIdentity(pid: 12, uid: getuid(), seconds: 1_799_999_940, microseconds: 0)
    try check(ServiceRuntime.process(identity, now: now)?.label(at: now) == "已运行 1分", "进程时长计算错误")
    try check(ServiceRuntime.process(identity, now: now.addingTimeInterval(-120)) == nil, "未来启动时间不得显示负数")
    // 仅在独立临时目录写入测试规则，不修改用户设置。
    let projectFixture = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("PortLens-project-check-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: projectFixture, withIntermediateDirectories: true)
    let rulesFile = projectFixture.appendingPathComponent("projects.json")
    try MainActor.assumeIsolated {
        let store = PortStore(rulesURL: rulesFile)
        let row = rows[0]
        var info = ServiceInfo(name: "Redis", subtitle: "普通模式")
        info.projectPaths = [projectFixture.path + "/redis/redis.conf"]
        store.rows = [row]; store.services[row.id] = info
        try store.saveProject(name: "PEIS", root: projectFixture.path, for: row)
        let reloaded = PortStore(rulesURL: rulesFile)
        reloaded.rows = [rows[1]]; reloaded.services[rows[1].id] = info
        try check(reloaded.project(for: rows[1])?.name == "PEIS", "规则在重新加载和 PID 变化后应继续生效")
        reloaded.search = "peis"
        try check(reloaded.filtered.count == 1 && reloaded.groups.first?.name == "PEIS", "项目搜索与分组不一致")
        reloaded.filter = 2
        try check(reloaded.groups.isEmpty, "项目分组必须遵守地址筛选")
        try reloaded.removeProjectRule(projectFixture.path)
        try check(try ProjectRules.load(from: rulesFile).isEmpty, "移除规则应持久化")
        try Data("invalid-json".utf8).write(to: rulesFile)
        let broken = PortStore(rulesURL: rulesFile)
        try check(broken.projectRuleError != nil, "规则文件损坏必须明确提示")
        broken.rows = [row]; broken.services[row.id] = info
        do {
            try broken.saveProject(name: "PEIS", root: projectFixture.path, for: row)
            throw ToolError(message: "损坏规则文件不得被覆盖")
        } catch {
            try check(try String(contentsOf: rulesFile, encoding: .utf8) == "invalid-json", "保存失败不得覆盖原规则")
        }
    }
    let diagnostic = try runCommand("/bin/ls", ["/portlens-test-path-that-does-not-exist"])
    try check(diagnostic.status != 0 && !diagnostic.error.isEmpty, "命令错误不得静默处理")
    do {
        _ = try runCommand("/bin/sleep", ["2"], timeout: 0.05)
        throw ToolError(message: "超时应报错")
    } catch let error as ToolError { try check(error.message.contains("超时"), "超时诊断不正确") }

    // 仅启动和结束本次测试创建的子进程，不操作用户服务。
    let child = Process(), pipe = Pipe()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    child.arguments = ["--fixture-listener"]
    child.standardOutput = pipe
    try child.run()
    defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
    let data = pipe.fileHandleForReading.availableData
    guard let port = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
        throw ToolError(message: "测试子进程未输出端口")
    }
    let scan = try Scanner.scan()
    guard let row = scan.listeners.first(where: { $0.pid == child.processIdentifier && $0.port == port }) else {
        throw ToolError(message: "真实扫描未发现测试监听")
    }
    try check(!row.external && row.identity != nil, "真实监听分类或进程身份读取失败")
    let service = ServiceInfo.identify(row)
    try check(!service.projectPaths.isEmpty && service.runtime != nil, "真实进程项目线索或启动时间读取失败")
    let details = try ProcessDetails.load(row)
    try check(details.directory != nil && details.arguments.contains("--fixture-listener"), "真实进程详情读取失败")
    if let identity = row.identity {
        var stale = row
        stale.identity = ProcessIdentity(pid: row.pid, uid: identity.uid, seconds: identity.seconds + 1, microseconds: identity.microseconds)
        do {
            try ProcessControl.terminate(stale)
            throw ToolError(message: "过期身份不应允许结束进程")
        } catch let error as ToolError { try check(error.message.contains("进程已变化"), "PID 复用保护失败") }
    }
    try check(child.isRunning, "身份校验失败后不得发送信号")
    try ProcessControl.terminate(row)
    child.waitUntilExit()
    try check(!child.isRunning, "SIGTERM 退出验证失败")
    let after = try Scanner.scan()
    try check(!after.listeners.contains(where: { $0.pid == row.pid && $0.port == row.port }), "测试监听退出后应消失")
    print("PASS: \(assertions) checks (parser, projects, persistence, uptime, search, scope, errors, timeout, live scan, details, stale PID guard, SIGTERM)")
}
