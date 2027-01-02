import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor final class PortStore: ObservableObject {
    @Published var rows: [Listener] = []
    @Published var services: [String: ServiceInfo] = [:]
    @Published var loading = false
    @Published var error: String?
    @Published var warning: String?
    @Published var updated: Date?
    @Published var autoRefresh = true
    @Published var search = ""
    @Published var filter = 0
    @Published var selected: Listener?
    @Published var details: ProcessDetails?
    @Published var detailLoading = false
    @Published var detailError: String?
    @Published var actionMessage: String?
    @Published var terminating = false
    @Published private(set) var projectRules: [ProjectRule] = []
    @Published var projectRuleError: String?
    private let rulesURL: URL?
    private var detailTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var serviceTask: Task<Void, Never>?

    init(rulesURL: URL? = ProjectRules.fileURL) {
        self.rulesURL = rulesURL
        if let rulesURL {
            do { projectRules = try ProjectRules.load(from: rulesURL) }
            catch { projectRuleError = "读取项目归属失败：\(error.localizedDescription)" }
        }
    }

    func project(for row: Listener) -> ProjectMatch? {
        guard let service = services[row.id] else { return nil }
        return ProjectRules.match(paths: service.allProjectPaths, rules: projectRules) ?? service.automaticProject
    }

    var groups: [ListenerGroup] {
        var grouped: [String: ListenerGroup] = [:]
        for row in filtered {
            let project = project(for: row)
            let key = project?.root ?? "other-applications"
            if grouped[key] == nil { grouped[key] = ListenerGroup(id: key, name: project?.name ?? "其他应用", root: project?.root, rows: []) }
            grouped[key]?.rows.append(row)
        }
        return grouped.values.sorted {
            if ($0.root == nil) != ($1.root == nil) { return $0.root != nil }
            if $0.name != $1.name { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return $0.id < $1.id
        }
    }

    func saveProject(name: String, root: String, for row: Listener) throws {
        guard let rulesURL, let service = services[row.id] else { throw ToolError(message: "服务信息尚未就绪，请刷新后重试。") }
        let rule = try ProjectRules.validated(name: name, root: root)
        guard ProjectRules.match(paths: service.allProjectPaths, rules: [rule]) != nil else {
            throw ToolError(message: "所选目录未包含此服务的工作目录、程序或配置文件，请选择它实际使用的目录。")
        }
        var next = try ProjectRules.load(from: rulesURL)
        next.removeAll { $0.root == rule.root }
        next.append(rule)
        try ProjectRules.save(next, to: rulesURL)
        projectRules = next; projectRuleError = nil
    }

    func removeProjectRule(_ root: String) throws {
        guard let rulesURL else { throw ToolError(message: "项目归属保存位置不可用。") }
        var next = try ProjectRules.load(from: rulesURL)
        next.removeAll { $0.root == root }
        try ProjectRules.save(next, to: rulesURL)
        projectRules = next; projectRuleError = nil
    }

    var filtered: [Listener] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            let service = services[row.id]
            let project = project(for: row)
            let matches = row.matches(query) || (service?.matches(query) ?? false)
                || (project.map { "\($0.name) \($0.root)".localizedCaseInsensitiveContains(query) } ?? false)
            return matches && (filter == 0 || (filter == 1 ? !row.external : row.external))
        }
    }
    func refresh() {
        guard !loading else { return }
        loading = true
        refreshTask = Task {
            do {
                let result = try await Task.detached(priority: .utility) { try Scanner.scan() }.value
                rows = result.listeners; warning = result.warning; error = nil; updated = Date()
                loadServices(result.listeners)
                if let selected {
                    if let current = rows.first(where: { $0.id == selected.id }) {
                        self.selected = current
                    } else {
                        detailTask?.cancel(); detailLoading = false; details = nil
                        detailError = "该监听已结束。返回列表可查看最新端口。"
                    }
                }
            } catch { self.error = error.localizedDescription }
            loading = false
        }
    }
    private func loadServices(_ listeners: [Listener]) {
        serviceTask?.cancel()
        let ids = Set(listeners.map(\.id))
        services = services.filter { ids.contains($0.key) }
        let previous = services
        serviceTask = Task {
            let identified = await Task.detached(priority: .utility) {
                listeners.map { row in
                    var info = ServiceInfo.identify(row)
                    if info.isRedis, let old = previous[row.id], old.isRedis {
                        info.redisConfigPath = old.redisConfigPath
                        info.resolveProject()
                    }
                    return (row, info)
                }
            }.value
            guard !Task.isCancelled else { return }
            for (row, service) in identified {
                var info = service
                // 刷新期间保留上次模式，避免每五秒闪回“正在识别”。
                if service.isRedis, let previous = services[row.id], previous.isRedis {
                    info.subtitle = previous.subtitle
                    info.note = previous.note
                    info.runtime = previous.runtime
                }
                services[row.id] = info
            }
            await withTaskGroup(of: (Listener, ServiceInfo).self) { group in
                var pending = identified.filter { $0.1.isRedis }.makeIterator()
                // 最多同时查询四个服务，慢连接不会阻塞列表或其他应用识别。
                for _ in 0..<4 {
                    if let (row, service) = pending.next() {
                        group.addTask { (row, await RedisProbe.describe(row, service: service)) }
                    }
                }
                for await (row, service) in group {
                    guard !Task.isCancelled else { group.cancelAll(); return }
                    if rows.contains(where: { $0.id == row.id && $0.addresses == row.addresses }) {
                        services[row.id] = service
                    }
                    if let (next, info) = pending.next() {
                        group.addTask { (next, await RedisProbe.describe(next, service: info)) }
                    }
                }
            }
        }
    }
    func select(_ row: Listener) {
        detailTask?.cancel()
        selected = row; details = nil; detailError = nil; actionMessage = nil; detailLoading = true
        detailTask = Task {
            do {
                let info = try await Task.detached(priority: .utility) { try ProcessDetails.load(row) }.value
                guard !Task.isCancelled, selected?.id == row.id else { return }
                details = info
            } catch {
                guard !Task.isCancelled, selected?.id == row.id else { return }
                detailError = error.localizedDescription
            }
            if !Task.isCancelled { detailLoading = false }
        }
    }
    func back() { detailTask?.cancel(); selected = nil; details = nil; detailLoading = false }
    func terminate(_ row: Listener) {
        guard !terminating else { return }
        terminating = true; actionMessage = nil
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try ProcessControl.terminate(row) }.value
                actionMessage = "已发送退出请求。进程可能仍在清理资源；若端口保留，请刷新检查。"
                try? await Task.sleep(for: .milliseconds(600))
                refresh()
            } catch { actionMessage = error.localizedDescription }
            terminating = false
        }
    }
}

// 蓝白主题只影响展示；系统菜单栏图标仍跟随 macOS 的外观。
private enum PortTheme {
    static let blue = Color(red: 0.12, green: 0.36, blue: 0.80)
    static let ink = Color(red: 0.12, green: 0.19, blue: 0.31)
    static let muted = Color(red: 0.35, green: 0.41, blue: 0.51)
    static let amber = Color(red: 0.58, green: 0.32, blue: 0.04)
    static let red = Color(red: 0.72, green: 0.19, blue: 0.24)
    static let size = NSSize(width: 460, height: 640)
    static let background = LinearGradient(
        colors: [Color(red: 0.87, green: 0.93, blue: 1), .white, Color(red: 0.93, green: 0.96, blue: 1)],
        startPoint: .topLeading, endPoint: .bottomTrailing)
}

// 筛选、标签和详情共用说明，避免同一种监听范围出现不同叫法。
private enum ScopeCopy {
    static let localTitle = "仅此电脑"
    static let externalTitle = "对外监听"
    static let localHelp = "只有这台电脑上的程序可以直接连接"
    static let externalHelp = "其他设备可能连接，实际取决于防火墙和网络设置"
}

struct PortPanel: View {
    // 版本号来自当前运行的应用包，避免发版时单独维护底栏文案。
    private static let versionLabel: String = {
        let rawValue = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard let version = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines), !version.isEmpty else {
            return "版本未配置"
        }
        return "v\(version)"
    }()

    @ObservedObject var store: PortStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var confirm = false
    @State private var copied = false
    @State private var editingProject: Listener?
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            ZStack {
                if let selected = store.selected {
                    detail(selected).transition(.opacity)
                } else {
                    list.transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: store.selected?.id)
            footer
        }
        .frame(width: PortTheme.size.width, height: PortTheme.size.height)
        .background(PortTheme.background)
        .foregroundStyle(PortTheme.ink)
        .tint(PortTheme.blue)
        .preferredColorScheme(.light)
        .onAppear { store.refresh() }
        .onChange(of: store.selected?.id) { copied = false }
        .sheet(item: $editingProject) { row in ProjectEditor(store: store, row: row) }
        .alert("结束整个进程？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button("结束进程", role: .destructive) { if let row = store.selected { store.terminate(row) } }
        } message: {
            if let row = store.selected {
                Text("将向 \(row.command)（PID \(String(row.pid))）发送 SIGTERM。它监听的所有端口和正在执行的任务都可能停止，未保存内容可能丢失。")
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if store.selected != nil {
                Button { store.back() } label: {
                    Image(systemName: "chevron.left").font(.system(size: 16, weight: .medium)).frame(width: 16)
                }.buttonStyle(SoftButtonStyle()).help("返回列表").accessibilityLabel("返回列表")
            } else {
                PortBrandIcon(size: 46)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(PortBrand.displayName).font(.system(size: 22, weight: .semibold, design: .rounded))
                HStack(spacing: 6) {
                    Text("\(store.rows.count) 个监听端口")
                    Text("·")
                    Text("\(store.rows.filter(\.external).count) 个\(ScopeCopy.externalTitle)")
                        .foregroundStyle(PortTheme.amber).help(ScopeCopy.externalHelp)
                }.font(.system(size: 11)).foregroundStyle(PortTheme.muted).monospacedDigit()
            }
            Spacer(minLength: 0)
            Button { store.refresh() } label: {
                ZStack {
                    Image(systemName: "arrow.clockwise").font(.system(size: 17, weight: .medium)).opacity(store.loading ? 0 : 1)
                    if store.loading { ProgressView().controlSize(.small) }
                }.frame(width: 16, height: 20)
            }.buttonStyle(SoftButtonStyle()).disabled(store.loading)
                .help("刷新端口列表").accessibilityLabel("刷新端口列表")
        }.padding(.horizontal, 22).padding(.top, 22).padding(.bottom, 18)
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(PortTheme.muted)
                TextField("搜索应用、端口或进程", text: $store.search)
                    .textFieldStyle(.plain).font(.system(size: 13)).focused($searchFocused)
                    .accessibilityLabel("搜索应用、端口或进程")
                if !store.search.isEmpty {
                    Button { store.search = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(PortTheme.muted).frame(width: 40, height: 40)
                    }.buttonStyle(.plain).accessibilityLabel("清空搜索")
                }
            }
            .padding(.leading, 14).padding(.trailing, store.search.isEmpty ? 14 : 2).frame(height: 44)
            .background(.white.opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(searchFocused ? PortTheme.blue.opacity(0.6) : PortTheme.blue.opacity(0.10), lineWidth: 1))
            .padding(.horizontal, 22)

            VStack(alignment: .leading, spacing: 8) {
                Text("地址范围").font(.system(size: 11, weight: .medium)).foregroundStyle(PortTheme.muted)
                ScopeSelector(selection: $store.filter)
            }.padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 16)

            if let error = store.error {
                notice("刷新失败，显示上次结果。\n" + error, symbol: "exclamationmark.triangle", color: PortTheme.red)
                    .padding(.horizontal, 22).padding(.bottom, 8)
            }
            if let warning = store.warning {
                notice(warning, symbol: "exclamationmark.triangle", color: PortTheme.amber)
                    .padding(.horizontal, 22).padding(.bottom, 8)
            }
            if let error = store.projectRuleError {
                notice(error, symbol: "folder.badge.questionmark", color: PortTheme.amber)
                    .padding(.horizontal, 22).padding(.bottom, 8)
            }
            HStack {
                Text("监听服务").font(.system(size: 11, weight: .medium))
                Spacer()
                Text("\(store.filtered.count) 项").font(.system(size: 11)).monospacedDigit()
            }.foregroundStyle(PortTheme.muted).padding(.horizontal, 24).padding(.bottom, 10)

            // 仅筛选切换触发短淡入淡出；普通刷新与输入不播放列表动画。
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        Color.clear.frame(height: 0).id("list-top")
                        if store.filtered.isEmpty { emptyState }
                        ForEach(store.groups) { group in
                            HStack(spacing: 6) {
                                Image(systemName: group.root == nil ? "square.grid.2x2" : "folder")
                                Text(group.name).lineLimit(1)
                                Spacer()
                                Text("\(group.rows.count) 项").monospacedDigit()
                            }.font(.system(size: 10, weight: .medium)).foregroundStyle(PortTheme.muted)
                                .padding(.horizontal, 4).padding(.top, 10).padding(.bottom, 2)
                                .help(group.root ?? "应用与尚未确认项目归属的服务")
                            ForEach(group.rows) { row in
                                Button { searchFocused = false; store.select(row) } label: {
                                    ListenerRow(row: row, service: store.services[row.id], warning: store.error ?? store.warning, updated: store.updated)
                                }.buttonStyle(RowButtonStyle())
                                    .contextMenu {
                                        Button("设置项目归属…") { editingProject = row }
                                    }
                                Rectangle().fill(PortTheme.blue.opacity(0.08)).frame(height: 1)
                            }
                        }
                    }.padding(.horizontal, 22).padding(.bottom, 8)
                }
                .id(store.filter)
                .transition(.opacity)
                .onChange(of: store.search) { proxy.scrollTo("list-top", anchor: .top) }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: store.filter)
            Text("仅显示可读取的进程 · 其他设备能否连接取决于防火墙和网络设置")
                .font(.system(size: 10)).foregroundStyle(PortTheme.muted)
                .padding(.horizontal, 22).padding(.vertical, 12)
        }.frame(maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: store.loading ? "antenna.radiowaves.left.and.right" : "line.3.horizontal.decrease.circle")
                .font(.system(size: 30, weight: .light)).foregroundStyle(PortTheme.blue.opacity(0.7))
                .frame(width: 64, height: 64).background(PortTheme.blue.opacity(0.06), in: Circle())
            Text(store.loading ? "正在读取监听端口…" : (store.search.isEmpty && store.filter == 0 ? "当前未发现 TCP 监听" : "没有匹配的监听端口"))
                .font(.system(size: 13, weight: .medium))
            if !store.loading && (!store.search.isEmpty || store.filter != 0) {
                Text("试试其他关键词或地址范围").font(.system(size: 11)).foregroundStyle(PortTheme.muted)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 38)
    }

    private func detail(_ row: Listener) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("监听端口").font(.system(size: 11, weight: .medium)).foregroundStyle(PortTheme.muted)
                        Text(String(row.port)).font(.system(size: 38, weight: .semibold, design: .rounded)).monospacedDigit()
                        HStack(spacing: 8) {
                            ServiceIcon(service: store.services[row.id])
                            Text(store.services[row.id]?.name ?? row.command)
                                .font(.system(size: 16, weight: .medium)).textSelection(.enabled)
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 12) {
                        Text("TCP").font(.system(size: 11, weight: .semibold)).foregroundStyle(PortTheme.blue)
                            .padding(.horizontal, 10).padding(.vertical, 6).background(.white.opacity(0.8), in: Capsule())
                        ScopeBadge(external: row.external)
                    }
                }.padding(.horizontal, 2).padding(.top, 4).padding(.bottom, 4)

                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Text("所属项目").foregroundStyle(PortTheme.muted).frame(width: 68, alignment: .leading)
                        Text(store.project(for: row)?.name ?? "归属待确认").frame(maxWidth: .infinity, alignment: .leading)
                        Button("设置…") { editingProject = row }
                            .buttonStyle(.plain).foregroundStyle(PortTheme.blue).frame(width: 40, height: 40)
                            .disabled(store.services[row.id]?.allProjectPaths.isEmpty != false)
                            .accessibilityLabel("设置项目归属")
                    }.font(.system(size: 12)).padding(.vertical, 3)
                    fieldDivider
                    field("归属依据", store.project(for: row)?.reason ?? store.services[row.id]?.projectNote ?? "正在读取进程信息…")
                    fieldDivider
                    if let runtime = store.services[row.id]?.runtime ?? ServiceRuntime.process(row.identity) {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            field("运行时长", runtime.label(at: store.error == nil && store.warning == nil ? context.date : (store.updated ?? context.date)))
                        }
                        fieldDivider
                        field(runtime.source == "Redis 服务启动时间" ? "服务启动" : "进程启动", runtime.startedAt.formatted(date: .numeric, time: .standard))
                            .help(runtime.help)
                        fieldDivider
                    } else {
                        field("运行时长", "启动时间不可读取")
                        fieldDivider
                    }
                    field("原始进程", row.command)
                    fieldDivider
                    if let service = store.services[row.id] {
                        if service.isRedis {
                            field("运行模式", service.subtitle)
                            fieldDivider
                        }
                        if let note = service.note {
                            field("识别依据", note)
                            fieldDivider
                        }
                    }
                    field("进程 PID", String(row.pid))
                    fieldDivider
                    field("监听地址", row.addresses.joined(separator: "\n"))
                    if let info = store.details {
                        fieldDivider
                        field("可执行文件", info.executable)
                        fieldDivider
                        field("工作目录", info.directory ?? "不可用")
                        if !info.arguments.isEmpty {
                            fieldDivider
                            field("启动命令", info.arguments)
                        }
                    }
                }.padding(.horizontal, 16).softSurface()

                if store.detailLoading {
                    HStack(spacing: 8) { ProgressView().controlSize(.small); Text("正在读取进程详情…") }
                        .font(.system(size: 12)).foregroundStyle(PortTheme.muted)
                }
                if let error = store.detailError { notice(error, symbol: "exclamationmark.triangle", color: PortTheme.red) }
                if let info = store.details {
                    if let warning = info.warning { notice(warning, symbol: "exclamationmark.triangle", color: PortTheme.amber) }
                    HStack(spacing: 10) {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("Port: \(row.port)\nProcess: \(row.command)\nPID: \(row.pid)\nAddresses: \(row.addresses.joined(separator: ", "))\nExecutable: \(info.executable)\nDirectory: \(info.directory ?? "不可用")\nCommand: \(info.arguments)", forType: .string)
                            copied = true
                        } label: {
                            Label(copied ? "已复制" : "复制详情", systemImage: copied ? "checkmark" : "doc.on.doc").frame(maxWidth: .infinity)
                        }.buttonStyle(SoftButtonStyle())
                        if let path = info.directory {
                            Button {
                                if !NSWorkspace.shared.open(URL(fileURLWithPath: path)) { store.actionMessage = "无法打开工作目录，目录可能已不存在或权限不足。" }
                            } label: {
                                Label("打开目录", systemImage: "folder").frame(maxWidth: .infinity)
                            }.buttonStyle(SoftButtonStyle())
                        }
                    }
                }
                Label(row.external ? ScopeCopy.externalHelp : ScopeCopy.localHelp, systemImage: "info.circle")
                    .font(.system(size: 11)).foregroundStyle(PortTheme.muted)
                    .fixedSize(horizontal: false, vertical: true).lineSpacing(3)
                    .padding(.horizontal, 2)
                Button(role: .destructive) { confirm = true } label: {
                    Label(store.terminating ? "正在发送退出请求…" : "结束进程以释放端口…", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }.buttonStyle(SoftButtonStyle())
                    .disabled(store.terminating || row.identity?.uid != getuid() || row.pid <= 1 || row.pid == getpid() || store.detailError != nil)
                if row.identity?.uid != getuid() {
                    Text("无法确认进程归属或进程不属于当前用户，不提供结束操作。")
                        .font(.system(size: 11)).foregroundStyle(PortTheme.muted)
                }
                if let message = store.actionMessage { notice(message, symbol: "info.circle", color: PortTheme.ink) }
            }.padding(.horizontal, 22).padding(.bottom, 20)
        }.frame(maxHeight: .infinity)
    }

    private var fieldDivider: some View { Rectangle().fill(PortTheme.blue.opacity(0.08)).frame(height: 1) }
    private func field(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title).foregroundStyle(PortTheme.muted).frame(width: 68, alignment: .leading)
            Text(value).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }.font(.system(size: 12)).lineSpacing(3).fixedSize(horizontal: false, vertical: true).padding(.vertical, 13)
    }
    private func notice(_ message: String, symbol: String, color: Color) -> some View {
        ScrollView {
            Label(message, systemImage: symbol).font(.system(size: 11)).foregroundStyle(color)
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(10)
        }.frame(maxHeight: 64).background(color.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
    private var footer: some View {
        HStack(spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Circle().fill(store.error == nil ? PortTheme.blue : PortTheme.amber)
                    .frame(width: 6, height: 6).padding(.top, 4)
                VStack(alignment: .leading, spacing: 2) {
                    if let date = store.updated {
                        Text(date, format: .dateTime.hour().minute().second()).monospacedDigit()
                    } else {
                        Text("尚未刷新")
                    }
                    Text(Self.versionLabel).font(.system(size: 10))
                }
            }
            Spacer()
            Toggle("自动刷新", isOn: $store.autoRefresh).toggleStyle(.switch).controlSize(.mini)
                .frame(height: 40).help("面板打开时每 5 秒刷新")
            Button("退出") { NSApp.terminate(nil) }.buttonStyle(.plain).frame(width: 40, height: 40)
        }.font(.system(size: 11)).foregroundStyle(PortTheme.muted)
            .padding(.horizontal, 22).padding(.vertical, 4)
            .background(.white.opacity(0.55))
            .overlay(alignment: .top) { Rectangle().fill(PortTheme.blue.opacity(0.08)).frame(height: 1) }
    }
}

private struct ScopeSelector: View {
    @Binding var selection: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let options = [
        (title: "全部", symbol: "square.stack", help: "显示所有可读取的监听端口"),
        (title: ScopeCopy.localTitle, symbol: "lock.shield", help: ScopeCopy.localHelp),
        (title: ScopeCopy.externalTitle, symbol: "network", help: ScopeCopy.externalHelp)
    ]
    var body: some View {
        HStack(spacing: 0) {
            ForEach(options.indices, id: \.self) { index in
                Button { selection = index } label: {
                    Label(options[index].title, systemImage: options[index].symbol)
                        .font(.system(size: 12, weight: selection == index ? .semibold : .medium))
                        .foregroundStyle(selection == index ? PortTheme.blue : PortTheme.muted)
                        .frame(maxWidth: .infinity).frame(height: 40).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .help(options[index].help)
                    .accessibilityLabel("地址范围：\(options[index].title)")
                    .accessibilityAddTraits(selection == index ? .isSelected : [])
            }
        }
        .background(alignment: .leading) {
            GeometryReader { geometry in
                RoundedRectangle(cornerRadius: 10)
                    .fill(.white)
                    .overlay {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(PortTheme.blue.opacity(0.18), lineWidth: 1)
                    }
                    .shadow(color: PortTheme.ink.opacity(0.08), radius: 3, y: 1)
                    .frame(width: geometry.size.width / 3)
                    .offset(x: geometry.size.width / 3 * CGFloat(selection))
                    .animation(reduceMotion ? nil : .smooth(duration: 0.24, extraBounce: 0), value: selection)
            }.allowsHitTesting(false)
        }
        .padding(4)
        .background(PortTheme.ink.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))
        .onMoveCommand { direction in
            switch direction {
            case .left: selection = max(0, selection - 1)
            case .right: selection = min(2, selection + 1)
            default: break
            }
        }
    }
}

private struct ScopeBadge: View {
    let external: Bool
    var body: some View {
        Text(external ? ScopeCopy.externalTitle : ScopeCopy.localTitle).font(.system(size: 10, weight: .semibold))
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(external ? PortTheme.amber : PortTheme.blue)
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background((external ? Color.orange : PortTheme.blue).opacity(0.09), in: Capsule())
            .help(external ? ScopeCopy.externalHelp : ScopeCopy.localHelp)
    }
}

@MainActor private enum ServiceIcons {
    static let cache = NSCache<NSString, NSImage>()
    static func image(for service: ServiceInfo?) -> NSImage? {
        if service?.isRedis == true {
            if let cached = cache.object(forKey: "redis") { return cached }
            if let url = Bundle.main.url(forResource: "Redis", withExtension: "svg"), let image = NSImage(contentsOf: url) {
                cache.setObject(image, forKey: "redis")
                return image
            }
        }
        guard let path = service?.applicationPath else { return nil }
        if let cached = cache.object(forKey: path as NSString) { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(image, forKey: path as NSString)
        return image
    }
}

private struct ServiceIcon: View {
    let service: ServiceInfo?
    var body: some View {
        Group {
            if let image = ServiceIcons.image(for: service) {
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "macwindow").resizable().scaledToFit()
                    .foregroundStyle(PortTheme.muted.opacity(0.65)).padding(3)
            }
        }.frame(width: 32, height: 32).accessibilityHidden(true)
    }
}

private struct ListenerRow: View {
    let row: Listener
    let service: ServiceInfo?
    let warning: String?
    let updated: Date?
    private var runtime: ServiceRuntime? { service?.runtime ?? ServiceRuntime.process(row.identity) }
    private var accessibilityStatus: String { status + "。" + (runtime?.label(at: updated ?? Date()) ?? "时间不可用") }
    private var status: String {
        if let warning { return "刷新未完成，显示上次结果。\(warning)" }
        guard let updated else { return "正在确认监听状态" }
        return "正在监听 · 最近确认 " + updated.formatted(date: .omitted, time: .standard)
    }
    var body: some View {
        HStack(spacing: 10) {
            Text(String(row.port)).font(.system(size: 17, weight: .semibold, design: .monospaced))
                .foregroundStyle(PortTheme.blue).frame(width: 58, alignment: .leading)
            ServiceIcon(service: service)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Circle().fill(warning != nil ? PortTheme.amber : (updated == nil ? PortTheme.muted : Color(red: 0.18, green: 0.66, blue: 0.24)))
                        .frame(width: 6, height: 6).help(status).accessibilityLabel(status)
                    Text(service?.name ?? row.command).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(PortTheme.ink).lineLimit(1)
                }
                if let subtitle = service?.subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(PortTheme.muted).lineLimit(1)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 6) {
                ScopeBadge(external: row.external)
                RuntimeLabel(runtime: runtime, frozenAt: warning == nil ? nil : updated)
            }
            Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                .foregroundStyle(PortTheme.muted.opacity(0.7))
        }.padding(.vertical, 16).padding(.horizontal, 4).frame(minHeight: 72)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("端口 \(row.port)，\(service?.name ?? row.command)，\(service?.subtitle ?? "正在识别应用")，\(row.external ? ScopeCopy.externalTitle : ScopeCopy.localTitle)")
            .accessibilityValue(accessibilityStatus)
            .accessibilityHint("查看监听详情")
            .help("\(status)\n\(row.command) · PID \(row.pid) · \(row.addresses.joined(separator: ", "))\n\(service?.note ?? "正在识别应用")\n\(row.external ? ScopeCopy.externalHelp : ScopeCopy.localHelp)")
    }
}

private struct RuntimeLabel: View {
    let runtime: ServiceRuntime?
    let frozenAt: Date?
    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            Text(runtime?.label(at: frozenAt ?? context.date) ?? "时间不可用")
                .font(.system(size: 9)).monospacedDigit().foregroundStyle(PortTheme.muted)
                .fixedSize(horizontal: true, vertical: false)
                .help(runtime?.help ?? "无法读取进程启动时间，请刷新后重试。")
        }
    }
}

private struct ProjectEditor: View {
    @ObservedObject var store: PortStore
    let row: Listener
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var root: String
    @State private var error: String?
    @State private var choosingFolder = false

    init(store: PortStore, row: Listener) {
        self.store = store; self.row = row
        let project = store.project(for: row)
        _name = State(initialValue: project?.name ?? "")
        let path = project?.root ?? store.services[row.id]?.allProjectPaths.first(where: { !ProjectResolver.isBroadDirectory($0) }) ?? ""
        var directory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &directory)
        _root = State(initialValue: exists && !directory.boolValue ? URL(fileURLWithPath: path).deletingLastPathComponent().path : path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("项目归属").font(.system(size: 18, weight: .semibold))
            Text("\(store.services[row.id]?.name ?? row.command) · 端口 \(String(row.port))")
                .font(.system(size: 12)).foregroundStyle(PortTheme.muted)
            VStack(alignment: .leading, spacing: 6) {
                Text("项目名称").font(.system(size: 11, weight: .medium))
                TextField("例如 PEIS 或共享服务", text: $name).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("项目名称")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("匹配目录").font(.system(size: 11, weight: .medium))
                TextField("项目或服务专用目录", text: $root).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("匹配目录").help(root)
                Button { choosingFolder = true } label: {
                    Label("选择目录…", systemImage: "folder")
                }.buttonStyle(SoftButtonStyle())
            }
            Text("此目录下的服务将使用这个项目名。归属会保存在本机，服务重启或端口变化后仍然有效。")
                .font(.system(size: 11)).foregroundStyle(PortTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(.system(size: 11)).foregroundStyle(PortTheme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                if let project = store.project(for: row), project.manual {
                    Button("移除此目录规则") {
                        do { try store.removeProjectRule(project.root); dismiss() }
                        catch { self.error = "移除失败：\(error.localizedDescription)" }
                    }.buttonStyle(.plain).foregroundStyle(PortTheme.muted).frame(height: 40)
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    do { try store.saveProject(name: name, root: root, for: row); dismiss() }
                    catch { self.error = "保存失败：\(error.localizedDescription)" }
                }.keyboardShortcut(.defaultAction)
            }.font(.system(size: 12))
        }.padding(22).frame(width: 400).foregroundStyle(PortTheme.ink)
            .background(PortTheme.background).preferredColorScheme(.light)
            .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): root = url.path; error = nil
                case .failure(let failure): error = "选择目录失败：\(failure.localizedDescription)"
                }
            }
    }
}

private struct RowButtonStyle: ButtonStyle {
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(PortTheme.blue.opacity(configuration.isPressed ? 0.09 : (hovered ? 0.035 : 0)), in: RoundedRectangle(cornerRadius: 8))
            .onHover { hovered = $0 }
    }
}

private struct SoftButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    func makeBody(configuration: Configuration) -> some View {
        let color = configuration.role == .destructive ? PortTheme.red : PortTheme.blue
        configuration.label.font(.system(size: 12, weight: .medium))
            .foregroundStyle(color).padding(.horizontal, 12).frame(height: 40)
            .background(configuration.role == .destructive ? color.opacity(hovered ? 0.12 : 0.07) : Color.white.opacity(hovered ? 1 : 0.8), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(0.10), lineWidth: 1))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .opacity(enabled ? 1 : 0.45).onHover { hovered = $0 }
    }
}

private extension View {
    func softSurface() -> some View {
        self.background(.white.opacity(0.82), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.white, lineWidth: 1))
            .shadow(color: PortTheme.blue.opacity(0.035), radius: 10, y: 3)
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = PortStore()
    var item: NSStatusItem!
    let popover = NSPopover()
    var window: NSWindow?
    var timer: Timer?
    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = PortBrand.menuImage()
        if item.button?.image == nil {
            item.button?.title = PortBrand.displayName
            item.button?.toolTip = "菜单栏图标加载失败，点击文字仍可查看监听端口。"
        } else { item.button?.toolTip = "\(PortBrand.displayName) · 查看 TCP 监听端口" }
        item.button?.target = self; item.button?.action = #selector(toggle)
        // 面板隐藏时不运行 lsof，避免持续后台扫描。
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.store.autoRefresh,
                      self.popover.isShown || self.window?.isVisible == true else { return }
                self.store.refresh()
            }
        }
        popover.behavior = .transient
        popover.appearance = NSAppearance(named: .aqua)
        popover.contentSize = PortTheme.size
        popover.contentViewController = NSHostingController(rootView: PortPanel(store: store))
        if CommandLine.arguments.contains("--window") {
            NSApp.setActivationPolicy(.regular)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: PortTheme.size), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = PortBrand.displayName; window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            window.contentView = NSHostingView(rootView: PortPanel(store: store)); window.center(); window.makeKeyAndOrderFront(nil)
            self.window = window; NSApp.activate(ignoringOtherApps: true)
        }
    }
    @objc func toggle() {
        if popover.isShown { popover.performClose(nil) }
        else if let button = item.button {
            store.refresh()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            NSApp.activate(ignoringOtherApps: true)
            popover.contentViewController?.view.window?.makeKey()
        }
    }
}
