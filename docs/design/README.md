# 设计文档（Design Docs）

FleetView 的设计文档存放目录。每份文档在实现之前先写，实现之后保留为历史记录 —— 因此文档不删、不覆盖，只追加新版本。

## 命名约定

```
YYYY-MM-DD-<主题>.md
```

日期是**文档创建日期**（不是最后修改日期），保证 `ls` 天然按时间排序。同一主题的重大改版另起一份新文档，并在旧文档顶部标注 `已被 <新文档> 取代`。

## 文档头

每份文档开头必须有一个元信息表，至少包含：

| 字段 | 说明 |
|---|---|
| 文档类型 | 设计文档 / 调研 / 决策记录 |
| 创建日期 | `YYYY-MM-DD` |
| 最后更新 | `YYYY-MM-DD` |
| 状态 | 草案 / 已确认 / 实现中 / 已实现 / 已废弃 |
| 对应代码版本 | 写作时的 git commit（便于日后判断文中行号是否还有效） |
| 待决事项 | 指向文末需要拍板的开放问题 |

## 索引

| 日期 | 文档 | 状态 | 摘要 |
|---|---|---|---|
| 2026-07-27 | [审计日志规范 v1](2026-07-27-audit-logging-spec.md) | 已实现 | 结构化 JSONL 审计日志：终端/集群/项目生命周期、shell 命令、Agent 会话（只存 transcript 指针）、Web 访问与地理位置、UI 点击、Panel 版本归档 |
| 2026-07-28 | [审计日志实施：分层拦截架构](2026-07-28-audit-logging-implementation.md) | 已实现 | 意图 + 状态 diff 双层拦截，视图层零打点；模块划分、测试策略、实测记录 |
| 2026-08-19 | [state.json 被清空事故](2026-08-19-state-json-wipe.md) | 已修复 | 给已上盘结构体加了个非可选字段 → 整个 `Persisted` 解码失败 → 当成全新安装 → 覆盖掉全部项目/终端/notes。规则：新字段必须 Optional；解码要逐字段容错。附审计日志重放恢复的做法 |
| 2026-08-23 | [macOS TCC 权限排障](2026-08-23-tcc-permissions.md) | 已解决（辅助功能待处理） | 反复索权的根因是 ad-hoc 签名——身份就是二进制哈希，每次重装都作废。换固定证书后旧授权全部对不上：`auth_value` 是 2 但 csreq 没重写。**关键操作是删掉重加，不是切开关**。含 csreq 比对、验证手段、三次错误判断的复盘 |
| 2026-09-26 | [提交确认 + 分层项目历史](2026-09-26-send-and-project-history.md) | 已实现 | Codex 把"文字后紧跟 Enter"当粘贴，Enter 变换行 → 留间隔、看输入框、没走就再按，`/type?wait=1` 报告结果；copy-mode 吞键同修。`project-manager projects/history/session/search` 四层读历史，每层有上限，项目从会话 cwd 推出 |
| 2026-10-01 | [Codex subagent 的 hook 归属与 hook 信任](2026-10-01-codex-worker-hooks.md) | 已修复 | Codex 自带的 subagent 继承 `FLEETVIEW_TERM_ID`，每个 hook 把卡改绑到 subagent 的 rollout，codex master 两天 20,477 次；按 cwd 猜 rollout 让空闲的 Codex 卡显示 running。修复 `6b1510a`。部署时发现重启会删掉 Codex 记在 config.toml 围栏里的 hook 信任，修复 `d5e1d5c` |
| 2026-12-25 | [iOS 原生客户端](2026-12-25-ios-client.md) | 实现中 | 全原生 SwiftUI（iOS 18）：共享 `FleetViewClient` 线协议类型；扫码配对 + 设备 token（`requireAuth` 开关）；WebSocket「门铃」只通知变化、数据仍走现有 ETag/长轮询；`/term` 用 PTY 跑 `tmux attach` 给 SwiftTerm；连接管理器并发探测 LAN/Tailscale 并核对 machine.id；无付费账号时用本地通知/ntfy，APNs、中继、登录在后 |
