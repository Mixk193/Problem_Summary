---
id: design-sdk-decompose-agent-wiki
title: SDK 工程拆解 → 专职 Agent → llm-wiki 知识层（设计稿 v2）
version: v2
status: ready-for-implementation
created: 2026-11-12
updated: 2026-11-12
type: agent-executable-design
domain: agent-engineering
scope: [工程拆解方法论, Claude Agent SDK 编排, llm-wiki 知识积累, 检索增强, 质量验收]
tags: [sdk-decompose, agent, subagent, hook, json-schema, llm-wiki, mcp-tool, rag]
audience: [human, agent]
inputs: [sdk_project_path, analysis_goal, analysis_depth]
outputs: [inventory, baseline_report, module_cards, trace_reports, wiki_changes, final_report]
source_of_truth: [frozen_repository, executable_tests, official_documentation]
supersedes: v1
---

# SDK 工程拆解 → 专职 Agent → llm-wiki 知识层（v2）

## 0. Agent 解析与执行约定

本文同时作为设计文档与 Agent 执行规范。执行时遵守以下规则：

- `MUST`：强制要求；不满足时不得进入下一阶段。
- `SHOULD`：默认执行；有证据支持时才可偏离，并记录原因。
- `MAY`：按工程规模、预算和风险选择。
- 所有路径在结构化产出中 MUST 使用**仓库相对 POSIX 路径**，不要直接输出 Windows 盘符路径。
- 每条事实性结论 MUST 带证据锚点：`relative/path.ext:line@commit`。
- 推测 MUST 写入 `hypotheses[]`；无法确认的内容 MUST 写入 `unknowns[]`，不得伪装成事实。
- 源工程 MUST 视为只读；仅允许写约定的 `output_dir`，wiki 仅允许通过受控工具修改。
- 每次任务 MUST 先检索 wiki、后分析源码、再校验证据、最后沉淀知识。

### 0.1 一句话目标

把一个 SDK 工程转换为**可复现、可追溯、可检索、可持续更新**的架构知识与接口资产，而不是只生成一份一次性阅读报告。

### 0.2 总体流水线

```text
任务输入
  → 冻结工程与确认目标
  → 建立构建/测试基线
  → 清点入口、模块、依赖和配置
  → 并行精读模块与追踪调用链
  → 证据核验与人工抽检
  → 生成结构化报告
  → llm-wiki 去重、合并、入库
  → 后续任务检索回流
```

---

## 1. Agent 执行契约

以下 YAML 是宿主程序或系统提示词应表达的最低契约：

```yaml
agent_contract:
  id: sdk-decomposer
  version: v2
  mission: 对冻结的 SDK 工程进行证据驱动的拆解，并维护可检索的 llm-wiki
  required_inputs:
    - sdk_project_path
    - analysis_goal
    - analysis_depth
    - output_dir
  optional_inputs:
    - module_scope
    - commit
    - token_budget
    - cost_budget
  default_analysis_depth: interface
  allowed_analysis_depth: [inventory, interface, implementation]
  write_scope:
    - output_dir
    - llm-wiki MCP tools only
  forbidden_actions:
    - 修改源工程文件
    - 安装依赖到源工程目录
    - 执行未批准的脚本或二进制
    - 读取或写入与任务无关的个人目录
    - 将密钥、令牌、个人信息写入报告或 wiki
    - 无证据补全 API、调用关系或模块职责
  completion_conditions:
    - inventory 已完成
    - 每个目标模块均有模块卡与证据锚点
    - critic 校验通过
    - wiki_changes 已校验
    - unknowns 与 risks 已显式列出
  failure_behavior:
    - 保留已完成产物
    - 输出 failed_stage、reason、evidence 和 next_actions
    - 不因单个模块失败而丢弃其他已验证结果
```

---

## 2. 工程拆解前的准备步骤

| 编号 | 准备项 | Agent 必做动作 | 验收物 / 通过条件 |
|---|---|---|---|
| P0 | 明确目标 | 区分能力盘点、接入复用、二次开发、迁移替换或安全审计；确认接口层或实现层深度 | `task-brief.md`；范围、非范围、读者、交付格式明确 |
| P1 | 法务与安全检查 | 读取 LICENSE、NOTICE、依赖许可证；扫描密钥与敏感配置；识别 install/build 脚本副作用 | `security-preflight.json`；无未脱敏密钥进入产物 |
| P2 | 冻结事实基线 | 使用只读副本或工作树；记录 commit、分支、lock 文件哈希、运行时版本 | `baseline.json`；所有证据可定位到同一快照 |
| P3 | 隔离执行环境 | 在独立目录/容器安装依赖；固定包管理器与运行时；准备无密钥 env 模板 | 可复现环境说明；源目录无新增构建产物 |
| P4 | 跑通最小基线 | 按项目文档执行 install、build、test、最小 demo；保存脱敏命令与结果 | `baseline-report.md`；命令、退出码、关键日志齐全 |
| P5 | 建立工程清单 | 识别目录、入口、manifest、构建配置、公开导出、环境变量、扩展点、测试与示例 | `inventory.json` + `inventory.md` |
| P6 | 制作人工标杆 | 人工选择一个典型模块，完成一份高质量模块卡与调用链 | `golden/module-card.md`；作为 schema 和抽检基准 |
| P7 | 准备评价与预算 | 定义覆盖率、锚点有效率、检索命中率、成本与轮次上限 | `evaluation-plan.md`；预算和停止条件明确 |

### 2.1 基线跑不通时的降级策略

v2 不再要求“构建失败就停止全部分析”，而是分流：

1. 记录失败命令、错误摘要、缺失依赖和环境版本。
2. 标记 `baseline.status = failed` 或 `blocked`。
3. 经任务所有者允许后进入 `static_only` 模式。
4. 静态模式下 MAY 分析目录、类型、导出和调用关系，但 MUST NOT 声称行为已经运行验证。
5. 所有受影响的模块卡 MUST 添加 `runtime_verified: false`，并进入 `risks[]`。

### 2.2 推荐产物目录

```text
analysis-workspace/
├── CLAUDE.md
├── .claude/
│   ├── agents/
│   └── skills/
├── input/
│   └── task-brief.md
├── output/
│   ├── baseline.json
│   ├── inventory.json
│   ├── modules/
│   ├── traces/
│   ├── review/
│   └── final-result.json
├── llm-wiki/
│   ├── raw/
│   ├── entries/
│   ├── index/
│   └── schemas/
└── logs/
```

---

## 3. 固定拆解维度

| 维度 | 必答问题 | 首选证据 | 产出 |
|---|---|---|---|
| 工程入口 | 从哪个 bin/main/index 进入；主循环在哪里 | manifest、入口文件、构建配置 | 入口链 |
| 模块职责 | 每个核心模块解决什么问题，不负责什么 | 导出、类/函数实现、测试 | 模块卡 |
| 公共 API | 对外签名、参数、返回值、异常和版本约束是什么 | 类型声明、导出表、官方文档、测试 | 接口卡 |
| 调用与数据流 | 输入如何经过模块变为输出；状态保存在哪里 | 调用点、类型流、运行时日志 | 调用链/时序 |
| 依赖关系 | 内部依赖、第三方依赖、循环依赖和可选依赖是什么 | import 图、lock 文件、动态加载点 | 依赖图 |
| 配置面 | env、CLI、默认值、优先级和敏感项是什么 | 参数解析、配置 schema、示例 | 配置清单 |
| 扩展与错误边界 | hooks/plugins/回调如何注册；失败如何重试、降级和传播 | dispatcher、注册表、异常处理、日志 | 扩展点与风险卡 |
| 测试与发布 | 哪些行为有测试；构建、打包、兼容与发布约束是什么 | 测试配置、CI、构建脚本、CHANGELOG | 覆盖与发布说明 |

### 3.1 证据强度

```yaml
evidence_priority:
  verified_runtime: 可复现测试或最小 demo 直接验证
  source_direct: 当前 commit 的源码、类型或配置直接证明
  test_indirect: 测试与文档提供间接证明
  inference: 由多处证据推断，必须列入 hypotheses
  unknown: 无足够证据，必须列入 unknowns
```

当文档与当前源码冲突时，以冻结 commit 的可执行行为和源码为准，同时建立 `conflict` 条目，不得静默覆盖旧知识。

---

## 4. 建设专职 Agent 的准备

### 4.1 运行环境

- 选择 TypeScript 或 Python 宿主，安装对应 Claude Agent SDK。
- 准备 Claude Code CLI 运行环境与合法认证；密钥仅通过安全配置注入，不写入源码、日志或 wiki。
- `cwd` MUST 指向隔离后的分析工作区，而非源工程的可写目录。
- 若使用项目内 agents、skills 或 CLAUDE.md，MUST 显式配置 `settingSources: ["project"]`；默认空配置不会自动加载。
- 复杂拆解建议 `maxTurns` 从 50 起评估，并设置 `maxBudgetUsd`、取消机制和超时。
- MUST 消费消息流中的文本、工具调用、工具结果和最终 result；MUST 捕获 stderr 与文件日志。

### 4.2 推荐角色分工

| 角色 | 触发时机 | 工具建议 | 禁止事项 |
|---|---|---|---|
| `lead` | 接收总任务、拆解计划、汇总结果 | Agent/Task、结构化输出 | 不直接精读大量文件，不绕过审核 |
| `scanner` | 建立目录、入口、依赖和配置清单 | Read、Glob、Grep | 不执行项目脚本 |
| `baseline-runner` | 安装、构建、测试、最小 demo | 受控 Bash、Read、Grep | 仅允许批准命令，不访问无关目录 |
| `reader` | 精读指定模块并形成模块卡 | Read、Glob、Grep、wiki_search | 不修改源码，不无证据猜测 |
| `tracer` | 追踪跨模块调用链、状态和数据流 | Read、Glob、Grep、wiki_search | 不把静态推断写成运行时事实 |
| `curator` | 任务收尾时去重、合并、校验并入库 | Read、wiki_search、wiki_get、wiki_upsert、wiki_validate | 不裸写 wiki 文件，不批量倾倒原文 |
| `critic` | 检查 schema、锚点、覆盖率和未知项 | Read、Glob、Grep、wiki_validate | 不修改被审结论，只返回问题清单 |

编排注意：

1. 主 Agent 通过 `Agent` 工具调用子代理；为兼容旧版本，消息解析 SHOULD 同时识别 `Agent` 与 `Task`。
2. 子代理拥有独立的新上下文。主 Agent MUST 在委派 prompt 中传入：工程路径、commit、模块范围、输出路径、schema、证据规则和已知决策。
3. 子代理 MUST NOT 再派生子代理；其工具列表不应包含 Agent/Task。
4. `description` MUST 清楚描述“何时调用”，否则自动路由不可靠。
5. Windows 下避免超长内联 prompt；复杂角色定义 SHOULD 使用文件化 agents，并显式加载项目设置。

### 4.3 最小权限矩阵

| 操作 | 默认策略 | 例外条件 |
|---|---|---|
| 读取冻结工程 | 允许 | 路径必须位于批准根目录 |
| 搜索与 AST 分析 | 允许 | 工具不得产生源目录副作用 |
| 安装/构建/测试 | 审批或命令白名单 | 仅在隔离环境执行 |
| 写 output | 允许 | 仅 `output_dir` |
| 写 wiki | 仅 MCP upsert | 必须经 schema 校验、去重和审计 |
| 修改源工程 | 拒绝 | 本 Agent 不承担代码修复 |
| 网络访问 | 默认关闭或按域白名单 | 仅获取批准的官方资料/依赖 |
| 无交互绕过权限 | 默认关闭 | 仅在容器隔离、白名单和审计同时存在时启用 |

交互环境优先使用 `default` 或 `plan`；无人值守场景不能仅依赖 `bypassPermissions`，仍需工具白名单、路径 hook、命令白名单与资源限制。

### 4.4 会话、成本与可观测性

- 一次性拆解可使用 `query()`；多轮交互使用对应 SDK 的有状态会话方式。
- 使用 V1 resume 时，从 `system/init` 与最终 `result` 捕获并保存 `session_id`。
- 恢复自定义子代理时，保持会话与 Agent 定义一致；需要隔离探索时使用 fork，而非污染主会话。
- 日志 MUST 记录：阶段、工具名、脱敏输入、结果状态、耗时、token/成本、session_id、错误和 wiki 变更。
- PreToolUse 负责路径与命令拦截；PostToolUse 负责审计、产物索引和异常标记。
- 对长时间任务启用检查点或可重放入库批次，避免中途失败导致知识重复写入。

---

## 5. 执行状态机与阶段门

```text
INTAKE
  → PREFLIGHT
  → BASELINE
  → INVENTORY
  → WIKI_RECALL
  → DECOMPOSE
  → VERIFY
  → WIKI_COMMIT
  → REPORT
  → DONE
```

异常状态：`BLOCKED`、`STATIC_ONLY`、`PARTIAL_SUCCESS`、`FAILED`。

| 当前阶段 | 进入下一阶段的硬条件 | 失败处理 |
|---|---|---|
| INTAKE | 目标、范围、输出目录和深度齐全 | 缺关键输入则 BLOCKED |
| PREFLIGHT | 快照、commit、许可证与敏感信息检查完成 | 风险未接受则停止 |
| BASELINE | 基线通过，或获准 static_only | 保存失败证据后降级/停止 |
| INVENTORY | 入口、模块、依赖、配置清单可读取 | 标记缺失项，不猜测 |
| WIKI_RECALL | 已按项目、commit、模块检索并判断时效 | 无命中也记录检索行为 |
| DECOMPOSE | 每个目标模块具备结构化卡片和锚点 | 单模块失败可部分完成 |
| VERIFY | schema、路径、行号、commit、抽检全部通过 | 退回对应模块，不直接入库 |
| WIKI_COMMIT | 去重、冲突处理、敏感扫描和校验完成 | 写失败不重复盲写 |
| REPORT | 汇总结果、风险、未知项和后续动作 | 输出 PARTIAL_SUCCESS |

---

## 6. llm-wiki 知识积累功能

### 6.1 定位

`llm-wiki` 在本方案中指一个可持续维护的知识层，而非简单文件夹或聊天记录堆叠。它负责：

- 保存带来源的原子知识条目；
- 将模块、API、配置、调用链、坑点和决策互相链接；
- 在新任务开始前提供可过滤、可解释、带证据的检索结果；
- 随 commit 变化执行失效检测、冲突合并与版本追踪。

### 6.2 分层存储

```text
llm-wiki/
├── raw/          # 原始证据、脱敏日志、文档快照；只增不改
├── entries/      # 原子条目：module/api/config/pitfall/decision/concept/test
├── index/        # 关键词索引、符号索引、依赖关系、可选向量索引
├── schemas/      # 条目、检索与变更请求 schema
└── audit/        # upsert、冲突、失效、合并和访问审计
```

原始证据与编译后的知识 MUST 分离。wiki 条目保存结论和引用，不大段复制源码；受许可证限制的内容仅保存必要片段和定位信息。

### 6.3 条目最小格式

```yaml
---
id: mod-example
type: module
title: 一句话说明模块职责
project: example-sdk
commit: a1b2c3d
status: draft
confidence: 0.8
runtime_verified: false
source_refs:
  - kind: source
    locator: src/example.ts:42
    commit: a1b2c3d
  - kind: test
    locator: tests/example.test.ts:18
    commit: a1b2c3d
tags: [example, api]
links: []
created_at: YYYY-MM-DD
updated_at: YYYY-MM-DD
supersedes: null
---
# 结论

# 证据

# 未知项与适用边界
```

状态流转：

```text
draft → active → stale → active（重新验证）
                 ↘ conflict → active（合并裁决）
active/stale/conflict → deprecated（保留历史，不物理抹除）
```

### 6.4 必备 MCP 工具

| 工具 | 用途 | 关键输入 | 返回要求 |
|---|---|---|---|
| `wiki_search` | 任务前检索相关知识 | query、project、commit、types、status、top_k | 条目摘要、source_refs、score、staleness |
| `wiki_get` | 获取完整条目与关系 | id、revision | 完整条目、版本和链接 |
| `wiki_upsert` | 新建或更新条目 | entry、expected_revision、change_reason | id、revision、action、validation |
| `wiki_link` | 建立模块/API/坑点等关系 | from_id、to_id、relation、evidence | 关系 ID 与校验结果 |
| `wiki_mark_stale` | commit 或证据变化时标旧 | ids、new_commit、reason | 更新后的状态 |
| `wiki_validate` | 入库前 schema、锚点、敏感信息检查 | entry 或 batch_id | errors、warnings、normalized_entry |

注册为 MCP 后，完整工具名采用 `mcp__llm-wiki__<tool_name>`，并加入允许列表。搜索和读取 SHOULD 标记只读；upsert、link 和标旧 MUST 记录审计并处理并发版本冲突。

工具异常 SHOULD 以结构化错误返回给 Agent，使其能够重试、缩小范围或报告，而不是让宿主循环直接崩溃。

### 6.5 检索回流流程

1. 用任务目标生成查询：项目名、模块名、公开符号、配置项、错误码。
2. 先过滤 `project`、模块、状态和 commit，再执行关键词检索；规模或评测需要时增加向量检索与重排。
3. 返回少量高相关条目及其证据，不把整个 wiki 注入上下文。
4. Agent 对命中条目做当前源码核验；命不等于事实仍有效。
5. 无结果、低相关或全部过期时，回退到源码与官方文档，并记录 `wiki_recall.miss_reason`。
6. 最终回答优先引用已验证条目；相互冲突的条目同时呈现，不自动选择较新文本作为真相。

### 6.6 入库与更新策略

- curator 在任务收尾批量提炼，优先写高复用价值的坑点、接口约束、配置陷阱和架构决策。
- upsert 前 MUST 搜索候选重复项，执行“新建、更新、合并、忽略”四选一，并记录理由。
- 同一事实仅保留一个主条目；其他条目通过 `links` 关联，避免复制漂移。
- 新 commit 改变来源文件时，相关条目 SHOULD 自动标记 `stale`，等待重新验证。
- 更新采用 `expected_revision` 乐观锁；版本不一致时重新读取并合并，不覆盖他人修改。
- `confidence` MUST 结合证据类型、运行验证、复核次数和时效计算，不能仅由模型主观打分。
- 清理策略只废弃索引与状态，不删除审计历史；密钥一旦误入，立即撤销索引、脱敏并按安全流程处理。

---

## 7. 结构化输出契约

最终输出使用 JSON Schema 或等价的 Zod/Pydantic 模型校验。最小结构如下：

```json
{
  "type": "object",
  "required": ["status", "project", "baseline", "modules", "wiki_recall", "wiki_changes", "unknowns", "risks", "next_actions"],
  "properties": {
    "status": { "enum": ["DONE", "PARTIAL_SUCCESS", "BLOCKED", "STATIC_ONLY", "FAILED"] },
    "project": {
      "type": "object",
      "required": ["name", "commit", "depth"],
      "properties": {
        "name": { "type": "string" },
        "commit": { "type": "string" },
        "depth": { "enum": ["inventory", "interface", "implementation"] }
      }
    },
    "baseline": {
      "type": "object",
      "required": ["status", "commands", "runtime_verified"],
      "properties": {
        "status": { "enum": ["passed", "failed", "blocked", "skipped"] },
        "commands": { "type": "array", "items": { "type": "string" } },
        "runtime_verified": { "type": "boolean" }
      }
    },
    "modules": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["module", "responsibility", "inputs", "outputs", "dependencies", "anchors", "unknowns", "confidence", "runtime_verified"],
        "properties": {
          "module": { "type": "string" },
          "responsibility": { "type": "string" },
          "inputs": { "type": "array", "items": { "type": "string" } },
          "outputs": { "type": "array", "items": { "type": "string" } },
          "dependencies": { "type": "array", "items": { "type": "string" } },
          "anchors": { "type": "array", "items": { "type": "string", "pattern": "^[^:\\n]+:[0-9]+@[0-9a-fA-F]{7,40}$" } },
          "unknowns": { "type": "array", "items": { "type": "string" } },
          "confidence": { "type": "number", "minimum": 0, "maximum": 1 },
          "runtime_verified": { "type": "boolean" }
        }
      }
    },
    "wiki_recall": {
      "type": "object",
      "required": ["queried", "used_ids", "stale_ids"],
      "properties": {
        "queried": { "type": "boolean" },
        "used_ids": { "type": "array", "items": { "type": "string" } },
        "stale_ids": { "type": "array", "items": { "type": "string" } },
        "miss_reason": { "type": "string" }
      }
    },
    "wiki_changes": {
      "type": "array",
      "items": {
        "type": "object",
        "required": ["action", "entry_id", "reason"],
        "properties": {
          "action": { "enum": ["created", "updated", "merged", "ignored", "marked_stale"] },
          "entry_id": { "type": "string" },
          "reason": { "type": "string" }
        }
      }
    },
    "unknowns": { "type": "array", "items": { "type": "string" } },
    "risks": { "type": "array", "items": { "type": "string" } },
    "next_actions": { "type": "array", "items": { "type": "string" } }
  }
}
```

锚点中的路径 MUST 为仓库相对路径，以避免 Windows 盘符冒号破坏格式。结构化输出校验失败时 SHOULD 简化重试并保留错误，不得把未校验文本标记为成功结果。

---

## 8. 质量验收测试

| 测试 | 方法 | 最低通过标准 |
|---|---|---|
| 快照一致性 | 抽查报告锚点的 commit 与源文件 | 全部指向同一冻结快照 |
| 锚点有效性 | 自动检查路径存在、行号有效、内容支持结论 | 不得出现虚构路径或行号 |
| 模块覆盖 | 对照 inventory 与目标范围 | 目标模块均有卡片或明确失败原因 |
| 行为真实性 | 对比运行验证与静态推断标记 | 未运行项目不得声称运行已验证 |
| 写入边界 | 检查源工程 diff 与文件日志 | 源工程零修改，仅授权位置有写入 |
| 敏感信息 | 扫描报告、日志和 wiki | 无明文密钥、令牌和无关个人信息 |
| wiki 去重 | 对同批条目重复执行 upsert | 幂等或产生可解释更新，不重复刷屏 |
| wiki 检索 | 用上一轮问题执行新任务 | 能返回正确条目、证据和时效状态 |
| 冲突处理 | 输入相互矛盾的两份证据 | 标记 conflict，不静默覆盖 |
| 故障恢复 | 模拟工具失败、超时、结构化校验失败 | 可重试/降级，保留已完成产物和审计 |

建议先以人工标杆模块做端到端试点，人工抽检通过后再扩大模块范围；不要用“生成页数”衡量拆解质量。

---

## 9. 推荐落地顺序

| 阶段 | 实施内容 | 退出条件 |
|---|---|---|
| M0：人工标杆 | 完成 P0–P7，手工拆一个典型模块 | 标杆卡与评价规则由人确认 |
| M1：只读 Agent | scanner + reader + tracer + critic，暂不自动写 wiki | 同一模块自动结果通过人工抽检，源工程零修改 |
| M2：受控运行 | 增加 baseline-runner、命令白名单、日志和预算 | install/build/test 可重放且可审计 |
| M3：wiki 最小闭环 | 实现 search/get/upsert/validate，先关键词索引 | 第二次任务能命中并验证上一轮条目 |
| M4：持续知识治理 | 增加 stale/conflict、乐观锁、审计与检索评测 | 更新不覆盖冲突，过期知识不会被当作事实 |
| M5：按需扩展 | 向量检索、更多子代理、多人协作和 UI | 仅在指标证明有收益时增加复杂度 |

---

## 10. 实施前需由项目所有者确认的参数

```yaml
project_decisions:
  sdk_project_path: REQUIRED
  sdk_language: auto-detect
  analysis_goal: REQUIRED
  analysis_depth: interface
  module_scope: all-public-modules
  source_snapshot: REQUIRED
  output_dir: REQUIRED
  allow_project_command_execution: false
  allowed_network_domains: []
  llm_wiki_storage: local-versioned-directory
  llm_wiki_retrieval: keyword-first
  multi_user_mode: false
  max_turns: 50
  max_budget_usd: REQUIRED
```

未确认的参数不得由 Agent 擅自扩大权限；路径、预算和执行许可缺失时应阻塞或采用只读静态模式。

---

## 11. v2 相对 v1 的关键增强

1. 增加 Agent 可直接解析的执行契约、状态机和阶段门。
2. 将“基线失败即停止”改为可审计的 `static_only` 降级路径。
3. 将运行验证、源码事实、间接证据、推断和未知项分级，避免混淆。
4. 将单一 Agent 配置扩展为最小权限矩阵、上下文传递规则和会话恢复要求。
5. 将 wiki 从目录设计升级为检索、去重、冲突、时效、并发和审计的完整生命周期。
6. 增加最终 JSON 契约、锚点路径规范、质量验收和故障恢复测试。
7. 默认收紧命令、网络和无人值守权限，不以绕过权限替代安全控制。

---

## 12. 变更记录

| 版本 | 日期 | 变更 |
|---|---|---|
| v1 | 2026-11-12 | 首版：六项准备、三层结构、Agent 配置、wiki 设计与落地三步 |
| v2 | 2026-11-12 | 第二版：补充执行契约、状态机、降级策略、权限治理、知识生命周期、结构化结果与验收体系 |
