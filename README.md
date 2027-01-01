# PortLens 0.1

一个原生 macOS 菜单栏 TCP 监听端口查看工具，使用 SwiftUI + AppKit，无第三方运行依赖

## 下载和安装

PortLens 支持搭载 Apple 芯片（M1 或更新型号）的 Mac，要求 macOS 14 或更新版本。

1. 打开 [GitHub Releases](https://github.com/hwen554/PortLens/releases)，在最新版本的 **Assets** 中下载 `PortLens-macOS-arm64.zip`。
2. 在「访达」中双击 ZIP 解压，把 `PortLens.app` 拖到「应用程序」，再双击打开。
3. 点击屏幕右上方菜单栏的 PortLens 图标，打开端口列表。

安装包使用临时签名，未经过 Apple 公证。如果首次打开时 macOS 提示无法验证开发者，且你已确认安装包来自本仓库，可以在「系统设置 → 隐私与安全性」查看是否有「仍要打开」选项。[Apple 的打开说明](https://support.apple.com/zh-cn/102445)

## 快速上手

在搜索框输入 `3000` 等端口号或进程名称，点击结果查看详情。想从源码构建，可以参考下方的[源码与构建](#源码与构建)。

- 按端口、进程名称、PID、地址搜索。
- 查看全部、仅此电脑、对外监听的端口；同一 PID 与端口的地址合并显示。筛选和端口标签支持悬停查看说明。
- 点击记录查看可执行文件、工作目录和启动命令；可以复制详情或打开目录。
- 面板打开且自动刷新开启时，每 5 秒刷新；隐藏后不运行周期扫描。
- 「结束进程以释放端口」需确认，向当前用户拥有的目标进程发送 SIGTERM。整个进程的任务和其他端口都可能受影响；不会自动升级到 SIGKILL。
- 若进程忽略退出请求或被服务管理器重启，端口可能仍在；应用会明确显示只发送了退出请求

## 蓝白界面更新

列表与详情页统一为蓝白渐变浅色外观，不随系统深色模式切换。地址范围使用平滑滑块，切换筛选后列表回到顶部，并进行短暂淡入淡出；普通自动刷新不会播放列表切换动画。开启系统「减少动态效果」时，关闭滑动、缩放和页面过渡。

原有搜索、进程详情、复制、目录打开、退出确认和菜单栏入口继续使用。改动集中在 `Source/Interface.swift`，端口扫描与进程控制实现保持不变。

## 范围和限制

只显示 TCP LISTEN，不包含 UDP、已建立连接、远程主机扫描或容器内部端口。列表单位为「进程 + 端口」，不是唯一端口号数量。

「仅此电脑」表示只有这台电脑上的程序可以直接连接。技术上对应回环地址。

「对外监听」表示监听通配地址或其他网卡地址，其他设备可能连接。实际能否连接取决于防火墙和网络设置，应用按监听地址分类。

仅展示系统允许当前用户读取的信息，不申请管理员权限。权限不足、命令失败、超时、进程退出均会提示。不能保证列出所有系统服务。

进程名称取自操作系统报告，不推断项目归属。工作目录也不一定等于项目根目录。启动参数可能包含敏感值，复制分享前请自行检查。

发送退出信号前会核对 PID、用户、进程启动时间和监听关系。macOS 的 PID 检查与发送信号不是原子操作，这只能减少而不能彻底消除极端并发下的 PID 复用风险。

当前没有登录启动、历史记录、通知、Intel/Windows 版本或自动更新。

## 在 Xcode 中开发

1. 双击本目录的 `PortLens.xcodeproj`，不要只打开单个 Swift 文件。
2. 顶部选择 `PortLens` 和 `My Mac`，按 `⌘R` 或点击左上角 ▶ 运行。
3. 左侧展开 `Source` 即可编辑源码；按 `⌘.` 停止调试。

只有一个 macOS App target，沿用原有四个 Swift 文件，没有额外框架、依赖或生成器。已配置本地运行签名，不需要先选择开发者团队。

Xcode 的 Run scheme 默认附带 `--window`，会显示独立窗口和菜单栏图标，方便调试。若只想查看菜单栏模式，在 `Product → Scheme → Edit Scheme → Run → Arguments` 取消勾选 `--window`。普通双击构建出的 App 仍是菜单栏模式。

运行前建议先退出之前手动打开的 PortLens，避免出现两个图标。Xcode 的编译产物在它管理的 DerivedData 中，不会覆盖根目录现成的 `PortLens.app`。

`Info.plist` 由 Xcode 与 `build.sh` 共用。这个工程仍是本地开发配置；本地运行签名不等于正式发行签名或公证。没有额外添加 XCTest target，继续使用现有 `--self-test`。

## 源码与构建

- `Source/Core.swift`：命令执行、lsof 解析、进程详情、SIGTERM。
- `Source/Interface.swift`：列表、搜索、筛选、详情、确认框、菜单栏与刷新。
- `Source/Tests.swift`：自测与专用测试监听子进程。
- `Source/main.swift`：GUI 和命令行入口。

原有终端构建方式继续保留。安装 Xcode/Command Line Tools 后，在本目录运行：

```sh
./build.sh
./PortLens.app/Contents/MacOS/PortLens --self-test
./PortLens.app/Contents/MacOS/PortLens --scan-json
open PortLens.app --args --window
```

`--window` 打开独立窗口方便检查；普通双击启动为菜单栏模式。
`--self-test` 会创建一个随机回环 TCP 监听子进程，仅结束这个自测子进程，不结束已有服务。

## 验证与影响复核

原生 arm64 优化构建、Info.plist 检查、临时签名校验通过。

15 项自测覆盖：多地址合并、进程区分、IPv4/IPv6 回环判断、非回环判断、搜索、空结果、命令错误、超时、真实监听读取、详情、过期身份拒绝、退出信号、端口释放。

通过桌面自动化验证：真实列表展示、端口搜索、进程详情、非回环筛选、退出确认文字、取消操作。没有在用户服务上执行退出确认。没有验证其他 macOS 版本、Intel、UDP 或管理员服务。

快速复核：这是在空工作目录中创建的独立工具，没有修改已有项目、配置或服务。后台扫描防重入，详情请求防止旧结果覆盖新选择；详情地址随扫描同步，扫描失败保留上次结果并显示错误。未发现已验证流程的阻塞问题；不代表已完成生产级安全审计。

## Xcode 工程整理复核

本次只新增一个 App target 和共享 scheme，将原有应用信息提取成共用的 `Info.plist`，同步更新构建脚本和使用说明，并忽略 Xcode 本地状态。四个 Swift 源文件逐字节保持不变，根目录已有的 App 未被替换。

已验证：Xcode Debug 与 Release 均构建成功；Xcode Debug 产物和 `build.sh` 产物分别通过原有 15 项自测及签名校验。自测仅结束自己创建的测试子进程。构建出现一条未依赖 AppIntents、跳过其元数据提取的非阻塞提示；本工具不提供 AppIntents 功能。

本次使用本地终端、Xcode 命令行构建、系统签名校验；未引入 skill、第三方库或额外测试框架。

## 使用的能力

Skills：`make-interfaces-feel-better`；读取了 `vision-analysis`，其 MiniMax MCP 未配置，改用已附图片直接参考。

工具：本地终端、Swift/Xcode、系统 lsof / ps / libproc、codesign / plutil、桌面自动化 MCP（cua_repl）、网页检索。没有调用云后端，没有上传端口数据。

Apple 原生桌面菜单入口参考：https://developer.apple.com/documentation/swiftui/menubarextra
