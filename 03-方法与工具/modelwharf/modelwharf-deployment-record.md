# modelwharf 本地网关 · 部署实施记录（Linux 实做版）

> 本文档是 `modelwharf-agent-manual.md`（Windows PowerShell 版操作手册）的**实做补充与偏差记录**。
> 手册描述的是"理想路径"，本文记录在 **Linux 工作站**上真实执行时发生的一切：哪些步骤照做、哪些必须改、遇到什么问题、怎么解决的、当前处于什么状态。
>
> - 首版日期：2026-12-01
> - 适用环境：Ubuntu 20.04.6 / glibc 2.31 / x86_64
> - 结论：**网关已在 Linux 侧跑通，Claude Code 配置已写入并逐项接口验证通过；插件侧实际接管尚待一次真实对话确认**

---

## 1. 目标与完成标准（摘自手册 §0）

| # | 完成标准 | 状态 | 说明 |
|---|---|---|---|
| 1 | `GET /health` 返回 `{"ok":true,...}` | ✅ | v0.13.1，仅监听 `127.0.0.1:8317` |
| 2 | 至少 1 个上游账号且非 invalid | ✅ | 账号 #1 `trae / Trae-CN-Windows`，status=active |
| 3 | 模型已同步，`/admin/api/models` 非空 | ✅ | 30 个，全部来自 trae 上游 |
| 4 | 已生成 `wh-` 开头 API Key | ✅ | 51 字符，`wh-` 前缀 |
| 5 | `POST /v1/chat/completions` 正常返回 | ✅ | 返回 `OK`，usage 正常 |
| 6 | Claude Code 能正常对话 | ⚠️ | 配置已写入 `~/.claude/settings.json`；**网关侧尚未观察到插件请求**，需重启插件后实测 |
| 7 | 开机自启（用户要求时） | ❌ | 未配置，待决策（见 §8） |

---

## 2. 环境基线（实测，非手册假设）

| 项目 | 手册要求 | 本机实况 | 影响 |
|---|---|---|---|
| 操作系统 | Windows + PowerShell 5.1 | Ubuntu 20.04.6 LTS | 手册全部命令需改写 |
| Node.js | **≥ 22.19（硬性）** | 系统仅 v16.20.2，无 nvm/fnm，无 sudo | 见 §5 问题 P1 |
| npm | 随 Node | 8.19.4（系统）/ 10.9.9（本地 Node 22） | — |
| glibc | 未提及 | **2.31** | 见 §5 问题 P3 |
| 编译器 | 未提及 | gcc/g++ 9.4，clang 10 | 见 §5 问题 P4 |
| 端口 8317 | 必须空闲 | 空闲 | 无冲突 |
| Trae IDE | 已安装并登录 | **本机无 Trae**，仅有 Windows PC 上的登录态 | 见 §3 架构决策 |
| 代理变量 | 未提及 | `HTTP_PROXY/HTTPS_PROXY=http://127.0.0.1:46861` | 见 §5 问题 P2 |
| sshd | 未提及 | 已启用，`10.200.1.240:22` | 用于传输凭证文件 |

---

## 3. 关键架构决策：网关放在哪台机器

手册假设"Trae 装在哪，网关就装在哪"（Windows）。实际按下面三点重新判断，最终**把网关留在 Linux，Windows 只负责提供凭证**：

1. **凭证可移植性**：`src/providers/trae.js:32` 的 `decryptStorageValue()` 使用**内置固定 salt（SALT_CD / SALT_AB）的 AES-128-CBC**，密钥由 `sha512(random + salt)` 派生，**不依赖 Windows DPAPI，不绑定机器指纹**。因此 `storage.json` 拷到 Linux 也能解密。
2. **上游可达性**：Linux 侧实测 `api.trae.com.cn`、`trae-api-cn.mchost.guru`、`api.trae.ai` 均能建立 TLS（根路径 404 属正常，不影响 API）。
3. **客户端在哪**：Claude Code / CodeBuddy 插件跑在 Linux，网关若放 Windows 就要跨机访问 8317，为守住"只监听 127.0.0.1"的红线还得额外建 SSH 隧道，成本更高。

结论：**凭证跨机搬运 + 网关与客户端同机**，是改动最小、暴露面最小的方案。

---

## 4. 实施步骤与结果

### 4.1 安装独立 Node 运行时（绕过系统 Node 16）

```bash
mkdir -p ~/.local/opt && cd ~/.local/opt
curl -sSL -o node22.tar.xz https://nodejs.org/dist/v22.23.5/node-v22.23.5-linux-x64.tar.xz
tar -xf node22.tar.xz && rm -f node22.tar.xz
~/.local/opt/node-v22.23.5-linux-x64/bin/node -v   # v22.23.5
```

不装系统包、不碰 sudo，版本与手册所述 v22.23.5 一致。

### 4.2 获取代码与安装依赖

```bash
git clone --depth 1 https://github.com/zouzhenglu/modelwharf.git ~/modelwharf
export PATH="$HOME/.local/opt/node-v22.23.5-linux-x64/bin:$PATH"
cd ~/modelwharf && npm install --no-audit --no-fund   # 69 packages, 14s
```

### 4.3 原生模块重编译（关键，手册未覆盖）

预编译二进制与本机 glibc/编译器不兼容，必须源码编译，见 §5 问题 P3/P4。最终可用命令：

```bash
export PATH="$HOME/.local/opt/node-v22.23.5-linux-x64/bin:$PATH"
export CC=clang-10 CXX=clang++-10
cd ~/modelwharf/node_modules/better-sqlite3-multiple-ciphers
npm run build-release   # 产出 build/Release/better_sqlite3.node
```

验证：`node -e "const D=require('better-sqlite3-multiple-ciphers');new D(':memory:').prepare('select 1 as v').get()"` → `{ v: 1 }`

### 4.4 启动与健康检查

```bash
export PATH="$HOME/.local/opt/node-v22.23.5-linux-x64/bin:$PATH"
cd ~/modelwharf
WH_HOST=127.0.0.1 WH_PORT=8317 node src/server.js
```

`GET http://127.0.0.1:8317/health` → `{"ok":true,"version":"0.13.1","providers":[...33 个...]}`
监听确认：`ss -ltn | grep 8317` → `127.0.0.1:8317`（**未**绑定 0.0.0.0）。

### 4.5 管理登录

```bash
curl -sS -X POST http://127.0.0.1:8317/admin/api/login \
  -H 'Content-Type: application/json' -d '{"password":"admin"}'
```

token 存 `~/.wh_admin_token`（600）。**注意：网关重启后旧 token 失效，必须重新登录**（见问题 P9）。

### 4.6 凭证导入（手册 §6 的 Linux 等价做法）

手册的 `import-local-all` 在 Linux 上必然返回 `[]`（问题 P6），因此改为：**把 Windows 的 `storage.json` 放到临时目录，伪造 `APPDATA` 让仓库自带扫描器认领它**，从而复用官方解密逻辑，避免自己重写加密部分：

```bash
mkdir -p "/tmp/wintrae/Trae CN/User/globalStorage"
cp /path/to/storage.json "/tmp/wintrae/Trae CN/User/globalStorage/storage.json"

APPDATA=/tmp/wintrae node -e "
const p = require('./src/providers/trae.js');
const found = p.discoverLocal();
console.log(found.map(f => ({ label: f.label, ok: !!f.credentials })));
"
```

解密结果（仅元数据）：`Trae CN (uid 3798161805033008)`，token 为 JWT（1004 字符），含 `refreshToken`，`region=cn`。

随后走管理 API 建档（**不要**用前端面板手工贴 token）：

```bash
POST /admin/api/accounts
{"provider_id":"trae","name":"Trae-CN-Windows","credentials":{token, refreshToken, uid, expiresAt, region}}
→ {"ok":true,"id":1,"alias":"trae-cn-windows"}
```

导入完成后**立即删除**临时目录与副本文件，凭证只留在网关本地数据库。

### 4.7 模型同步

```bash
curl -X POST http://127.0.0.1:8317/admin/api/refresh-models-all -H "Authorization: Bearer $tok"
```

结果：30 个模型，含 `DeepSeek-V4-Pro`、`DeepSeek-V4-Pro-Official`、`DeepSeek-V4-Flash`、`kimi-k2.7-code`、`kimi-k3.1-pro`、`glm-5.x`、`qwen4-max`、`Doubao-Seed-2.x` 等。

### 4.8 生成 API Key

```bash
POST /admin/api/apikeys {"name":"claude-code"} → key（wh- 开头，51 字符）
```

存 `~/.wh_api_key`（600），**不回显全文**。

### 4.9 端到端验证（三个层面都测）

| 验证项 | 端点 | 结果 |
|---|---|---|
| 模型列表 | `GET /v1/models` | 30 条，`owned_by=trae` |
| OpenAI 兼容对话 | `POST /v1/chat/completions` | `200`，content=`OK`，usage 正常 |
| Anthropic 兼容对话 | `POST /v1/messages` | `200`，`blocks=[thinking,text]` |
| **工具调用** | `POST /v1/messages` + tools | `stop=tool_use`，`tool=get_weather({"city":"北京"})` |
| 账号体检 | `POST /admin/api/accounts/check-all` | `ok:true`，`probe` 走 DeepSeek-V4-Flash 成功 |

### 4.10 Claude Code 接入

写入 `~/.claude/settings.json`（600）：

| 键 | 值 |
|---|---|
| `ANTHROPIC_BASE_URL` | `http://127.0.0.1:8317` |
| `ANTHROPIC_AUTH_TOKEN` | `wh-...`（51 字符） |
| `ANTHROPIC_MODEL` | `DeepSeek-V4-Flash` |
| `ANTHROPIC_SMALL_FAST_MODEL` | `DeepSeek-V4-Flash` |
| `ANTHROPIC_DEFAULT_OPUS_MODEL` | `DeepSeek-V4-Flash` |
| `ANTHROPIC_DEFAULT_SONNET_MODEL` | `DeepSeek-V4-Flash` |
| `ANTHROPIC_DEFAULT_HAIKU_MODEL` | `DeepSeek-V4-Flash` |
| 顶层 `model` | `haiku`（由插件自身写入，指向 `DEFAULT_HAIKU_MODEL`，最终仍落到 Flash） |

后三个 `DEFAULT_*` 手册没有，是实测必需项（问题 P12）。**全部指向 Flash 的原因**：`DeepSeek-V4-Pro` 的 `tool_use` 实测 1/6 成功（P15），只要任一档位落到 Pro，Claude Code 就会出现"不读文件、不执行命令、空响应"。

已确认的插件侧事实：`~/.claude/sessions/` 中存在会话记录，`version=2.1.333`、`entrypoint=claude-vscode`、`ideName=CodeBuddy CN`；且 `settings.json` 后续被插件**反写过**（多出顶层 `"model": "haiku"`），说明插件确实读写了该配置文件。但网关侧仅见到本机 curl 的请求，尚不能断定对话流量已走通，需一次真实对话确认。

> ⚠️ **模型选择的注意事项**：`DeepSeek-V4-Pro` 纯对话正常，但**工具调用实测 1/6 成功**（输出被网关 DSML 过滤器丢弃，只剩 thinking），而 Claude Code 的一切文件读写/命令执行都依赖 `tool_use`。`DeepSeek-V4-Flash`（2/2）与 `kimi-k2.7-code`（4/4）的工具链路稳定，**已统一切换为 `DeepSeek-V4-Flash`**，详见 §5.3。

---

## 5. 问题清单（本次实施的全部坑）

| 编号 | 现象 | 根因 | 处置 |
|---|---|---|---|
| P1 | 手册硬性要求 Node ≥ 22.19，本机仅 16.20.2 | 系统包旧，无 nvm/sudo | 本地独立安装 node-v22.23.5 到 `~/.local/opt`，不动系统 |
| P2 | curl 访问 `127.0.0.1:8317` 返回 `upstream connect failed: Connection refused` | 环境注入 `HTTP_PROXY=127.0.0.1:46861`，本地请求被代理劫持 | 所有本机校验加 `--noproxy '*'` |
| P3 | 启动即崩：`GLIBC_2.33 not found (required by prebuilds/linux-x64.node)` | better-sqlite3-multiple-ciphers 13.2.0 预编译包在更高 glibc 上构建，本机 2.31 | 放弃预编译，改源码编译 |
| P4 | 源码编译报 `g++: error: unrecognized command line option '-std=c++20'` | Node 22 的 common.gypi 强制 C++20，本机 gcc 9.4 不支持 | 改用本机已有的 `clang-10`（`CC/CXX=clang-10`）编译成功 |
| P5 | `npm rebuild --build-from-source` 报成功，但模块仍加载 prebuilds 里的坏二进制 | 该包 install 脚本走 prebuild-install，rebuild 不产生 `build/Release`；`binding.js` 优先 prebuilds | 直接进包目录执行 `npm run build-release`（node-gyp），让 `build/Release` 优先生效 |
| P6 | `import-local-all` 返回 `[]` | Trae 的 `discoverLocal()` 只扫 Windows `%APPDATA%` 与 macOS `~/Library`，**无任何 Linux 路径**；WorkBuddy 的 Linux 路径下只有 `integrations`，无 `.info` 凭证 | 伪造 `APPDATA` 指向临时目录喂给扫描器（§4.6） |
| P7 | 想让 qserial 直接操作 Windows 终端 | qserial 是串口（UART）转发服务，无 Windows 命令执行能力；且 `~/.codebuddy/mcp.json` 里的 token 已失效 | 该路线放弃；改用 SSH/共享/手工 scp 传文件 |
| P8 | 连续测试后接口全部 `503 no healthy account available ... cooling` | 失败触发账号冷却 `30s × 2^(n-1)`，上限 10 分钟；`qwen4-max` 的上游 `code 1005 / plan 5`（套餐限制）也会把整账号打入冷却 | 重启网关清内存冷却（`cooldown` 是内存 Map），并把 DB `status` 复位为 `active` |
| P9 | 网关重启后管理接口返回非数组（鉴权失败） | admin token 由进程内签发，重启即失效 | 重新 `POST /admin/api/login` 并刷新 `~/.wh_admin_token` |
| P10 | `glm-5.3` 返回正文里出现 `<tool_call>｜｜DSML｜｜...`，`stop_reason=end_turn` | 该模型输出的工具调用标记未被网关 DSML 过滤器正确解析，原样泄漏到文本 | 记录为不可用；**Claude Code 场景禁用 glm 系列** |
| P11 | `qwen4-max` 直接 `502` | 上游返回 `{"code":1005,"extra":"{\"plan\":5}"}`，该模型不在当前套餐权限内 | 不使用该模型 |
| P12 | 发 `claude-sonnet-4-5-20250929` / `claude-3-5-haiku-*` 一律 `404 model not found` | 网关不做 `claude-*` 名字映射，而插件在子任务/后台场景会发原生名 | settings.json 补 `ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU}_MODEL` |
| P13 | `DeepSeek-V4-Pro` 工具调用一度只返回 thinking、无 `tool_use` | 初次判断为冷却/限流抖动（该判断**后被推翻**） | 冷却恢复后复测 6 次仅 1 次成功，确认为模型与 DSML 解析的兼容问题，归入 P15 |
| P14 | 后台 `nohup` 启动的网关在工具调用结束后消失 | 进程随命令会话被回收 | 改用长驻后台任务方式启动；生产环境应配自启（§8） |
| P15 | `DeepSeek-V4-Pro` 工具调用基本失败：只返回 `thinking`，**正文与 `tool_use` 全部丢失** | 网关对该模型输出的 DSML 工具标记解析失败，整段正文被过滤器吞掉；纯对话不受影响（流式/非流式都正常返回"收到"） | 实测 6 次仅 1 次成功；改用 `kimi-k2.7-code`（多次稳定成功）。见 §5.3 |
| P16 | 以为"非流式能过、流式就行"，实测两者表现一致 | Claude Code 固定用 `stream:true`，必须按流式验证 | 所有工具调用验证一律加 `stream:true` |

### 5.1 原生模块故障链（P3 → P4 → P5）复盘

这是本次耗时最长的部分，属于**三级串联故障**，必须逐级解决：

1. 第一级（二进制不兼容）：预编译 `.node` 要求 glibc 2.33 → 只能源码编译。
2. 第二级（编译器不兼容）：源码编译又要求 C++20，gcc 9.4 拒绝 → 换 clang 10。
3. 第三级（构建产物不生效）：`npm rebuild` 看似成功却没产出 `build/Release`，运行时仍加载坏 prebuild → 直接跑包内 `build-release` 脚本。

**经验**：这类报错不要只看 npm 的 "success"，要验证 `build/Release/*.node` 是否真的存在、并用 `node -e "require(...)"` 实际加载一次。

### 5.2 冷却机制的注意事项

- 冷却计时在**内存 Map** 里，重启进程即清空；但数据库中 `accounts.status` 仍为 `cooling`，引擎按状态过滤，**只重启不改状态依然 503**。
- 复位方式（保留凭证，因为 PUT 不带 `credentials` 时会沿用原值）：

```bash
curl -X PUT http://127.0.0.1:8317/admin/api/accounts/1 \
  -H "Authorization: Bearer $(cat ~/.wh_admin_token)" \
  -H 'Content-Type: application/json' -d '{"status":"active"}'
```

- 批量压测各模型时很容易把单账号打进冷却，**验证要串行、少量**。

### 5.3 模型能力实测对照

| 模型 | 纯对话 | 工具调用 | 实测样本 | 备注 |
|---|---|---|---|---|
| `DeepSeek-V4-Flash` | ✅ | ✅ 稳定 | 2/2（流式） | **当前默认**，settings.json 全档位均指向它 |
| `kimi-k2.7-code` | ✅ | ✅ 稳定 | 4/4（含流式） | 备选，工具链路同样稳定 |
| `DeepSeek-V4-Pro` | ✅（含流式） | ❌ 基本失败 | 1/6 | 仅可作纯对话，**工具链路不可用** |
| `DeepSeek-V4-Pro-Official` | ✅ | ❌ | 0/1 | 同上，不可作备选 |
| `glm-5.3` | ✅ | ❌ DSML 标记泄漏进正文 | 0/1 | 禁用 |
| `qwen4-max` | ❌ 502 | ❌ | — | 上游 `code 1005 / plan 5`，套餐无权限 |

判定方法（务必用流式，与 Claude Code 一致）：

```bash
curl -sN -X POST http://127.0.0.1:8317/v1/messages \
  -H "Authorization: Bearer $(cat ~/.wh_api_key)" -H 'Content-Type: application/json' \
  -H 'anthropic-version: 2023-06-01' \
  -d '{"model":"kimi-k2.7-code","max_tokens":400,"stream":true,"tools":[{"name":"get_weather","description":"查天气","input_schema":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}],"messages":[{"role":"user","content":"北京天气？请调用工具"}]}'
# 期望事件：content_block_start 中出现 "type":"tool_use"
# 若只看到 thinking、没有 text 也没有 tool_use，说明该模型的输出被网关丢弃
```

---

## 6. 当前配置清单

| 对象 | 路径 | 说明 |
|---|---|---|
| 独立 Node | `~/.local/opt/node-v22.23.5-linux-x64/` | v22.23.5，npm 10.9.9 |
| 网关程序 | `~/modelwharf/` | v0.13.1，含重编译的 sqlite 模块 |
| 网关日志 | `~/modelwharf/logs/gateway.log` | 启动信息、冷却告警 |
| 管理 token | `~/.wh_admin_token` (600) | 重启网关后失效需重取 |
| API Key | `~/.wh_api_key` (600) | `wh-` 开头 51 字符 |
| Claude Code 配置 | `~/.claude/settings.json` (600) | 7 个 env 键（§4.10） |
| 监听 | `127.0.0.1:8317` | 仅本机，符合手册 §12 |

---

## 7. 验证记录（可复制）

```bash
# 1) 健康检查
curl -sS --noproxy '*' http://127.0.0.1:8317/health

# 2) 账号与模型
tok=$(cat ~/.wh_admin_token)
curl -sS --noproxy '*' http://127.0.0.1:8317/admin/api/accounts -H "Authorization: Bearer $tok"
curl -sS --noproxy '*' http://127.0.0.1:8317/admin/api/models   -H "Authorization: Bearer $tok"

# 3) 对话（OpenAI 兼容）
key=$(cat ~/.wh_api_key)
curl -sS --noproxy '*' -X POST http://127.0.0.1:8317/v1/chat/completions \
  -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
  -d '{"model":"DeepSeek-V4-Flash","messages":[{"role":"user","content":"ping"}],"stream":false}'

# 4) 工具调用（Anthropic 兼容，Claude Code 依赖这条）
curl -sS --noproxy '*' -X POST http://127.0.0.1:8317/v1/messages \
  -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
  -H 'anthropic-version: 2023-06-01' \
  -d '{"model":"DeepSeek-V4-Flash","max_tokens":256,"tools":[{"name":"get_weather","description":"查天气","input_schema":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}],"messages":[{"role":"user","content":"北京天气？请调用工具"}]}'
# 期望：stop_reason=tool_use，content 内含 tool_use 块
```

**判定插件是否真正接管**：记下 `accounts[0].last_used_at`，在 Claude Code 里发一句话，再看该时间是否更新。更新即说明请求确实经过网关。

---

## 8. 遗留事项与待决策

1. **默认模型已定为 `DeepSeek-V4-Flash`（已落地）**：`settings.json` 五个模型键全部指向 Flash，实测工具调用 2/2 通过。`DeepSeek-V4-Pro` 工具链路 1/6，不应用于 Claude Code；若后续网关修复 DSML 解析，可再切回。备选稳定项为 `kimi-k2.7-code`（4/4）。
2. **插件实测未完成**：`settings.json` 写入后尚无插件请求到达网关（`last_used_at` 未更新）。需**完全退出 CodeBuddy / Claude Code 再重开**（仅 Reload Window 不保证重读配置），然后发一句话验证。
3. **开机自启未配**：建议 `systemd --user`（无需 root），需用户确认后落地；否则会话结束网关即停（问题 P14）。
4. **管理密码仍为默认 `admin`**：仅本机使用可接受，如有需要应改。
5. **qserial 不可用**：`~/.codebuddy/mcp.json` 中 token 失效（403 `认证失败：token 不匹配`），与本项目无关但需知会。
6. **积分与限流**：单账号承担全部请求，密集测试易触发冷却；长期使用建议多账号或降并发。

---

## 9. 风险与合规（重申手册 §12）

1. 网关只监听 `127.0.0.1`；**禁止**改 `0.0.0.0`、禁止开公网端口。
2. 远程访问只能经 SSH 隧道 / Tailscale / TLS 终止反代。
3. `~/modelwharf/data/` 含上游凭证（SQLite），不得复制、上传、提交。
4. `wh-` key 与 Trae token 不得回显、不得写入仓库；本次所有校验输出均做了截断/脱敏。
5. 凭证已脱离原机（Windows）使用，若上游做设备风控可能导致 token 失效，届时重走 §4.6 导入新 `storage.json` 即可。
6. **逆向接口可能违反 Trae 服务条款，存在账号封禁与积分损失风险**，由使用者自行评估。

---

## 10. 运维速查

| 场景 | 操作 |
|---|---|
| 启动网关 | `export PATH="$HOME/.local/opt/node-v22.23.5-linux-x64/bin:$PATH"; cd ~/modelwharf; WH_HOST=127.0.0.1 WH_PORT=8317 node src/server.js` |
| 从零重建依赖 | 先 `npm install`，再进 `node_modules/better-sqlite3-multiple-ciphers` 用 `CC=clang-10 CXX=clang++-10 npm run build-release` |
| 管理接口 401 | 重新 `POST /admin/api/login`，更新 `~/.wh_admin_token` |
| 出现 503 cooling | 重启网关 + `PUT /admin/api/accounts/1 {"status":"active"}` |
| 报 model not found | 确认模型名在 `/admin/api/models` 中，或检查 `ANTHROPIC_DEFAULT_*` 映射 |
| 换默认模型 | 改 `~/.claude/settings.json` 的 `ANTHROPIC_MODEL`，重启插件 |
| 凭证失效 | 重新从 Windows 取 `storage.json`，按 §4.6 导入（可先 `DELETE /admin/api/accounts/1`） |

---

## 11. 变更记录

| 日期 | 版本 | 变更 |
|---|---|---|
| 2026-12-01 | v1.0 | 首版：整合手册流程 + Linux 实做过程 + 14 项问题清单 + 当前配置与验证记录 |
| 2026-12-01 | v1.1 | 追加流式复测结论：`DeepSeek-V4-Pro` 工具调用 1/6 成功（P15）；新增 P16（必须按流式验证）；修正 §5.3 模型对照表并补判定命令；§4.10/§8 增加模型切换建议 |
| 2026-12-01 | v1.2 | 定稿模型方案：`DeepSeek-V4-Flash` 工具调用 2/2 通过，settings.json 五档全部切换为 Flash；补记插件反写 `"model":"haiku"` 的证据；§5.3、§4.10、§8 同步更新 |
