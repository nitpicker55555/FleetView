# 同时在局域网和 Tailscale 上的 Mac 在设备列表里出现两次

| 字段 | 说明 |
|---|---|
| 发现日期 | 2026-12-30 |
| 状态 | 桌面端已修复（未部署）；`project-manager peers` 已生效 |
| 影响 | 顶部设备切换条和 `project-manager peers` 把同一台 Mac 列成两台 |
| 对应代码版本 | 在生产包 build 333 上发现；修复基于 main `4084d88` |
| 修复 | `Remote/PeerFleet.swift`、`State/AppState.swift`、`UI/PeerBoard.swift`、`scripts/project-manager`；测试 `Tests/FleetViewPeerTests/run.sh` |

## 根因

扫描的目标是本机子网里的每个地址，加上 Tailscale 报告的在线节点。结果按 `地址:端口` 区分，所以一台 Mac
有几个能连通的地址就出现几次。比如一台 MacBook Air 同时应答 `192.168.1.6` 和
`100.64.0.6`（示例地址）。`/state` 从 2026-11-09 起带有
`machine.id`（硬件加账号的哈希，从哪个地址访问都一样），但扫描没有用它。

## 修复

- 按 `machine.id` 加端口合并。同一台 Mac 上的另一个账号，或另一个端口上的实例，仍然单独列出。
- 保留局域网地址（Tailscale 断开时也能用），其余地址在桌面端放进悬停提示，在命令行显示为 `also at …`。
- 没有 `machine.id` 的旧版 FleetView，只有项目和终端的 id 完全一致才合并。只是部分重合不合并，
  因为复制过 `state.json` 的两台机器也会部分重合，而漏掉一台比多列一次更糟。
- 选中的设备按机器识别：重新扫描后地址变了会跟到新地址；原地址还能用就不动，避免页面重载。

## 验证

`Tests/FleetViewPeerTests/run.sh` 13 项通过，命令行的同类情形 6 项通过。用生产的扫描代码在真实网络上对比：
修复前 Air 出现两次，修复后一次。

测试程序直接访问局域网地址会立刻得到 `-1009`：macOS 的本地网络权限不放行未签名的命令行程序，curl 不受影响。
所以对比时 Air 的局域网应答是先用 curl 取好再交给扫描代码的。
