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
    print("PASS: \(assertions) checks (parser, search, scope, errors, timeout, live scan, details, stale PID guard, SIGTERM)")
}
