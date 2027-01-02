# BoxCat 0.1


BoxCat（原 PortLens）是一款 Mac 菜单栏工具，用来查看这台 Mac 上有哪些端口正在使用，以及是哪个应用或进程在使用它们。比如开发服务器提示「3000 端口已被占用」，打开 BoxCat 搜索 `3000`，就能查到是谁占用了它。

## 下载和安装

**支持搭载 Apple 芯片（M1 或更新型号）的 Mac，要求 macOS 14 或更新版本。** 可以在「 → 关于本机」查看芯片和系统版本。

1. 打开 [BoxCat 下载页](https://hwen554.github.io/PortLens/)，下载 `BoxCat-macOS-arm64.zip`。
2. 在「访达」中双击 ZIP 解压，把 `BoxCat.app` 拖到「应用程序」，再双击打开。从 PortLens 升级时，请先退出旧版。
3. 点击屏幕右上方菜单栏的 BoxCat 图标，打开端口列表。

安装包使用临时签名，未经过 Apple 公证。如果首次打开时 macOS 提示无法验证开发者，且你已确认安装包来自本仓库，可以在「系统设置 → 隐私与安全性」查看是否有「仍要打开」选项。[Apple 的打开说明](https://support.apple.com/zh-cn/102445)


## 快速上手

在搜索框输入 `3000` 等端口号或进程名称，点击结果查看详情。想从源码构建，可以参考下方的[源码与构建](#源码与构建)。

- 按端口、进程名称、PID、地址搜索。
- 查看全部、仅此电脑、对外监听的端口；同一 PID 与端口的地址合并显示。筛选和端口标签支持悬停查看说明。
- 点击记录查看可执行文件、工作目录和启动命令；可以复制详情或打开目录。
- 面板打开且自动刷新开启时，每 5 秒刷新；隐藏后不运行周期扫描。
- 「结束进程以释放端口」需确认，向当前用户拥有的目标进程发送 SIGTERM。整个进程的任务和其他端口都可能受影响；不会自动升级到 SIGKILL。
- 若进程忽略退出请求或被服务管理器重启，端口可能仍在；应用会明确显示只发送了退出请求


### 从源码构建

也可以下载源码，在自己的 Mac 上生成 `BoxCat.app`。

1. 从 [GitHub Releases](https://github.com/hwen554/PortLens/releases/latest) 下载对应版本的源码 ZIP，双击解压。
2. 打开 Mac 的「终端」。如果还没装 Xcode 或它的命令行工具，先运行 `xcode-select --install`，按提示安装。[Apple 安装说明](https://developer.apple.com/documentation/xcode/installing-the-command-line-tools)
3. 在终端输入 `cd `，保留末尾的空格。把刚解压的文件夹从「访达」拖进终端，再按回车。
4. 复制下面这行命令到终端，按回车。生成成功后会自动打开 BoxCat。

   ```sh
   bash build.sh && open BoxCat.app
   ```

生成的 `BoxCat.app` 就在解压后的文件夹里。可以把它拖到「应用程序」，以后直接双击打开。

## 快速上手

1. 打开 BoxCat 后，点击屏幕右上方菜单栏的 BoxCat 图标。
2. 在搜索框输入端口号（例如 `3000`）或进程名称。点一条结果，可以查看对应的进程、工作目录和启动命令。
3. 如果确认这个进程可以关闭，在详情页点「结束进程以释放端口…」并确认。这会请求整个进程退出，它运行的任务和其他端口也可能受影响。操作后点刷新，确认端口是否已释放。

看不到预期的结果时，把筛选切回「全部」并刷新。「仅此电脑」表示端口只接受这台 Mac 上的连接。「对外监听」表示其他设备可能连上，实际能否访问取决于网络和防火墙设置。面板打开且开启「自动刷新」时，列表每 5 秒更新一次。

BoxCat 只显示本机正在监听的 TCP 端口。部分进程的详细信息受 macOS 权限限制。你只能请求自己名下的进程退出。

## 开发版功能

- **项目归属**　BoxCat 会尝试按项目归类端口。在列表上右键点「设置项目归属…」，可为项目或共享服务指定名称。设置保存在这台 Mac 上。
- **运行时长**　列表会显示进程或 Redis 服务的运行时长，鼠标悬停可查看时间来源。Redis 还会在可读取时显示运行模式和角色。

## 开发与自测

用 Xcode 打开 [PortLens.xcodeproj](PortLens.xcodeproj)，选择 `PortLens` 和 `My Mac`，按 `⌘R`。调试时会同时打开独立窗口和菜单栏入口。直接打开构建生成的 App 时，从菜单栏使用。

生成 `BoxCat.app` 后，可以在项目目录运行以下命令执行自测、查看 JSON 格式的监听列表，或打开独立窗口。

```sh
./BoxCat.app/Contents/MacOS/BoxCat --self-test
./BoxCat.app/Contents/MacOS/BoxCat --scan-json
open BoxCat.app --args --window
```

自测只结束自己创建的测试进程。本地构建使用临时签名。

Redis 图标来自 [Devicon](https://github.com/devicons/devicon/blob/master/icons/redis/redis-original.svg)。[图标许可证](Resources/Devicon-LICENSE.txt)
