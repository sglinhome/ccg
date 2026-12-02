# CCG v2 (Claude · Codex · Gemini)

通用多模型工程协作技能与加固版 Magpie Gateway 编排工具。

## 双模式架构

1. **Pi 原生 `Agents` 预设模式（推荐）**
   - 在支持多角色预设的 Pi 环境中，直接沿用用户配置的 `Planner → Worker → Reviewer`（`Advisor` 按需）角色会话。
   - `Planner` / `Reviewer` 严格保持只读，`Worker` 独立施工验证，主控只做对齐、冻结范围与汇总，不默认启动外部 HTTP 网关脚本。
2. **Standalone Magpie Gateway 4 组模式**
   - 适用于单会话客户端或显式按需调用，内置 4 个角色路由组映射：
     - `planModel`: `group/planner`（架构与 Pre-Mortem 风险预演）
     - `frontendModel`: `group/gemini`（前端组件、交互与样式）
     - `codeModel`: `group/coder`（后端接口、工程实现与反过度设计）
     - `reviewModel`: `group/reviewer`（独立 Diff 审查）

## 安装

### macOS / Linux
```bash
curl -fsSL https://raw.githubusercontent.com/sglinhome/ccg/main/install.sh | bash
```

### Windows (PowerShell)
```powershell
irm https://raw.githubusercontent.com/sglinhome/ccg/main/install.ps1 | iex
```

> 若目标目录已有本地定制（如专属项目规则），请先备份再手动合并，避免覆盖。

## Standalone 配置与用法

创建 `~/.ccg.json`（macOS/Linux 执行 `chmod 600 ~/.ccg.json`）：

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

### 常用命令

```bash
# 1. 多模型互博定方案（Planner vs Coder）
python3 scripts/ccg.py debate -p "需求与约束" -f "app.py" --allow-insecure-http

# 2. 前端专组实现（Gemini）
python3 scripts/ccg.py frontend -p "实现登录表单组件" -f "src/App.tsx" --allow-insecure-http

# 3. 按角色技术咨询（planner / frontend / coder / reviewer）
python3 scripts/ccg.py consult --role coder -p "并发锁设计建议" --allow-insecure-http

# 4. 独立 Diff 审查（Reviewer）
python3 scripts/ccg.py review -r "/path/to/repo" --allow-insecure-http
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/ccg.ps1 -Mode debate -Prompt "需求与约束" -ContextFile "app.py" -AllowInsecureHttp
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/ccg.ps1 -Mode frontend -Prompt "实现登录表单组件" -ContextFile "src/App.tsx" -AllowInsecureHttp
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/ccg.ps1 -Mode consult -Role coder -Prompt "并发锁设计建议" -AllowInsecureHttp
powershell -NoProfile -ExecutionPolicy Bypass -File scripts/ccg.ps1 -Mode review -RepoPath "C:\path\to\repo" -AllowInsecureHttp
```

*(如使用 HTTPS 网关则无需传 `--allow-insecure-http` / `-AllowInsecureHttp`；局域网受信任 HTTP 网关也可设置 `CCG_ALLOW_INSECURE_HTTP=1`。)*

## 内置安全与可靠性守卫

- **敏感文件与内容拦截**：启发式拦截 `.env`、`.ssh`、`.git`、`.ccg.json`、私钥、Bearer Token、明文密码/API Key 及符号链接路径。
- **传输安全守卫**：默认要求 HTTPS，明文 HTTP 必须显式 opt-in；拒绝包含账号密码、query 或非法 scheme 的 URL。
- **Git 审查完整性校验**：基于 `git diff --raw -z --patch` 校验二进制/子模块（模式 `160000`）、无效 UTF-8、收集前后工作区变化竞态及长度预算（上下文 24,000 字符、Git 材料 30,000 字符），超限直接拒绝，不静默截断。
- **严格退出码**：请求失败、空回、截断（非 `stop`）或审查出现 `[Blocker]` / `[Concern]` / `[INCOMPLETE]` / 缺少独立 `LGTM` 行时均返回非零退出码 `1`。

## 离线回归测试

测试全部使用临时目录与内存模拟响应，不访问真实网关：

```bash
python3 -m unittest discover -s tests -v
python3 -m py_compile scripts/ccg.py
bash -n install.sh
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests/offline.ps1
```
