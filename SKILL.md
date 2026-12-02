---
name: ccg
description: >-
  CCG (Claude · Codex · Gemini) scope-aware multi-model collaboration workflow:
  align, optionally cross-critique, implement within authorization, and run an
  independent diff review. Supports both Pi-native Agents presets
  (Planner / Worker / Reviewer / Advisor) and Standalone Magpie Gateway 4-role
  groups (group/planner, group/gemini, group/coder, group/reviewer). Activate
  whenever the user mentions "ccg" / "/ccg", wants multiple perspectives,
  a verified plan before coding, frontend/backend delegation, or a senior diff review.
---

# CCG v2：按任务范围协作的多模型工作流

CCG 是一套「先对齐、按需交叉评议、小步实施、独立审查」的工程协作规范，支持两种运行模式（**优先适配宿主原生能力**）：

1. **Pi 原生 `Agents` 预设模式（在支持角色预设的 Pi 环境中默认优先）**：
   沿用用户在 Pi 中预设的 `Planner → Worker → Reviewer`（`Advisor` 按需），主控只负责对齐、派单、冻结范围与汇总，**不另建模型表，也不默认回退到外部 HTTP 脚本**。
2. **Standalone Magpie Gateway 4 组模式（用于单会话客户端或显式指定 CLI 路径）**：
   通过 `scripts/ccg.py` / `scripts/ccg.ps1` 编排 Magpie 的 4 个角色路由组：
   - **Planner (`group/planner`)**：主控 / 架构编排与失败预演（Pre-Mortem）
   - **Frontend (`group/gemini`)**：前端组件、页面交互与样式（`frontend` 模式 / `consult --role frontend`）
   - **Coder (`group/coder`)**：后端接口、业务逻辑与工程反驳（`debate` / `consult --role coder`）
   - **Reviewer (`group/reviewer`)**：独立代码审查，严格分级输出 `[Blocker]` / `[Concern]` / `[Nit]`（`review` 模式）

> 提示：CCG 名称中的 Claude / Codex / Gemini 仅表示角色视角，不构成对上游实际模型家族的背书；提到 `ccg` / `/ccg` 仅代表选用本方法，本身不自动授予修改文件或外发敏感材料的权限。

## 1. 任务分级与调度原则（不机械套流程）

| 任务类型 | 推荐流程 |
| --- | --- |
| **单纯问答 / 事实核对 / 咨询** | 主控直接基于本地证据回答；需要额外视角且范围已授权时才咨询 `Advisor` / `consult`，不启动全流程。 |
| **仅规划** | 调度 `Planner`（复杂问题可与 `Coder` / 只分析的 `Worker` 交叉评议），交付清晰计划后停止，不擅自施工。 |
| **仅审查 / `ccg review`** | 将明确变更范围交给新会话 `Reviewer`（或 `review` 模式），未获修复授权不改代码。 |
| **简单代码任务** | 单文件小改（约 ≤ 20 行且不涉及安全/网络/数据结构/未知根因）：跳过互博，直接小步实施并验证，必要时做一次 `Reviewer` 审查。 |
| **大型 / 复杂 / 高风险任务** | 完整 4 阶段：对齐 → `Planner` 与 `Worker/Coder` 交叉评议并冻结方案 → 分派前后端小步施工与验证 → 新会话 `Reviewer` 独立审查。 |

已明确确认的计划和施工授权持续有效，不反复追问“是否继续”；仅在目标/验收存在实质歧义、范围扩张、发现未授权高风险/不可逆变更或用户指定确认点时暂停确认。

## 2. 角色权限与独立审查边界

### 2.1 在 Pi 原生多 Agent 环境中
- **只读与施工分离**：`Planner`、`Reviewer`、`Advisor` 保持只读工具（`read/grep/find/ls`），不改文件、不跑写命令；真正的代码修改与测试验证交由独立的 `Worker` 会话执行。
- **交叉评议真实性**：参与评议的 `Worker` 仅作工程反驳（最小改动、边界遗漏、反过度设计），不自行进入施工。两份初稿仅算并行意见，双方互相评议后才称完成交叉评议；单方失败、空回或截断须如实注明降级。
- **独立审查与身份核验**：`Reviewer` 必须使用新独立会话，施工方不得自审通过。核验实际调度的 provider/model 与施工身份不冲突；持久派单保留运行时强制身份排除，无候选或记录不足时按实报告阻塞，不擅自改链绕过。

### 2.2 在 Standalone Magpie Gateway 模式中
当宿主没有原生多 Agent 预设，或用户显式指定 CLI/网关路径时，按需调用脚本（Windows 用 `ccg.ps1`，macOS/Linux 用 `ccg.py`）：

- **Phase 2 方案互博（`Planner` vs `Coder`）**：
  ```bash
  python3 "<SKILL_DIR>/scripts/ccg.py" debate -p "<任务与约束>" [-f "<文件1>" "<文件2>"]
  ```
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "<SKILL_DIR>/scripts/ccg.ps1" -Mode debate -Prompt "<任务与约束>" [-ContextFile "<文件1>","<文件2>"]
  ```
  汇总为一份简洁中文步骤计划，**等待用户确认后再改文件**。
- **Phase 3 前端委托（`Frontend / Gemini`）与技术咨询（按角色）**：
  ```bash
  python3 "<SKILL_DIR>/scripts/ccg.py" frontend -p "<前端页面/组件需求>" [-f "<相关文件>"]
  python3 "<SKILL_DIR>/scripts/ccg.py" consult --role coder -p "<后端实现/排障问题>" [-f "<相关文件>"]
  ```
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "<SKILL_DIR>/scripts/ccg.ps1" -Mode frontend -Prompt "<前端页面/组件需求>" [-ContextFile "<相关文件>"]
  powershell -NoProfile -ExecutionPolicy Bypass -File "<SKILL_DIR>/scripts/ccg.ps1" -Mode consult -Role coder -Prompt "<后端实现/排障问题>" [-ContextFile "<相关文件>"]
  ```
- **Phase 4 独立 Diff 审查（`Reviewer`）**：
  ```bash
  python3 "<SKILL_DIR>/scripts/ccg.py" review -r "<REPO_DIR>" [-f "<补充文件>"]
  ```
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File "<SKILL_DIR>/scripts/ccg.ps1" -Mode review -RepoPath "<REPO_DIR>" [-ContextFile "<补充文件>"]
  ```

> **HTTP 传输安全**：脚本默认拒绝明文 HTTP；若在受信任的局域网使用 HTTP 网关（如 `http://10.89.10.199:3425/v1`），需显式传入 `--allow-insecure-http` / `-AllowInsecureHttp` 或设置环境变量 `CCG_ALLOW_INSECURE_HTTP=1`。

## 3. 审查结论与交付标准
- **`[Blocker]`**：必须修复并复测后方可交付。
- **`[Concern]`**：修复，或向用户明确说明原因、影响与处置方案。
- **`[Nit]`**：可选优化。
- 缺少材料、回复空白/截断、调用失败或无明确 `LGTM` 结论时，按不完整/未通过处理，不把降级结果包装成“已通过”。

## 4. 材料与安全边界
- 发送上下文或 `git diff` 前须核对范围、最小化材料并脱敏，严禁发送 `.env`、私钥、Token、密码或无关用户数据。
- 脚本内置启发式敏感路径/密钥拦截、符号链接拦截、Git 子模块与工作区竞态检测及长度预算守卫；命中拦截时应缩小范围或脱敏，**不要关闭守卫**。
- 详细配置优先级、Standalone 限制与离线回归测试方法见同目录 [README.md](README.md)。

## 5. Standalone 配置（`~/.ccg.json`）

```json
{
  "baseUrl": "http://10.89.10.199:3425/v1",
  "apiKey": "YOUR_GATEWAY_KEY",
  "planModel": "group/planner",
  "frontendModel": "group/gemini",
  "codeModel": "group/coder",
  "reviewModel": "group/reviewer",
  "timeoutSec": 120
}
```
*(macOS/Linux 须 `chmod 600 ~/.ccg.json`；环境变量 `MAGPIE_BASE_URL`、`MAGPIE_API_KEY` 与 CLI 参数可按需覆盖。)*
