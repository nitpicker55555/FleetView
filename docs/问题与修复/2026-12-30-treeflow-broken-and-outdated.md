# Codex 的历史节点打不开：treeflow 只剩一个启动文件，而且版本太旧

| 字段 | 说明 |
|---|---|
| 发现日期 | 2026-12-30 |
| 状态 | 已修复（未部署） |
| 影响 | 从会话树或搜索结果打开 Codex 节点全部失败；换成 GitHub 上的旧版 treeflow，也会丢掉回退之前的对话。Claude 不受影响 |
| 对应代码版本 | `e5b0994` |
| 修复 | `scripts/package_app.sh`（`require_fleetview_treeflow`）、`Search/SearchOpen.swift`；格式适配在 treeflow 0.2.0 |

## 现象

`treeflow` 命令存在，一运行就报 `ModuleNotFoundError: No module named 'treeflow'`。FleetView 只检查命令在不在，所以照样去调用，再把 Python 的报错显示给用户。

## 根因

1. **只查存在，不查能不能运行。** treeflow 是以可编辑模式（`pip install -e`）装的，源码目录后来被移走，pipx 的启动文件还在。
2. **依赖是可选的。** 安装脚本在最后问一句要不要装，而且用 `pip3 install`，Homebrew 的 Python 会拒绝（PEP 668）。
3. **GitHub 上的 treeflow 读不懂现在的格式。** 用 Claude Code 2.1.340／2.1.358 和 Codex 0.173／0.180 实际跑出来的结果：
   - Codex 的分叉和 Esc Esc 回退用 `history_base` 引用前文，旧版不认，回退过的会话只剩回退之后的几轮；
   - Codex 会把旧会话压缩成 `.jsonl.zst`，旧版看不见；
   - Claude 的项目文件夹名把每个非字母数字字符都换成 `-`，旧版只换 `/` 和 `_`，路径里有点、空格或中文就找不到。

## 修复

- `--install` 像对待 tmux 一样要求 treeflow：运行 `treeflow --version`，没有就用 pipx 安装，坏了就先卸载再装，还是不能运行就停止部署。
  不用 `pipx install --force`：pipx 用 uv 建虚拟环境时，遇到已有的环境会直接失败。
- 打开节点失败时再问一次 `treeflow --version`。答不上来就是损坏或太旧，提示里直接给出重装命令。`--version` 是 0.2.0 才有的，一个问题同时判断两种情况。
- stdout 和 stderr 分开读，treeflow 的提示不会混进 JSON。
- 每次都明确传 `CODEX_SESSIONS_DIR`，因为 treeflow 0.2.0 会跟随 `CODEX_HOME`，而它可能是 FleetView 从启动它的 shell 继承来的。

## 验证

- treeflow：本地假模型服务接住真 CLI 的请求。四个版本各造一段带分叉和回退的对话，从每个节点恢复，模型收到的正好是到该节点为止的历史；Codex 会话压缩后重跑一遍，结果相同。再用真实会话的副本随机抽查，Claude 26 个节点、Codex 19 个节点全部正确。
- 安装检查：用假的 `pipx` 和 `treeflow` 跑了正常、缺失、损坏、太旧、升级后仍旧、安装失败、装完仍坏七种情况。
- `SearchOpen.planCodexNode`：在隔离的 HOME 里打开压缩过的、回退前后的节点，以及 treeflow 损坏和缺失时的提示。

## 没有覆盖

- FleetView 自己的 Codex 会话树和搜索索引仍然只读 `.jsonl`，压缩过的旧会话不会出现在树里，也不会新进索引。
