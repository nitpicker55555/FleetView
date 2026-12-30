# 其他 agent CLI 的 adapter

| | |
|---|---|
| 文档类型 | 设计文档 |
| 创建日期 | 2026-12-30 |
| 最后更新 | 2026-12-30 |
| 状态 | 已实现，未部署 |
| 对应代码版本 | 基于 `e5b0994` |
| 待决事项 | 文末「没有做的」 |

FleetView 只认识 Claude Code 和 Codex，而且这两个写死在 Swift 里（`AgentKind` 枚举、hook 安装器、rollout 轮询）。
想支持第三个 CLI，就得读懂 `AppState`。这份文档说明现在怎样用一个 JSON 文件接入，以及为什么这样分界。
编写 adapter 的步骤在 [Adapters/README.md](../../Adapters/README.md)，这里不重复。

## 分界：不读对话记录的部分归 adapter

卡片上的功能分两类。识别 agent、显示状态、显示最后一条 prompt、恢复对话、复制分支，只需要知道 CLI 当前在做什么、用什么命令
回来，每个 CLI 都能用同样的几个字段说清。聊天视图、搜索、会话树、token 统计、commit 归属都要解析对话记录，
每个 CLI 的格式不同，还会随版本变，只能写代码。

所以 adapter 只管第一类，而且是数据：

- 贡献者手边有那个 CLI，却未必会 Swift；写 JSON 就能在自己运行中的 FleetView 里试（`~/.fleetview/adapters/`，约 3 秒内自动重新读取）。
- 一个 adapter 写错，只影响它自己。加载时逐个校验，坏的跳过，原因列在 `GET /adapters`。
- Claude Code 和 Codex 没有改写成 adapter。它们的 hook、信任和重连逻辑是一个个事故修出来的，改写只有风险。

## 状态从哪里来

参考了 [herdr 的 agent 文档](https://herdr.dev/zh-cn/tui/docs/agents/)：CLI 自己上报优先，屏幕识别兜底。按优先级有三种：

1. **`"reports": "herdr"`。** 有些 CLI 已经会运行 `$HERDR_BIN_PATH pane report-agent …`。FleetView 替 herdr 接这条命令，CLI 一行都不用改。
2. **`"reports": "fleetview"`。** CLI 的 hook 里运行 `~/.fleetview/bin/fleetview-agent report …`，用 `FLEETVIEW_TERM_ID` 找到卡片。
3. **`"screen"`。** 每秒取一次屏幕底部 15 行，用正则匹配。先判断 blocked，再判断 working，都不中就是空闲。

上报比读屏幕准，前提是每次变化都报。很多 CLI 的 hook 有「开始」和「结束」，却没有「被打断」和「授权被拒」，漏一次，
卡片就一直停在运行中；herdr 对 Droid、Devin、Qoder 等因此只用 hook 报会话，状态仍看屏幕。所以只有带 `--state` 的上报
才会停止读屏幕，只报会话的不会，两者可以一起用。

三种最终都变成同一个 `AgentReport` 或状态，由 `AdapterCoordinator` 落到卡片上。

### 上报通道

`fleetview-agent` 只把参数以 NUL 分隔写进 `~/.fleetview/events/agent-*.agent`，解析全在 Swift。这样：

- 上报很快（实测中位 3.3 ms）。有的 CLI 只等 0.65 秒，超时就丢掉这次上报。
- 任何内容都不用转义，prompt 里的引号和换行原样送达。
- 和 hook 事件走同一个队列、按时间排序，「命令开始」不会排在它的第一次上报之后。

### herdr 变量只在那一条命令期间存在

最简单的做法是给每张卡片都设 `HERDR_ENV=1`，但那等于告诉卡片里所有程序「你在 herdr 里」，herdr 自己和装了 herdr hook 的
Claude 都会信。所以由 zsh 的 preexec 在识别到对应命令时设置，precmd 里取消。命令列表在 `~/.fleetview/shell/adapters.zsh`，
每条命令前重新读取，adapter 更新后不用重开终端。代价是只支持 zsh。

## 卡片归谁

一张卡片里可能同时有几个 agent 在说话：前台 agent 的工具调用里运行 `claude -p`，后者的 hook 带着同一个 `FLEETVIEW_TERM_ID`。规则是：

- shell 报告过「命令开始」，就能确定谁在前台，其他 agent 的事件一律忽略，直到「命令结束」。
- FleetView 重启后没听到「命令开始」，以最后说话的为准。如果仍按「先到先得」，那次 `claude -p` 会让卡片永远变成 Claude 的。
- agent 被杀掉时不会上报。zsh 的 precmd 会说；另外每 5 秒检查一次 shell 是否回到前台，比较的是 pty 的前台进程组，
  因为 bash 脚本启动的 agent 在 tmux 的 `pane_current_command` 里显示为 `bash`。

## `agentKind` 保持 `.unknown`

新 agent 记在 `TerminalSession.adapted`（可选字段），而不是给 `AgentKind` 加一种。`terminals` 是作为一个数组整体解码的：旧版本读到不认识的枚举值，
整个数组都会失败，被当成没有终端，下一次保存就覆盖掉整块板子（[2026-08-19 的事故](2026-08-19-state-json-wipe.md)）。
多出来的键旧版本会忽略。

代价是代码里判断「这张卡有没有 agent」要用 `hasAgent`，不能再看 `agentKind != .unknown`。

## 恢复命令

恢复命令来自 CLI 上报或 adapter 模板，会被输入到用户的 shell，所以按参数数组保存，输入前逐个加引号。有控制字符、第一个词不是普通命令名、超过 64 个参数或
8 KiB 的一律拒绝。来自 `state.json` 的也重新检查一次。

对话留在启动它的文件夹里。卡片移到别的项目后，恢复命令前面加 `cd <原文件夹> &&`。

## 验证

- `swift run FleetViewAuditTests`：格式校验、命令行识别、两种上报、屏幕规则、指南里的示例；上报脚本用真的 bash 跑，环境变量函数用真的 zsh 跑。
- 端到端：在独立的 HOME 和 tmux socket 里只驱动 `AppState`（不启动 App），用一个会向 herdr 上报的真实 CLI（离线演示模式）走完
  别名启动、运行、等待授权、关闭后重开、被 SIGKILL、移除后按会话 id 还原；屏幕规则用一个脚本写的假 CLI。
- 真实 `state.json` 的副本读出来数量不变；写入三张 adapter 卡片后，用 `e5b0994` 编译的旧版本读，终端数也不变。
- 没有验证：在部署后的 App 里使用；更多真实 CLI。

## 没有做的

- **herdr 的 socket 协议。** 只有直接连 socket 的 CLI 才需要，接的时候再说。
- **bash 和 fish 的 herdr 变量。** 现有的 shell 集成本来就只有 zsh。
- **移除卡片抽屉。** 它按对话记录列出内容，adapter 卡片没有；`project-manager restore <session>` 可以还原。
- **聊天视图。** 需要各 CLI 的对话记录，等有人要接时再定接口。
