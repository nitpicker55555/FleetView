# FleetView

[English](README.md) · [简体中文](README.zh-CN.md)

在 macOS 上管理 Claude Code 和 Codex 终端。

FleetView 把多个 agent 会话放在同一个看板上，按项目分组。哪个还在运行、哪个在等你回复、上次交给它什么任务，
都能直接看到。你也可以查看和恢复对话分支，让 agent 生成自定义的 Generative UI 面板，或在手机上继续操作。

![FleetView 桌面看板，展示正在运行和最近使用的 agent 终端](docs/screenshots/desktop-board.zh-CN.png)

*配图使用示例数据。界面语言跟随系统，中文或英文。*

## 对话历史与分支

会话树展示 Claude Code 和 Codex 对话中的 prompt 和分支，包括之前没有继续的分支。
选中一个节点可以阅读历史，也可以在新终端中从那里接着聊。正在运行的会话同样可以复制一份，保留上下文，尝试另一个方向。

![会话树中的对话分支，以及选中节点的内容预览](docs/screenshots/session-tree.zh-CN.png)

从历史节点继续时，FleetView 会优先恢复已有会话；如果需要新建分支，就生成一份包含该节点之前历史的会话文件，
原始记录保持不变。Claude 的实现内置在应用中，移植自
[treeflow](https://github.com/nitpicker55555/Agent-Treeflow) 的分支算法；从 Codex 历史节点继续则直接使用 treeflow，它是 FleetView 的必要依赖。

按 **⌘K** 搜索本机的 Claude Code 和 Codex 对话记录，按 **Tab** 在看板终端、当前对话和全部历史之间切换搜索范围。
把搜索结果拖到看板上，就能从对应位置继续对话。新卡片沿用这段对话原来所在卡片的名字；从较早的位置另开分支时，名字后面加 ` ⑂`。

删除的卡片按项目保留。点项目标题栏上的归档按钮，会在同一个面板里列出它们，拖回看板即可继续。

搜索索引会保留已收录的对话内容。即使原始记录后来被删除，仍然可以搜索、阅读，并重建成可继续使用的会话。

## 终端管理与协作

每个终端对应一张卡片，显示状态、最后一条 prompt、token 消耗和运行时长。卡片按项目分组；
把一张卡片拖到另一张上，可以将相关终端归为一个 cluster。卡片也可以连同对话一起移到其他项目。

暂时不看的终端可以点标题栏上的「隐藏」按钮。窗口关掉，agent 在后台继续运行：卡片照常显示状态，
多一个划掉的眼睛标记；点卡片会在原来的位置重新打开窗口，接上同一个会话。隐藏的终端不占绘制和窗口内存，
重启 FleetView 后仍然保持隐藏。直接关窗口则仍然会结束其中的 agent。

附带的 `project-manager` 命令行工具通过 FleetView 的 HTTP API 列出终端、读取输出、发送输入。
agent 可以用它查看另一个 agent 的进度、回应权限询问，或交给它下一项任务。
仓库的 `.claude/skills/` 中提供了相关 skill。

```bash
project-manager ls                 # 列出终端、状态、token 和最后的 prompt
project-manager ls -p FleetView    # 按项目筛选
project-manager show <sel> -l 60   # 查看终端最近的输出
project-manager send <sel> "继续"   # 发送指令
project-manager whoami             # 查看当前所在的终端
project-manager check              # 找出以报错结束的会话
project-manager restore <会话 id>   # 恢复已关闭的对话，并接着运行 agent
```

`restore` 接受 Claude 或 Codex 的会话 id，也可以只给前 8 位，把这段对话放回看板并恢复 agent：
原来的卡片不管是关闭了还是删除了，都在那张卡片里恢复；没有卡片的，在对话当时所在的文件夹新建一张。
对话还开着时只会提示，不会再开一个。

这些命令也能连接另一台 Mac 上的 FleetView。用 `project-manager peers` 发现网络中的实例，
再通过 `-u <url>` 指定要连接的地址。

## 其他 agent CLI

Claude Code 和 Codex 是内置支持的。其他 agent CLI 通过 **adapter** 接入：一个 JSON 文件，写明用什么命令启动、
怎样得知它的状态、怎样恢复对话。之后它的卡片同样会显示运行中、需要你和空闲，重新打开时回到原来的对话。
聊天视图、搜索、会话树和 token 统计仍然只支持 Claude Code 和 Codex。

已经会向 [herdr](https://herdr.dev) 上报状态的 CLI，写几行就能接入；其他 CLI 可以在自己的 hook 里上报：

```bash
~/.fleetview/bin/fleetview-agent report --agent mycli --state working
```

编写方法见 [Adapters/README.md](Adapters/README.md)（英文）。adapter 可以直接在运行中的 FleetView 里试，不用编译；
提 PR 时也只需要这一个文件。

## Generative UI 面板

agent 可以根据当前任务生成一个面板，用来展示进度、图表、测试结果，或汇总多个 agent 的运行情况。
将自包含的 HTML 页面写入 `~/.fleetview/ui/panel.html` 后，它就会出现在桌面看板和手机仪表盘的顶部，
修改页面后会自动刷新。

面板支持动态更新数据，也可以直接调用 FleetView 暴露的 API，实时拉取 agent 的活跃数据：

- **展示任务数据：** agent 将进度或结果写入 `~/.fleetview/ui/panel.json`，面板通过 `GET /panel-data`
  定时读取，更新页面中的对应内容。
- **查看 agent 活动：** 面板通过 `GET /state` 获取各终端的当前状态、最后一条 prompt、token 消耗、
  距上次活跃的时间和运行时长。可以据此统计有多少 agent 正在工作、空闲或等待回复，也可以按项目汇总。

面板由 FleetView 自身的 Web 服务提供，页面中的 JavaScript 可以直接使用 `fetch('/state')` 或
`fetch('/panel-data')`。仓库里的[示例面板](examples/fleet-panel.html) 每 1.5 秒拉取一次 `/state`，
刷新状态统计和 token 图表，可以在它的基础上修改。

每个 FleetView 实例共用一个面板。写入新的 `panel.html` 会替换当前页面，删除文件则会隐藏面板。

![Generative UI 面板，展示 agent 实时状态统计和各项目的 token 消耗](docs/screenshots/generative-ui.png)

*示例面板通过 `/state` 读取当前 FleetView 的实时数据。*

## 手机访问

FleetView 在 Mac 上提供 Web 仪表盘，通过局域网或 Tailscale 就能访问，无需账号，也不用单独部署服务。

对话以聊天形式显示，方便在手机上阅读 agent 的执行过程、回应权限询问和发送新消息。
需要操作 CLI 选择器、查看 diff 或直接输入时，也可以打开实时终端界面。

页面顶部显示信号格和到 Mac 的往返延迟，Mac 没有响应时显示「离线」。点一下可以看到连接方式：本机、局域网，
还是经 Tailscale 直连或中转。

文件支持双向传递：从手机上传照片或文件作为 prompt 的附件；在 Mac 上运行 `fleetview-send report.pdf`，
则会把文件放入仪表盘的文件托盘，方便在手机上查看 agent 生成的报告或其他产物。

<p>
  <img src="docs/screenshots/mobile-board.zh-CN.png" width="320" alt="手机尺寸的 FleetView Web 仪表盘，展示各 agent 的状态">
  <img src="docs/screenshots/mobile-chat.zh-CN.png" width="320" alt="手机尺寸的 FleetView 聊天视图，展示对话历史和回复输入框">
</p>

*Web 仪表盘与一段对话，使用手机尺寸的浏览器窗口截图。*

## 环境要求

- macOS 14+
- Claude Code 和／或 Codex CLI，或者其他有 [adapter](Adapters/README.md) 的 agent CLI
- 部署需要 `tmux`，用于在重启 FleetView 后保留终端会话。源码安装脚本 `--install` 会通过 Homebrew 自动补装，无法运行 tmux 时会停止部署。使用预编译版时，请在首次启动前执行 `brew install tmux`。
- 远程终端访问还需要 `ttyd`（`brew install ttyd`）。
- 从 Codex 历史节点继续对话需要 [treeflow](https://github.com/nitpicker55555/Agent-Treeflow) 0.2.0 或更新版本。源码安装脚本 `--install` 会在它缺失或损坏时通过 pipx 自动安装，无法运行时会停止部署。使用预编译版时，请执行
  `brew install pipx && pipx install git+https://github.com/nitpicker55555/Agent-Treeflow.git`。

## 安装

从 [Releases](../../releases) 下载 `FleetView.app`，或从源码构建：

```bash
git clone https://github.com/nitpicker55555/FleetView.git
cd FleetView
./scripts/package_app.sh --install  # 构建并复制到 /Applications
```

## 本地数据与会话

FleetView 将应用状态、搜索索引、日志、传输的文件和自定义面板保存在 `~/.fleetview/`。
对话历史从 `~/.claude/projects/` 和 `~/.codex/sessions/` 读取；创建分支时会生成独立会话，不修改原始记录。

默认情况下，退出 FleetView 后 tmux 会话会继续运行，下次启动时重新连接。关闭终端会停止其中运行的会话。
如果希望退出应用时一并关闭所有终端，可以在设置中开启该选项。

`~/.fleetview/logs/` 中是审计日志，每天一个 JSON Lines 文件，FleetView 不会删除。它记录看板上和通过仪表盘发生的操作：
终端的创建、打开、改名和删除；每条 prompt 的前 120 个字符；在 FleetView 终端里输入的命令（token 会被遮盖）；
以及每个浏览器或命令行客户端的设备、地址和所做的操作，包括上传、下载、读取的文件、浏览的目录，
以及从另一台 Mac 运行的 `project-manager` 命令。可以在 `~/.fleetview/logging.json` 中调整记录内容，
例如 `"promptPreview": false` 或 `"shellCommand": "argv0"`，只写需要修改的项即可。

FleetView 会为 Claude Code 和 Codex 安装状态 hook。Codex 要在你信任这些 hook 之后才会运行它们，
FleetView 重写 hook 配置时会保留这份信任。可以通过 **FleetView → 卸载状态钩子（Claude + Codex）** 移除 hook。

## 网络访问

仪表盘和 API 监听所有网卡，使用未加密、无身份认证的 HTTP。能访问该端口的设备就能读取对话并向终端发送输入。
请在可信网络或 Tailscale 中使用，避免将端口暴露到公共网络。通过 `project-manager` 访问时也一样。

FleetView 最多每六小时检查一次 GitHub Releases。可以在 `~/.fleetview/logging.json` 中设置
`"updates": false` 来关闭更新检查。
