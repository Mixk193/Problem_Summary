# modelwharf 本地网关 · 文档索引

> 一句话：把本机（或 Windows 侧）已登录的 Trae 积分，经本地网关暴露成 OpenAI / Anthropic 兼容 API，供 Claude Code / CodeBuddy 使用；网关**只监听 `127.0.0.1:8317`**。

本目录收三份材料：一份理想路径的操作手册、一份 Linux 实做与偏差记录、一份把启动步骤固化下来的脚本。

## 文件导航

| 文件 | 角色 | 什么时候看 |
| --- | --- | --- |
| [modelwharf-agent-manual.md](modelwharf-agent-manual.md) | **Agent 操作手册**（Windows PowerShell 5.1 版，14 节 + 2 附录）：从安装 → 导入 Trae 登录态 → 同步模型 → 生成 `wh-` key → 接入 Claude Code → 端到端验证 → 自启 / 回滚 | 从零部署、需要逐步命令与"完成标准"清单时 |
| [modelwharf-deployment-record.md](modelwharf-deployment-record.md) | **部署实施记录**（Linux 实做版，v1.2）：手册哪些步骤照做、哪些必须改、16 项问题 P1–P16、模型能力实测、配置清单与可复制验证命令 | 在 Linux 复现、排障、理解"为什么手册这么写却跑不通"时 |
| [start-gateway.sh](start-gateway.sh) | **启动脚本**：校验健康状态（幂等）、检查端口占用、`setsid nohup` 后台启动、轮询 30 秒确认就绪 | 日常启动网关；替代手册 §4 / 记录 §4.4 的手工前台启动 |

关系：手册定义"该做什么"，实施记录补充"实际必须怎么做"，脚本固化其中一条已验证的步骤。**两者冲突时以实施记录为准**（手册是 Windows 假设，未覆盖 glibc / Node 版本 / Linux 凭证路径等问题）。

## 当前状态（截至 2026-12-01）

| 手册 §0 完成标准 | 状态 | 说明 |
| --- | --- | --- |
| `/health` 返回 `ok:true` | ✅ | v0.13.1，仅 `127.0.0.1:8317` |
| 至少 1 个有效上游账号 | ✅ | `trae / Trae-CN-Windows`，status=active |
| 模型已同步 | ✅ | 30 个（trae 上游） |
| 生成 `wh-` 开头 API Key | ✅ | 51 字符，存 `~/.wh_api_key`（600） |
| `/v1/chat/completions` 正常返回 | ✅ | content=`OK`，usage 正常 |
| Claude Code 实际对话走网关 | ⚠️ | 配置已写入 `~/.claude/settings.json`，但网关侧尚未见到插件请求（`last_used_at` 未更新） |
| 开机自启 | ❌ | 未配置，待确认 |

## 五条关键结论

1. **网关放 Linux，Windows 只提供凭证**：`src/providers/trae.js:32` 用内置固定 salt 的 AES-128-CBC 解密 `storage.json`，不依赖 Windows DPAPI / 机器指纹；上游域名在 Linux 侧可达；客户端（Claude Code / CodeBuddy）也在 Linux，同机部署才能守住 `127.0.0.1`。
2. **原生模块必须源码编译**：预编译 `better-sqlite3-multiple-ciphers` 要求 glibc 2.33，本机 2.31 → 走源码；gcc 9.4 不支持 C++20 → 用已有的 `clang-10`；`npm rebuild` 不产 `build/Release`，必须进包目录跑 `npm run build-release`，再用 `node -e "require(...)"` 实际加载验证。
3. **凭证导入走"伪造 APPDATA"**：`discoverLocal()` 无 Linux 路径，`import-local-all` 必然返回 `[]`。把 Windows 的 `storage.json` 拷到临时目录并设 `APPDATA` 指向它，复用仓库自带解密逻辑；导入后立即删除副本，凭证只留在网关 SQLite。
4. **模型统一 `DeepSeek-V4-Flash`**：`DeepSeek-V4-Pro` 纯对话正常但工具调用 1/6（DSML 解析吞掉正文与 `tool_use`）；`glm-5.3` 标记泄漏；`qwen4-max` 上游 502（套餐无权限）；`DeepSeek-V4-Flash` 2/2、`kimi-k2.7-code` 4/4 稳定。Claude Code 全部文件/命令操作依赖 `tool_use`，因此 `~/.claude/settings.json` 的 5 个模型键全部指向 Flash。
5. **本机请求必须绕代理**：环境里 `HTTP_PROXY=127.0.0.1:46861` 会劫持 `curl` 访问本机网关，所有验证命令加 `--noproxy '*'`。

## 踩坑速查（P1–P16 归组）

| 类别 | 编号 | 现象 → 处置 |
| --- | --- | --- |
| 运行时 | P1 / P3 / P4 / P5 | Node 16 → 本地装 v22.23.5；glibc 2.33 → 源码编译；C++20 → clang-10；rebuild 无效 → 包内 `build-release` |
| 网络 / 凭证 | P2 / P6 / P7 | 代理劫持 → `--noproxy`；Linux 扫不到凭证 → 伪造 `APPDATA`；qserial 不是终端工具 → 改用 SSH/scp |
| 账号状态 | P8 / P9 / P14 | 503 cooling：冷却在内存 Map，但 DB `status` 仍为 cooling，**重启 + `PUT .../accounts/1 {"status":"active"}` 两步都要做**；网关重启后 admin token 失效需重新登录；`nohup` 进程随会话回收 → 用脚本的 `setsid` |
| 模型兼容 | P10 / P11 / P12 / P13 / P15 / P16 | glm DSML 泄漏、qwen4 502、`claude-*` 原生名 404（补 `ANTHROPIC_DEFAULT_{OPUS,SONNET,HAIKU}_MODEL`）、Pro 工具调用失效；**验证工具调用必须 `stream:true`**，与 Claude Code 行为一致 |

## 日常运维

```bash
# 启动（幂等；已在运行则直接返回）
bash ./start-gateway.sh   # 在本目录（03-方法与工具/modelwharf/）下执行

# 四项核心验证（命令全文见实施记录 §7）
curl -sS --noproxy '*' http://127.0.0.1:8317/health
tok=$(cat ~/.wh_admin_token)
curl -sS --noproxy '*' http://127.0.0.1:8317/admin/api/models -H "Authorization: Bearer $tok"
key=$(cat ~/.wh_api_key)
curl -sS --noproxy '*' -X POST http://127.0.0.1:8317/v1/messages \
  -H "Authorization: Bearer $key" -H 'Content-Type: application/json' \
  -H 'anthropic-version: 2023-06-01' \
  -d '{"model":"DeepSeek-V4-Flash","max_tokens":256,"stream":true,"tools":[{"name":"get_weather","description":"查天气","input_schema":{"type":"object","properties":{"city":{"type":"string"}},"required":["city"]}}],"messages":[{"role":"user","content":"北京天气？请调用工具"}]}'
# 期望：出现 "type":"tool_use"；只看 thinking 说明该模型工具链路不可用
```

**判断插件是否真正接管**：记下 `/admin/api/accounts` 中 `last_used_at`，在 CodeBuddy / Claude Code 里发一句话，看时间是否更新。仅 Reload Window 不够，需完全退出再打开。

## 安全红线

1. 只监听 `127.0.0.1`；禁止 `WH_HOST=0.0.0.0`、禁止开防火墙端口或公网映射；远程访问只能走 SSH 隧道 / Tailscale / TLS 终止反代。
2. `~/modelwharf/data/`（SQLite 凭证）、`~/.wh_api_key`、`~/.wh_admin_token`、Trae token 一律不得复制、上传、提交、回显全文。
3. 改管理密码、删账号、对外暴露等操作必须先获得用户确认；默认密码 `admin` 仅限本机临时使用。
4. 逆向接口可能违反 Trae 服务条款，存在账号风控 / 积分损失风险，由使用者自行评估。

## 遗留事项

1. 插件侧真实对话验证（`last_used_at` 是否更新）。
2. 开机自启未配：建议 `systemd --user`，需用户确认。
3. 管理密码仍为 `admin`。
4. 单账号承载全部请求，密集测试易触发冷却；长期使用建议多账号或降并发。
5. qserial `~/.codebuddy/mcp.json` token 失效（403 token 不匹配），与本项目无关但会影响串口调试路线。

## 变更记录

| 日期 | 版本 | 变更 |
| --- | --- | --- |
| 2026-12-01 | v1.0 | 首版索引：梳理三份材料关系、当前状态、关键决策、P1–P16 归组、运维与安全红线 |
