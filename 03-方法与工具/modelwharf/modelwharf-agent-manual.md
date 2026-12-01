# modelwharf 本地网关 · Agent 操作手册（Windows + Claude Code）

> 本手册面向**有本机命令执行能力的 AI 助手**（Claude Code / Codex CLI / Cursor Agent 等）。
> 人类用户把本文件交给助手，助手按 §1–§12 顺序执行即可完成：安装 modelwharf → 导入 Trae 登录态 → 生成 API Key → 接入 VS Code 里的 Claude Code → 端到端验证。
> 本文所有命令均为 **Windows PowerShell 5.1** 语法，可直接复制执行。

---

## 0. 任务目标与完成标准

目标：把 ModelWharf 装成本机常驻服务，将本机已登录的 Trae 积分暴露为 OpenAI / Anthropic 兼容 API，并接入 Claude Code。

全部满足才算完成：

- [ ] `GET http://127.0.0.1:8317/health` 返回 `{"ok":true,...}`
- [ ] 至少导入 1 个上游账号（Trae），`GET /admin/api/accounts` 中有可用账号
- [ ] 模型已同步，`GET /admin/api/models` 非空
- [ ] 已生成 `wh-` 开头的 API Key
- [ ] `POST /v1/chat/completions` 能正常返回文本
- [ ] VS Code 中的 Claude Code 能正常对话（或已写入配置并完成重启，等待用户验证）
- [ ] 如用户要求，已配置开机自启

---

## 1. 执行前核对（本机已确认）

| 项目 | 要求 | 本机现状 |
|---|---|---|
| Node.js | **≥ 22.19（硬性）** | v22.23.5 ✅ |
| npm | 随 Node 安装 | 10.9.9 ✅ |
| git | 用于克隆仓库 | 2.56.0 ✅ |
| Trae CN | 已安装并登录 | `%APPDATA%\Trae CN\User\globalStorage\storage.json` 存在 ✅ |
| 端口 8317 | 未被占用 | 空闲 ✅ |

⚠️ Node < 22.19 会因 `better-sqlite3` 原生模块直接段错误，**不要尝试绕过**。若版本不够：`winget install OpenJS.NodeJS.LTS`，然后新开终端重新检查。

---

## 2. 执行前向用户确认（只问一次，带默认值）

1. **安装目录**：默认 `$env:USERPROFILE\modelwharf`（不要装进 `%TEMP%` 或工作区临时目录）。
2. **是否配置开机自启**：默认「是」。
3. **是否修改管理面板密码**：默认「改」，让用户提供一个新密码；用户不提供则保留 `admin`，并提醒仅限本机使用。
4. **目标工具**：默认「VS Code 中的 Claude Code」。

用户未答复时，按上述默认值继续，并在最终报告中写明。

---

## 3. 安装

```powershell
$dir = Join-Path $env:USERPROFILE "modelwharf"

if (-not (Test-Path $dir)) {
    git clone https://github.com/zouzhenglu/modelwharf.git $dir
}

Set-Location $dir
npm install
```

说明：

- `npm install` 会编译/下载 `better-sqlite3` 原生模块，耗时可能数分钟，属正常现象。
- 若失败且报 `node-gyp` / MSBuild 错误，先确认 `node -v` ≥ 22.19；仍失败则报告阻塞，不要反复重试。

---

## 4. 启动网关并验证存活

**不要**用前台 `node src/server.js` 长期运行（会话结束即退出）。先做一次后台启动：

```powershell
$dir = Join-Path $env:USERPROFILE "modelwharf"
$env:WH_HOST = "127.0.0.1"   # 仅本机访问，禁止默认 0.0.0.0
$env:WH_PORT = "8317"

$proc = Start-Process -FilePath "node" -ArgumentList "src\server.js" `
    -WorkingDirectory $dir -WindowStyle Hidden -PassThru
$proc.Id | Set-Content (Join-Path $dir "gateway.pid")

# 轮询等待就绪（最多 60 秒）
$ok = $false
for ($i = 0; $i -lt 30; $i++) {
    try {
        $health = Invoke-RestMethod "http://127.0.0.1:8317/health" -TimeoutSec 2
        if ($health.ok) { $ok = $true; break }
    } catch {}
    Start-Sleep -Seconds 2
}
if (-not $ok) { Write-Error "网关未就绪，检查 $dir\logs 并停止执行" }
$health
```

通过标准：返回 `{"ok":true,"version":"...","providers":["trae",...]}`。

停止方式（排障用，不要误杀其他 node 进程）：

```powershell
$pidFile = Join-Path $dir "gateway.pid"
if (Test-Path $pidFile) { Stop-Process -Id (Get-Content $pidFile) -Force }
```

---

## 5. 登录管理 API

默认密码 `admin`；若用户已给新密码则用新密码。

```powershell
$gw = "http://127.0.0.1:8317"
$loginBody = @{ password = "admin" } | ConvertTo-Json
$login = Invoke-RestMethod -Method Post -Uri "$gw/admin/api/login" `
    -ContentType "application/json" -Body $loginBody
$whToken = $login.token
$adminHeaders = @{ Authorization = "Bearer $whToken" }

if (-not $whToken) { Write-Error "未拿到管理 token，检查 /admin/api/login 返回结构" }
```

后续所有 `/admin/api/*` 请求都带 `$adminHeaders`。

---

## 6. 导入上游账号（Trae 优先）

### 6.1 扫描本机登录态（首选）

```powershell
$importResult = Invoke-RestMethod -Method Post `
    -Uri "$gw/admin/api/import-local-all" -Headers $adminHeaders
$importResult | ConvertTo-Json -Depth 6

# 查看账号列表
Invoke-RestMethod -Uri "$gw/admin/api/accounts" -Headers $adminHeaders |
    ConvertTo-Json -Depth 6
```

结果判定：

- 至少出现 1 个 `provider_id` 为 `trae`、且 `status` 不是 `invalid` 的账号 → 进入 §7。
- 返回 0 条 → 按 §6.2 手动导入。
- 同一接口也覆盖 `workbuddy / workbuddyintl / qoder / qodercn / qwenwork`，有则顺带导入。

### 6.2 手动导入 Trae 凭证（扫描失败时）

先尝试从本机 `storage.json` 提取：

```powershell
$storage = "$env:APPDATA\Trae CN\User\globalStorage\storage.json"
$json = Get-Content $storage -Raw -Encoding UTF8 | ConvertFrom-Json
$traeToken = $json.'iCubeAuthInfo://icube.cloudide'
```

- 若 `$traeToken` 是 `eyJ` 开头的 JWT → 直接提交：

```powershell
$body = @{
    provider_id = "trae"
    name        = "本机Trae-CN"
    credentials = @{ token = $traeToken; region = "cn" }
} | ConvertTo-Json -Depth 5

Invoke-RestMethod -Method Post -Uri "$gw/admin/api/accounts" `
    -Headers $adminHeaders -ContentType "application/json; charset=utf-8" `
    -Body ([Text.Encoding]::UTF8.GetBytes($body))
```

- 若该值不是 JWT（新版 Trae 为加密格式）→ **停止猜测**，告知用户：「需要抓取一次 Trae IDE 的 `Authorization` 请求头或改用面板手动添加」，并等待用户提供。不要伪造 token。

**安全要求**：token 只允许存在于当前进程变量和网关本地数据库中；不得回显完整 token，不得写入工作区文件或对话记录。

---

## 7. 同步模型

```powershell
$sync = Invoke-RestMethod -Method Post `
    -Uri "$gw/admin/api/refresh-models-all" -Headers $adminHeaders
$sync | ConvertTo-Json -Depth 6

$models = Invoke-RestMethod -Uri "$gw/admin/api/models" -Headers $adminHeaders
$models | ConvertTo-Json -Depth 6
```

判定：返回非空，并选一个**可用模型 id** 赋值给 `$modelId`（优先 `platform` 为 `trae`、处于启用状态的模型，形如 `glm-5.2` / `glm-5.3`；字段名以实际返回为准）：

```powershell
# 示例：根据实际返回结构取 id，下面的属性名需按真实 JSON 调整
$modelId = ($models | Where-Object { $_.platform -eq "trae" } | Select-Object -First 1).id
if (-not $modelId) { $modelId = ($models | Select-Object -First 1).id }
$modelId
```

后续验证和 Claude Code 配置都用这个 `$modelId`。

若为空：检查账号状态，或重新执行 §6；必要时 `POST /admin/api/accounts/check-all` 做链路探测。

---

## 8. 生成 API Key

```powershell
$keyBody = @{ name = "claude-code" } | ConvertTo-Json
$keyResp = Invoke-RestMethod -Method Post -Uri "$gw/admin/api/apikeys" `
    -Headers $adminHeaders -ContentType "application/json" -Body $keyBody
$keyResp | ConvertTo-Json -Depth 6
```

```powershell
$apiKey = $keyResp.key   # 字段名以实际返回为准，值应以 wh- 开头
if (-not $apiKey) { Write-Error "未从创建结果中解析出 key，检查返回结构后可重试" }
```

- **该 key 全文只返回一次**：立即写入用户 Claude Code 配置（§9）；不要打印完整 key 到对话，不要提交到任何仓库。
- 如接口支持 `allowed_models`，可只放行 §7 选中的模型；不确定字段时不要乱传，保持默认。

---

## 9. 接入 VS Code 中的 Claude Code

配置文件：`C:\Users\0924\.claude\settings.json`（不存在则创建；存在则**合并**，不要覆盖原有字段）。

```powershell
$settingsPath = Join-Path $env:USERPROFILE ".claude\settings.json"
$settingsDir  = Split-Path $settingsPath -Parent
if (-not (Test-Path $settingsDir)) { New-Item -ItemType Directory -Path $settingsDir | Out-Null }

if (Test-Path $settingsPath) {
    $settings = Get-Content $settingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
} else {
    $settings = [pscustomobject]@{}
}

if (-not $settings.env) {
    $settings | Add-Member -NotePropertyName env -NotePropertyValue ([pscustomobject]@{}) -Force
}
$settings.env | Add-Member -NotePropertyName ANTHROPIC_BASE_URL   -NotePropertyValue "http://127.0.0.1:8317" -Force
$settings.env | Add-Member -NotePropertyName ANTHROPIC_AUTH_TOKEN -NotePropertyValue $apiKey -Force
$settings.env | Add-Member -NotePropertyName ANTHROPIC_MODEL      -NotePropertyValue $modelId -Force

$settings | ConvertTo-Json -Depth 10 | Set-Content $settingsPath -Encoding UTF8
```

要点：

- 必须用 `ANTHROPIC_AUTH_TOKEN`（网关按 `Authorization: Bearer` 校验），不要只写 `ANTHROPIC_API_KEY`。
- **必须设置 `ANTHROPIC_MODEL` 为网关里真实存在的模型 id**，否则 Claude Code 默认的 `claude-*` 模型名可能报 model not found。
- 写完后让用户**完全退出并重新打开 VS Code**（仅 Reload Window 不保证扩展重新读取配置）。
- 若用户已有其他 Claude Code 配置，只增改 `env` 下这三个键，其余保持不变。

---

## 10. 端到端验证（完成前必做）

### 10.1 网关层验证

```powershell
$keyHeaders = @{ Authorization = "Bearer $apiKey" }

# 模型清单
Invoke-RestMethod -Uri "$gw/v1/models" -Headers $keyHeaders |
    ConvertTo-Json -Depth 6

# 真实对话（用 ASCII 测试文本，规避 PowerShell 5.1 编码问题）
$chatBody = @{
    model    = $modelId
    messages = @(@{ role = "user"; content = "ping" })
    stream   = $false
} | ConvertTo-Json -Depth 6

Invoke-RestMethod -Method Post -Uri "$gw/v1/chat/completions" `
    -Headers $keyHeaders -ContentType "application/json" `
    -Body ([Text.Encoding]::UTF8.GetBytes($chatBody)) |
    ConvertTo-Json -Depth 6
```

通过标准：返回正常文本内容（非报错、非空）。

### 10.2 账号健康检查（可选但推荐）

```powershell
Invoke-RestMethod -Method Post -Uri "$gw/admin/api/accounts/check-all" `
    -Headers $adminHeaders | ConvertTo-Json -Depth 6
```

`invalid` = 凭证失效需重新导入；`cooling` = 上游冷却，稍等再试。

### 10.3 修改管理密码（如用户要求）

放在所有管理操作完成后执行：

```powershell
$pwdBody = @{ adminPassword = "<用户提供的新密码>" } | ConvertTo-Json
Invoke-RestMethod -Method Put -Uri "$gw/admin/api/settings" `
    -Headers $adminHeaders -ContentType "application/json" -Body $pwdBody
```

改完后旧 token 可能失效，重新执行 §5 用新密码登录验证一次。

---

## 11. 配置开机自启（用户确认后执行）

创建启动脚本（固定 `127.0.0.1`，避免暴露到局域网）：

```powershell
$dir = Join-Path $env:USERPROFILE "modelwharf"
$batPath = Join-Path $dir "start-gateway.bat"

@'
@echo off
cd /d "%~dp0"
set "WH_HOST=127.0.0.1"
set "WH_PORT=8317"
node src\server.js
'@ | Set-Content -Path $batPath -Encoding ASCII
```

### 方案 A：计划任务（推荐）

```powershell
$action  = New-ScheduledTaskAction -Execute $batPath -WorkingDirectory $dir
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
Register-ScheduledTask -TaskName "modelwharf" -Action $action -Trigger $trigger `
    -Description "modelwharf local AI gateway" -Force
```

若提示权限不足，改用方案 B。

### 方案 B：启动文件夹快捷方式（无需管理员）

```powershell
$startup = [Environment]::GetFolderPath('Startup')
$ws = New-Object -ComObject WScript.Shell
$lnk = $ws.CreateShortcut((Join-Path $startup "modelwharf.lnk"))
$lnk.TargetPath = $batPath
$lnk.WorkingDirectory = $dir
$lnk.WindowStyle = 7   # 最小化
$lnk.Save()
```

验证：结束当前 node 进程后，运行 `start-gateway.bat`，确认 `/health` 恢复。

---

## 12. 安全红线（必须遵守）

1. 网关只监听 `127.0.0.1`；**禁止**改 `WH_HOST=0.0.0.0`、禁止开防火墙端口、禁止公网映射。
2. 远程使用只能通过 Tailscale / SSH 隧道 / 反向代理终止 TLS 后转发，不得裸奔。
3. `data/` 目录含上游账号凭证（SQLite），不得复制、上传、提交或贴进对话。
4. `wh-` key 与 Trae token 不得回显完整值、不得写入工作区文件。
5. 默认管理密码 `admin` 仅限本机临时使用；对外场景必须先改密码 + 设置 `WH_API_KEYS`。
6. 逆向接口可能违反 Trae 服务条款，存在账号风控风险；最终报告中必须向用户提示这一点。

---

## 13. 常见故障处理

| 现象 | 处理 |
|---|---|
| 启动即段错误 / native module 报错 | Node < 22.19，升级后重装 `npm install` |
| `EADDRINUSE` | 8317 被占用：设 `WH_PORT` 换端口，并同步修改 Claude Code 的 `ANTHROPIC_BASE_URL` |
| `import-local-all` 导入 0 条 | 本机未登录 Trae，或凭证为加密格式；走 §6.2，仍失败则让用户抓 `Authorization` 头 |
| `/admin/api/models` 为空 | 先确认账号非 `invalid`，再执行 `refresh-models-all`；仍空则 `accounts/check-all` |
| 上游 401/403 | 凭证过期/风控；重新扫描导入，或补 `refreshToken` |
| 上游 5xx / 连不上 | 逆向上游可能改版；检查仓库更新或改用官方 API 账号兜底 |
| Claude Code 报 model not found | `ANTHROPIC_MODEL` 必须填 §7 实际存在的模型 id |
| Claude Code 报 401 | 检查用的是 `ANTHROPIC_AUTH_TOKEN` 且 key 为 `wh-` 开头；必要时重启 VS Code |
| PowerShell 返回中文乱码 | 仅影响显示；验证请求用 ASCII 文本（如 `ping`） |

---

## 14. 回滚

```powershell
$dir = Join-Path $env:USERPROFILE "modelwharf"

# 1. 停止进程
$pidFile = Join-Path $dir "gateway.pid"
if (Test-Path $pidFile) { Stop-Process -Id (Get-Content $pidFile) -Force }

# 2. 取消自启（按实际使用的方案二选一）
Unregister-ScheduledTask -TaskName "modelwharf" -Confirm:$false -ErrorAction SilentlyContinue
# 或
Remove-Item (Join-Path ([Environment]::GetFolderPath('Startup')) "modelwharf.lnk") -ErrorAction SilentlyContinue

# 3. 移除 Claude Code 配置中的三个 env 键（保留其余配置）
$settingsPath = Join-Path $env:USERPROFILE ".claude\settings.json"
# 按 §9 的合并逻辑反向删除 ANTHROPIC_BASE_URL / ANTHROPIC_AUTH_TOKEN / ANTHROPIC_MODEL

# 4. 删除安装目录（确认用户同意后）
# Remove-Item $dir -Recurse -Force
```

---

## 附录 A：关键端点速查

| 用途 | 方法与路径 | 认证 |
|---|---|---|
| 健康检查 | `GET /health` | 无 |
| 管理登录 | `POST /admin/api/login` | 密码 |
| 扫描本机登录态 | `POST /admin/api/import-local-all` | 管理 token |
| 手动添加账号 | `POST /admin/api/accounts` | 管理 token |
| 账号列表 / 体检 | `GET /admin/api/accounts`、`POST /admin/api/accounts/check-all` | 管理 token |
| 同步模型 / 模型列表 | `POST /admin/api/refresh-models-all`、`GET /admin/api/models` | 管理 token |
| 创建 Key | `POST /admin/api/apikeys` | 管理 token |
| 修改设置 | `PUT /admin/api/settings` | 管理 token |
| OpenAI 兼容 | `POST /v1/chat/completions`、`GET /v1/models` | `wh-` key |
| Anthropic 兼容 | `POST /v1/messages`、`POST /v1/messages/count_tokens` | `wh-` key |
| Responses API | `POST /v1/responses` | `wh-` key |
| 工具接入文档 | `GET /docs/api.md` | 无 |
| 管理面板 | `http://127.0.0.1:8317/admin` | 密码 |

## 附录 B：Agent 执行纪律

- 每完成一个阶段（安装 / 启动 / 导入 / 建 key / 验证）立即汇报结果，不要静默长跑。
- 只执行本手册范围内的操作；不要改动用户其他工具配置、不要安装全局软件、不要开放网络端口。
- 涉及删除、卸载、改密码、对外暴露的操作，必须先获得用户确认。
- 遇到以下情况立即停止并报告，不要反复尝试：
  - Node 版本无法满足且用户不升级；
  - 端口冲突且用户不同意换端口；
  - 扫描与手动提取均拿不到 Trae 凭证；
  - 端到端验证失败且按 §13 排查一次后仍失败。
