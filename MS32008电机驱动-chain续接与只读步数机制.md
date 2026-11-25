# MS32008 驱动：段间续接（chain）与只读步数接口

> 对应实现：`driver/plat/goke_7206/ms32008.c`
> 对应补丁：`ms32008-chain_4.patch`（已合入，并做了 ARM32 编译修正）
> 关联文档：`docs/MS32008N1_数据手册解读与使用规则.md`
> 更新日期：2026-11-24
>
> 本文另含两章延伸内容：**第 10 节** 2P4W 与 4P5W 在芯片操作上的差异、**第 11 节** 双电机并发电流过大的治理方案。

---

## 1. 要解决的问题

原 `ms32008_run()` 每下发一段运动都执行"完整启动流程"：

```
force_stop(id, 0)  →  msleep(4 * pps_cycle_us * 5 / 1000)  →  pd_enable(id, 1)
→  msleep(10)  →  set_freq  →  set_pulse  →  set_direction  →  load_config
```

即每次都要：**先确保不处于强停、把桥驱断电再重新使能、插入两段延时、再写 7 个寄存器**。

后果：

- 一段运动的**下发开销**与段长无关，固定是"毫秒级延时 + 若干 I2C 事务"，实测约 30~65ms 量级（取决于 `cycle_us` 与 I2C 速度）；
- 上层做长行程时通常把大行程切成小段连续下发（每段 ≤ 4095 步，受 `pulseRecord` 12bit 限制），于是**每段之间白白停转 30~65ms**，表现为动作慢、有周期性顿挫；
- 桥驱 `pdEN` 反复关开，段间还多一次电流建立时间。

上层并没有要求"每段之间必须停车"，这是驱动实现带来的额外开销。

---

## 2. 芯片侧依据（为什么可以不停车直接接下一段）

| 手册规则 | 对本机制的意义 |
|---|---|
| `msMode/dir/freq/pulse` 是**缓存寄存器**，`confLoad`（0x01 写 ACH=bit7 / BCH=bit6）才生效 | 下一段只需改写缓存 + 一次 `confLoad`，不需要重新使能桥驱 |
| 每个通道只有 **1 组缓存**，`confLoad` 在配置组边界生效 | 段内写入的新配置会在**当前段结束时**接上，不会打断当前段 |
| 状态寄存器 0x1D/0x2D：bit2 = `xch_BUSY`（有指令缓存）、bit3 = `xch_Running` | 芯片侧有指令缓存/执行机制，配置组之间可以无缝衔接 |
| `forceStop=1` 期间 `confLoad` 无效 | 快路径因此**不写** 0x02，保持 `forceStop=0` |
| `pdEN`、`lowDivLevel`、`motorType` 等即时生效 | 快路径只需保证 `pdEN` 保持 1，无需重复写 0x10/0x20 |

结论：**同轴、同向、桥驱已使能且未強停**时，下一段只需要"写缓存 + `confLoad`"，芯片会在上一段走完后立刻接着走，段间不空转、不断电。

---

## 3. 核心机制

### 3.1 状态结构

```126:132:driver/plat/goke_7206/ms32008.c
struct ms32008_chain_state {
    int valid;
    int direction;               /* 与 ms32008_run 内 direction 编码一致: 0正转 1反转 */
    uint64_t last_issue_ms;      /* 上一次下发时刻 */
    uint32_t last_dur_ms;        /* 上一段理论时长 */
};
static struct ms32008_chain_state g_chain[2];   /* 下标 = enum pps_motor_id */
```

每轴一份（`PPS_MOTOR_ID_PAN = 0`、`PPS_MOTOR_ID_TILT = 1`），字段语义：

| 字段 | 含义 | 由谁写 |
|---|---|---|
| `valid` | 该轴是否处于"可续接"状态 | `ms32008_run()` 成功下发后置 1；`stop`/重新 `init` 时清 0 |
| `direction` | 上一段的方向（0 正转 / 1 反转） | `ms32008_run()` |
| `last_issue_ms` | 上一段下发时刻（`ktime_get_ns()/1e6`） | `ms32008_run()` |
| `last_dur_ms` | 上一段**理论**运行时长 = `steps * cycle_us / 1000` | `ms32008_run()` |

### 3.2 续接判定

```812:815:driver/plat/goke_7206/ms32008.c
        uint64_t elapsed = now_ms - g_chain[id].last_issue_ms;
        int can_chain = g_chain[id].valid
                        && g_chain[id].direction == direction
                        && elapsed <= (uint64_t)g_chain[id].last_dur_ms + MS32008_CHAIN_MARGIN_MS;
```

三个条件同时满足才走快路径：

1. `valid`：上一次下发成功、此后没发生过 `stop` / 重新初始化；
2. **同向**：反向必然要走"強停 + 断电 + 换向"，属于本质上的新会话；
3. **在时间窗内**：`elapsed <= 上一段理论时长 + 2000ms`。

第 3 条的物理含义是"上一段（可能）还在走，或者刚走完不久，芯片缓存/桥驱状态仍然有效"。

```124:124:driver/plat/goke_7206/ms32008.c
#define MS32008_CHAIN_MARGIN_MS (2000)  /* 上一段理论结束时刻后的续接宽限期 */
```

宽限期的取值依据（补丁注释同样写明）：

- 必须**明显大于**慢路径耗时（约 65ms），否则 `stop` 之后的第一段总走慢路径，之后一段时间轴"回不到"快路径；
- 宽限期本身**不承担 standby 安全职责**：芯片是否掉进 standby 由 `ms32008_run()` 入口的 `ms32008_get_standby()` 读 0x00 bit1 判断，若已 standby 则强制重新 `init`，而重新 `init` 会作废续接状态。

### 3.3 快路径 vs 慢路径

```826:845:driver/plat/goke_7206/ms32008.c
        mutex_lock(&lock_motor);

        if (can_chain) {
            /* 续接: 桥驱保持使能, 直接更新下一段配置, 段间无空转 */
            set_freq(id, cycle_us);
            set_pulse(id, steps);
            set_direction(id, direction);
            load_config(id);
        } else {
            force_stop(id, 0);
            msleep(4 * pps_cycle_us * 5 / 1000);
            pd_enable(id, 1);
            msleep(10);
            set_freq(id, cycle_us);
            set_pulse(id, steps);
            set_direction(id, direction);
            load_config(id);
        }

        mutex_unlock(&lock_motor);
```

| 项 | 慢路径（新会话） | 快路径（续接） |
|---|---|---|
| `force_stop` | 写 0x02 清强停 | 跳过（保持 0） |
| 段前延时 | `msleep(4*cycle_us*5/1000)` + `msleep(10)` | 无 |
| `pd_enable(1)` | 写 0x10/0x20，桥驱重新使能 | 跳过（保持使能） |
| 配置写入 | freq/pulse/dir + `confLoad` | 同 |
| 段间空转 | 有（数十 ms） | 无，芯片在当前段结束时接上 |
| 适用 | 首段、反向、stop 后、standby 恢复后 | 同向连续段 |

### 3.4 状态更新与失效

**置位**（每段下发成功后，无论快慢路径）：

```847:850:driver/plat/goke_7206/ms32008.c
        g_chain[id].valid = 1;
        g_chain[id].direction = direction;
        g_chain[id].last_issue_ms = now_ms;
        g_chain[id].last_dur_ms = (uint32_t)div_u64((uint64_t)steps * cycle_us, 1000);
```

**失效**共三处：

| 时机 | 代码位置 | 原因 |
|---|---|---|
| `ms32008_stop()` 入口 | `ms32008_chain_invalidate(id);`（876 行） | stop 会強停 + `pd_enable(0)` 断电，桥驱状态已丢 |
| `ms32008_run()` 中检测到需要重新 `ms32008_init()` | 795~796 行，PAN/TILT 全部作废 | 重新初始化后桥驱状态未知 |
| 间接：AOV 进入 `ms32008_set_initstate(0)` | 设 `ms32008_motor_inited=0` → 下次 `run` 重新 init → 走上一行 | 唤醒后芯片状态需重建 |

`ms32008_stop()` 里读步数、清步数的顺序**未改动**（先 `get_steps` 再 `clear_steps`），保证 `stop` 的返回值语义不变。

### 3.5 续接在什么情况下触发（使用结论）

**触发条件（三者同时满足）**

| 条件 | 判定 | 说明 |
|---|---|---|
| `valid` | 上一次 `run` 成功下发后置 1 | `stop`、重新 `init`、AOV 后清 0 |
| **同向** | `g_chain[id].direction == direction` | 反向必须强停 + 断电 + 换向，不能续接 |
| **时间窗** | `elapsed <= last_dur_ms + 2000ms` | 上一段还在走，或刚结束不超过 2s |

其中 `last_dur_ms = steps * cycle_us / 1000`；`2000ms` 宽限必须明显大于慢路径耗时（约 65ms），否则 stop 后第一段总走慢路径。

**前置条件**

1. 板级 `PPS_BOARD_FLAGS_SUPPORT_MS32008_MOTOR` 已置位；
2. 读 `0x00` bit1 判断未进入 standby（已 standby 会强制重新 `init`，chain 作废）；
3. `steps > 0`，且是同一轴（`g_chain[]` 按 PAN/TILT 分开）。

**不会触发（走慢路径）**

| 场景 | 原因 |
|---|---|
| 上电/首次运行 | `valid = 0` |
| 调用过 `ms32008_stop()` | stop 内 `ms32008_chain_invalidate()` |
| 反向运行 | `direction` 不一致 |
| standby 唤醒 / 重新 `init` | 桥驱状态未知，chain 全部作废 |
| AOV `set_initstate(0)` 后 | 下次 `run` 重新 init → 作废 |
| 两段间隔超过 `last_dur_ms + 2s` | 时间窗超时 |
| 上一次 `run` 失败 | `valid` 不会置 1 |

**典型使用场景**

- **长行程连续切段**：大行程切成 ≤4095 步的小段，同向连续下发；段间不再空转 30~65ms。
- **加减速斜坡**：同方向、不同 `cycle_us` 的连续段，切段不触发断电/重新使能。
- **双轴错峰/时间片**：同轴两段间隔仍在窗口内时，本轴继续走快路径。
- **运行中同向改速**：上一段未结束时下发同向新段，新配置进缓存，当前段结束后自动接上。

**不适用/注意**

- 反向不能续接；
- chain 是**覆盖式续接**，只有 1 组缓存，不能排队多段；
- 段间等待完成再下发仍可走快路径，但会有空档；要无缝必须在当前段结束前把下一段写进缓存；
- 多线程同轴下发可能误判（`g_chain` 无锁）。

**一句话**：同一轴、同方向、上一段理论时长 + 2s 内连续下发下一段，且中间没有 stop / 重新 init / AOV 时，命中快路径：不 forceStop、不延时、不重开 pdEN，只写配置 + `confLoad`。

> 详细优化原理见 8.1/8.2；覆盖式续接的边界见第 9 节 P1。

---

## 4. 步数记账语义的变化（重要）

旧实现每段 `run` 开头都 `clear_steps(id)`，因此 `stop` 读回的 `pulseRecord` 就等于"本段实际走了多少步"。

续接模式下**不能**再每段清零：

- 清零会抹掉上一段**尚未发完的尾步计数**（上一段还在走时计数器仍在累加），导致记账丢步；
- 因此快路径下计数器改为**整会话累计**。

```817:824:driver/plat/goke_7206/ms32008.c
        /*
         * 续接时不能 clear_steps: 清零会丢掉上一段尚未发完的尾步计数,
         * 让计数器整会话累计, 应用层读累计值做差分即可精确记账。
         * clear_steps 内部会取 lock_motor, 必须放在加锁之前。
         */
        if (!can_chain) {
            clear_steps(id);   /* 新会话起点清零, 保证 STOP 读数=本次会话执行步数 */
        }
```

由此推导出两条使用规则：

1. **`ms32008_stop()` 返回的步数**：仍是"本次会话（自上次非续接起点清零以来）累计步数"，与 `stop` 前的累计值一致，不因续接而失效；
2. **运行中想拿"已走步数"**：用新增的只读接口 `MOTOR_GET_STEPS` 周期读取，**做差分**得到区间步数，不要当单段步数使用。

---

## 5. 新增只读步数接口 `MOTOR_GET_STEPS`

### 5.1 调用链

| 层 | 位置 | 内容 |
|---|---|---|
| ioctl 号 | `driver/include/pps_strnio.h:609` | `MOTOR_GET_STEPS _IOWR(MOTOR_IOC_MAGIC, 17, PTMOTOR_CTRL *)`（cmd 17，原表最大到 16，无冲突） |
| ioctl 分发 | `driver/init.c:816` | 读 `PTMOTOR_CTRL`，按 `motor_type` 选轴，回填 `step_num` |
| 通用封装 | `driver/strnio_device.c:811` | `pps_step_motor_read_steps(id)`，校验 `ops` 与 `PPS_BOARD_FLAGS_SUPPORT_MS32008_MOTOR` |
| ops 钩子 | `driver/strnio_device.h:319` | `int (*m_motor_read_steps)(struct pps_board *bd, enum pps_motor_id id)` |
| 板级注册 | `driver/plat/goke_7206/board.c:155` | `.m_motor_read_steps = ms32008_read_steps` |
| 驱动实现 | `driver/plat/goke_7206/ms32008.c:524` | `ms32008_read_steps()` → `get_steps()` 读 0x1E/0x1F（TILT）或 0x2E/0x2F（PAN） |

### 5.2 语义

- **只读**：不加 `forceStop`、不动 `pdEN`、不 `load_config`，因此**不会打断正在进行的运动**，这是它和 `MOTOR_STOP_*` 的本质区别；
- 读的是 `pulseRecord`（12bit，最大 4095），**单方向累计**，反向时数值可能回绕；
- 分段累加/防回绕的换算由上层负责（`step_num` 直接透传寄存器值）。

---

## 6. 并发与锁

| 资源 | 保护方式 |
|---|---|
| I2C 配置写序列（freq/pulse/dir/confLoad、force_stop、pd_enable） | `lock_motor` |
| `clear_steps()` | 函数内部自行取 `lock_motor`，因此调用点必须在 `mutex_lock` **之前**（代码注释明确写了这一点） |
| `g_chain[]` | **无锁**：假定同一轴的运动命令由应用串行下发（ioctl 单线程） |

风险：若上层多线程同时对同一轴调用 `ms32008_run()`，`g_chain[]` 判定与更新可能交叉，理论上会出现"误判可续接"。当前使用形态（一个电机控制线程）下不触发。

---

## 7. 时序对比

**旧流程（每段都慢）**

```
段1: [強停][延时30ms+10ms][断电][使能][写5次I2C] 走 N1 步
段2: [強停][延时30ms+10ms][断电][使能][写5次I2C] 走 N2 步
        ↑ 段间电机完全停转，肉眼可见顿挫
```

**续接流程**

```
段1: [強停][延时][断电][使能][写配置] 走 N1 步 ─┐
段2:                        [写配置+confLoad] 走 N2 步 ─┤ 桥驱持续使能，段间无空转
段3:                        [写配置+confLoad] 走 N3 步 ─┘
stop: [強停][断电][读步数][清步数] 且作废续接状态
```

---

## 8. 本次合入 patch 的优化点详解

> 补丁：`ms32008-chain_4.patch`（已在 `ms32008.c` 上合入）。
> 设计原则：**不改芯片时序、不改上层 ioctl 语义、不引入队列/线程**，只在 `run` 入口增加一次"能否续接"的判断，并补一个只读步数接口。

### 8.1 优化点一：同向连续段的续接快路径（核心）

**问题**

原 `ms32008_run()` 每段都执行完整启动流程：

```
force_stop → msleep(4*cycle_us*5/1000) → pd_enable(1) → msleep(10)
→ set_freq → set_pulse → set_direction → load_config
```

固定开销与段长无关：两段延时（约 30~65ms）+ 多次 I2C + 桥驱断电/重新使能。上层把长行程切段时，每段之间都会停转、断电、重新建立电流。

**做法**

每轴维护 `g_chain[]`，`run` 入口判定 `can_chain`：

- `valid`：上次下发成功，之后没有 stop/重新 init；
- **同向**：`direction` 一致；
- **时间窗**：`elapsed <= last_dur_ms + 2000ms`。

命中快路径时只做：

```
set_freq → set_pulse → set_direction → load_config
```

**不写** 0x02（forceStop）、**不 msleep**、**不重开 pdEN**；芯片在当前段结束时自动接上缓存段。

**收益**

- 段间不再断电/重新使能：无空转、无电流建立时间、无周期性顿挫；
- 每段下发从"两段延时 + 多次 I2C"降到"配置写 + confLoad"（约 5~7 次 I2C）；
- 上层做长行程、加减速斜坡、双轴错峰时，切段成本近似为零（见第 11 节）。

**代价/边界**

- 快路径是"覆盖式续接"，不是排队：同一通道只有 1 组缓存，后到的同向段会覆盖尚未执行的缓存段（第 9 节 P1）；
- 反向、stop 后、re-init/AOV 后必须走慢路径，保证换向与桥驱状态正确。

**量化对比**

| 项 | 慢路径 | 快路径 |
|---|---|---|
| `forceStop`（0x02） | 1 次写 | 跳过 |
| 段前延时 | 20~65ms | 0 |
| `pdEN`（0x10/0x20） | 1 次写（重新使能） | 跳过 |
| 配置写 + confLoad | 有 | 有 |
| 段间空转/断电 | 有 | 无 |
| 适用 | 首段、反向、stop 后、standby 恢复后 | 同向连续段 |

### 8.2 优化点二：续接判定的时间窗（为什么是 2s）

**问题**

续接必须判断"上一段是否还在走/刚走完不久"。芯片没有直接给出"上一段还剩多少"的可读字段，只能用软件时间估算。

**做法**

`last_dur_ms = steps * cycle_us / 1000`，宽限 `MS32008_CHAIN_MARGIN_MS = 2000ms`：

- 必须明显大于慢路径耗时（约 65ms），否则 stop 后第一段总走慢路径，之后一段时间回不到快路径；
- 宽限期**不承担 standby 安全职责**：入口仍用 `get_standby()` 读 0x00 bit1，已 standby 则强制重新 init，init 会作废 chain 状态。

**收益**

- 不增加任何芯片读操作即可覆盖"段还在走"和"刚走完"两种正常连续下发；
- 判定失败时只是退回慢路径，不会产生错误动作（安全兜底）。

**边界**

- 时间窗基于理论时长；若实际被 UVLO/OTS/中断阻塞，可能提前判可续接，靠芯片缓存语义兜底（第 9 节 P1）；
- `last_dur_ms` 为 `uint32_t`，约 49 天才可能溢出，实际不会发生。

### 8.3 优化点三：步数记账从"每段清零"改为"整会话累计"

**问题**

原实现每段 `run` 开头 `clear_steps()`，`stop` 读到的 `pulseRecord` 就是"本段步数"。续接模式下如果继续清零，会抹掉上一段尚未发完的尾步计数（上一段还在走时计数器仍在累加），导致丢步。

**做法**

- 快路径**不清零**；只有非续接（新会话）才 `clear_steps()`；
- `pulseRecord` 在会话内整段累计；
- `stop()` 返回"本次会话累计步数"，语义与旧版一致（旧版每段清零，stop 读本段；新版只在会话起点清零，stop 读整会话）；
- 运行中要拿区间步数，用 `MOTOR_GET_STEPS` 周期读、做差分。

**收益**

- 续接不丢尾步；
- `stop` 的返回值语义保持不变，上层无需改；
- 运行中可无侵入地读进度。

**边界**

- `pulseRecord` 是 12bit（最大 4095），单方向累计，反向可能回绕；长行程需要上层做差分/回绕处理（第 9 节 P3）。

### 8.4 优化点四：新增只读步数接口 `MOTOR_GET_STEPS`

**问题**

`MOTOR_STOP_*` 是破坏性操作：会 forceStop、关 pdEN、清计数，不能用来"边跑边看进度"。

**做法**

新增一条只读 ioctl（cmd 17）和对应 ops 钩子，调用链见第 5.1 节：

| 层 | 位置 | 内容 |
|---|---|---|
| ioctl | `pps_strnio.h` | `MOTOR_GET_STEPS` |
| 分发 | `init.c` | 按 `motor_type` 选轴，回填 `step_num` |
| 封装 | `strnio_device.c` | `pps_step_motor_read_steps(id)` |
| ops | `strnio_device.h` | `m_motor_read_steps` |
| 实现 | `ms32008.c` | `ms32008_read_steps()` → `get_steps()` |

**收益**

- 不加 forceStop、不动 pdEN、不 confLoad，不打断运动；
- 可用于 UI 进度、软限位、运行中差分记账。

**边界**

- 只读值仍是 `pulseRecord`（12bit、单方向累计）；
- 只有支持 `PPS_BOARD_FLAGS_SUPPORT_MS32008_MOTOR` 的平台有该钩子（第 9 节 P3）。

### 8.5 优化点五：续接状态的显式失效

**问题**

stop 会 forceStop + `pd_enable(0)` 断电；重新 init 后桥驱状态未知。若继续认为"可续接"，快路径会在错误状态下写缓存。

**做法**

三处失效：

| 时机 | 动作 | 原因 |
|---|---|---|
| `ms32008_stop()` 入口 | `ms32008_chain_invalidate(id)` | stop 断电，桥驱状态丢失 |
| `ms32008_run()` 需要重新 init | PAN/TILT 全部作废 | init 后状态重建 |
| AOV `set_initstate(0)` | 下次 run 重新 init → 作废 | 唤醒后需要重建 |

**收益**

- 快路径只在"同向、桥驱已使能、未强停、未重新 init"时生效；
- stop/re-init 后不会误续接。

### 8.6 优化点六：ARM32 可移植性修正（`div_u64`）

**问题**

原始 patch 直接用 `ktime_get_ns() / 1000000ULL` 和 `(u64)steps * cycle_us / 1000`，在 ARM32 上生成 64/64 除法 libcall，modpost 报：

```
ERROR: modpost: "__aeabi_uldivmod" [driver/strnio.ko] undefined!
```

**做法**

- 改用内核 `div_u64()`；
- 补 `#include <linux/math64.h>`。

**收益**

- ARM32 模块可以正常链接；
- `div_u64` 走 `do_div` 的常量优化路径，避免 libgcc 依赖。

**边界**

移植到其它内核时检查：是否有 `div_u64`/`<linux/math64.h>`、`CONFIG_AEABI`、以及 `-Werror` 下的 64 位符号转换告警（第 12 节）。

### 8.7 优化点七：最小侵入的并发/锁改动

**做法**

- I2C 配置写序列仍由 `lock_motor` 保护；
- `clear_steps()` 内部自己取锁，所以调用点放在 `mutex_lock` 之前；
- `g_chain[]` 不加锁，假定同一轴命令由应用串行下发（ioctl 单线程）。

**收益**

- 没有新增线程、队列、定时器；
- 对原驱动的改动集中在 `run`/`stop`/`init` 三处，易于回退和 review。

**边界**

- 多线程同时对同一轴 `run` 时，`g_chain` 判定可能交叉，理论上误判可续接（第 6 节、第 9 节 P2）。

### 8.8 优化效果总结

| 指标 | 优化前 | 优化后 |
|---|---|---|
| 同向连续段段间空转 | 30~65ms/段 | 0 |
| 段间桥驱断电/重新使能 | 有 | 无 |
| 长行程切段观感 | 周期性顿挫 | 连续 |
| 运行中读步数 | 只能 `MOTOR_STOP_*`（破坏性） | `MOTOR_GET_STEPS` 只读 |
| 步数记账 | 每段清零 | 整会话累计 + 差分 |
| ARM32 构建 | modpost 失败 | 通过 |
| 新增线程/队列 | — | 无（保持最小侵入） |

---

## 9. 边界与已知限制

| 级别 | 项 | 说明 |
|---|---|---|
| P1 | 快路径是**覆盖**而非排队 | 上一段未走完时又来同向段，直接改写缓存 → 上一段剩余部分被替换。上层若依赖"每段都完整走完"，必须在段间等待完成（FLAG 中断或轮询 `xch_Running`/`MOTOR_GET_STEPS`） |
| P1 | 时间窗用**理论时长**判定 | 若实际运行被 UVLO/OTS/中断阻塞，`elapsed` 可能早于真实结束 → 仍判可续接，靠芯片缓存语义兜底；若芯片此刻 `xch_BUSY` 已满，新配置可能延迟生效 |
| P2 | 反向/换频大跨度仍走慢路径 | 属设计取舍：换向必须強停断电，否则有失步风险 |
| P2 | `g_chain` 无锁 | 见第 6 节 |
| P2 | 长段（几十秒以上） | `last_dur_ms` 为 `uint32_t`，最大约 49 天，无溢出风险；但时间窗 = 段长 + 2s，段内任意时刻都被判可续接 |
| P3 | `pulseRecord` 12bit | 单段 >4095 步会回绕，这是原有限制，chain 未改变 |
| P3 | `MOTOR_GET_STEPS` 仅 ms32008 平台 | `pps_step_motor_read_steps()` 对其它平台返回 -1 |

---

## 10. 2P4W 与 4P5W 在芯片操作上的差异

同一颗 MS32008 用 `10H/20H` 的 D7 位（`motorType`）选择电机类型，但这不是"换个标志位"那么简单：**两种电机对应的是两套完全不同的驱动策略**（PWM 恒流 vs 电平直通、高细分 vs 整步），连带 `amp`、`pulse` 对齐、初始化写寄存器范围都不同。

### 10.1 配置差异总表（对照当前实现）

```249:312:driver/plat/goke_7206/ms32008.c
    if (ctx->board.flags & PPS_BOARD_FLAGS_SUPPORT_TWO_PHASE_MOTOR) {
        ... 2P4W：motorType=0, lowDivLevel=0(PWM), msMode=0x3(1/32),
            forceStopPos=0x2, amp=0x68(80%)，只写 10H/11H/16H
    } else {
        ... 4P5W：motorType=1, lowDivLevel=1(电平), msMode=0x8(整步),
            forceStopPos=0x3, 不写 amp，循环写 10H~16H + 1DH~1FH
    }
```

| 维度 | 2P4W（两相四线） | 4P5W（四相五线） | 代码行 |
|---|---|---|---|
| `motorType`（10H/20H D7） | 0 | 1 | 252 / 280 |
| `lowDivLevel`（10H/20H D4） | **0 = PWM 斩波** | **1 = 电平（全压直通）** | 255 / 283 |
| `msMode`（11H/21H D7:D4） | `0x3` = **1/32 细分** | `0x8` = **整步 1/1**（电平模式只允许 1/1、1/2） | 256 / 284 |
| `amp`（16H/26H） | **生效**：占空比即相电流幅值，`0x68` = 80% | **不生效**：写什么都不做斩波，电流由 VM / 相电阻决定 | 262 / 275；4P5W 分支不设 amp |
| `forceStopPos`（11H D3:D2） | `0x2` = 2 相位置（保持力矩最大） | `0x3` = 1 相位置，但**整步下 00/01/11 都等效 10** → 实际仍停在 2 相位置 | 257 / 285 |
| `pulse` 有效粒度 | 1/4 步（D1:D0 全有效） | 寄存器仍是 1/4 步单位，但**整步时 D1:D0 被忽略** → 必须 4 的倍数；1/2 时 2 的倍数 | — |
| 初始化写寄存器范围 | 按需只写 10H/11H/16H | `0x10~0x16` 再 `0x1D~0x1F` 全写一遍，确保各相初态确定 | 254~263 / 286~294 |
| 电流波形 | 斩波恒流 + 细分正弦化 → 平滑、噪声小 | 方波电平换相 → 冲击大、噪声大、发热高 | — |
| 软件限流能力 | **有**（调 `amp` 即可） | **无**（只能靠电源余量、错峰、降速） | — |
| 失步风险 | 低（细分 + 恒流） | 高（整步全压，启动电流冲击最大） | — |

### 10.2 逐条解释

**1）`lowDivLevel`：PWM 还是电平，这是最根本的区别**

- `lowDivLevel=0`（PWM）：芯片内部按 `stm_fsw` 设置开关频率，对绕组**斩波恒流**，通过调节占空比把相电流钳制在 `amp` 设定的幅值上。电流可控、与 VM 波动基本无关，是"电流源"行为。
- `lowDivLevel=1`（电平）：H 桥对应相**全导通不斩波**，绕组直接吃 VM，相电流 ≈ `(VM - Vce) / Rcoil`，只受线圈直流电阻限制，是"电压源"行为。发热与冲击都由电机参数和电源决定，**软件无法限流**。

这也是为什么手册规定"四相五线只能用电平驱动"——四相五线是单极（5 线共抽头）接法，无法用两相四线的双极斩波桥序驱动。

**2）`msMode`：细分范围被驱动方式卡死**

- 2P4W 用 1/32：每个 1/4 步内部再分 32 个电流台阶，电流正弦化，转矩平稳、噪声低；
- 4P5W 电平模式只允许 **1/1 或 1/2**，当前取整步：每一步是整相开通/关断，电流阶跃最大 → 启动瞬间反电动势最小、电流峰值最高，也最容易失步。

**3）`amp` 只对 PWM 恒流模式有意义**

`amp` 的本质是"最大输出占空比"，在电平模式下没有斩波过程，写进去等于无效字节。因此：

- 2P4W 机型可以做**动态降额**（双轴并发时 80% → 60%）来削峰；
- 4P5W 机型只能靠**错峰、加减速斜坡、电源余量**，不能靠软件降电流。

**4）`pulse` 的低位对齐**

`pulse` 单位是 1/4 步，但硬件按细分模式忽略低位：

| 细分 | 无效位 | 要求 |
|---|---|---|
| 1/32 等细分 | 无 | 任意值 |
| 1/2 | D0 | 2 的倍数 |
| 整步 1/1 | D1:D0 | 4 的倍数 |

不对齐的后果是"下发了 N 步、实际走了 floor(N/4)*4 步"，大行程会持续丢步。本次 patch 未处理这一点，需要上层保证整步模式下 `pulse` 为 4 的倍数（1/2 模式下为 2 的倍数）。

**5）`forceStopPos`**

2P4W 显式选 2 相位置（两相通电，保持力矩最大）；4P5W 写的是 1 相位置，但整步下硬件把 `00/01/11` 统一等效为 2 相位置，所以实际停止相位两者一致。

**6）初始化写法**

4P5W 分支把 `0x10~0x16`、`0x1D~0x1F` 整段写一遍，是为了让电平模式下四相初态明确（避免上电残值导致某相半开）；2P4W 只写真正需要的 3 个寄存器。

---

## 11. 双电机并发电流过大：成因与治理

### 11.1 量化前提

| 项 | 值 | 出处 |
|---|---|---|
| 单通道步进 H 桥 | ±1.0A 连续，峰值 ±1.2A | 手册解读 §3.1 |
| 直流（IRCUT）H 桥 | ±0.8A 连续，峰值 ±0.9A | 手册解读 §3.1 |
| 当前 `amp` | `0x68` = 104/130 ≈ **80%** | `ms32008.c:262/275` |
| 双轴同时运行 | 峰值 ≈ 2 × 1.2A × 80% ≈ **1.9A**（5V 约 9.6W） | 推算 |
| 叠加 IRCUT DC | 再 +0.8A | 手册解读 §3.1 |
| `amp` 生效时机 | 写入**立即生效**，不参与 `confLoad` | 手册解读 §4（16H） |

### 11.2 先分清两类成因

| 类型 | 现象 | 本质 | 对策 |
|---|---|---|---|
| **A. 启动尖峰** | 起步 5~20ms 内电流尖峰超限、随后稳态正常 | 反电动势小 + 两轴同时从静止起步 | 加减速斜坡 + 启动错峰（不损扭矩） |
| **B. 稳态超限** | 全程两路满幅 PWM 之和超过电源能力 | 额定/线径/适配器不足 | 降 `amp`、时间片交替、换电源加电容 |

**判定方法**：电流探头或电源侧串采样电阻，看双轴启动瞬间（<50ms）与匀速阶段（>300ms）的电流比。比值接近 1 说明是 B；明显大于 1 说明 A 占主导。

### 11.3 手段 1：加减速斜坡 + 双轴启动错峰（首推）

把"一大段"拆成"`cycle_us` 由大到小"的若干小段：

```
段1: cycle=3000us, 40 步    ← 慢速起步，避开堵转电流
段2: cycle=2000us, 60 步
段3: cycle=1500us, 100 步
段4: cycle=1000us, 剩余步数  ← 到达目标速度
```

本次合入的 chain 机制让这件事几乎零成本：**连续同向段走快路径，只写配置 + `confLoad`，不重新使能桥驱**，所以拆段既没有额外的数十毫秒开销，也不会顿挫。

双轴错峰：

```c
static atomic64_t g_axis_start_ms;          /* 两轴共享 */
/* run 入口：距另一轴启动不足 30ms 则补 sleep */
```

改动落点：在 `ms32008_run()` 外再包一层 `ms32008_run_ramp(bd, id, forward, steps, cycle_us)`，按斜坡表切段调用 `ms32008_run()`。

### 11.4 手段 2：双轴并发时动态降 `amp`（改动最小，损失扭矩）

`amp` 即时生效，可在 `ms32008_run()` 内按"另一轴是否在跑"选档：

| 场景 | amp 值 | 电流幅值 |
|---|---|---|
| 单轴运行 | `0x68` | 80% |
| 双轴并发 | `0x4E`（≈0x82×0.6） | 60% |
| 双轴并发 + 供电偏弱 | `0x41` | 50% |

代码要点：

1. 判定并发**必须**用 `g_motor_run_status`（`ms32008.c:112`）里的位，不能用 `is_running()` 读寄存器——两轴几乎同时下发时，对方可能还没来得及真正转起来，会双方都判成"单轴"；
2. 位操作要用 `atomic` 或加锁，保证"读旧状态 → 置位 → 选档"原子；
3. `ms32008_stop()` 里恢复 80%；
4. **4P5W（电平驱动）下 `amp` 不生效**，这类机型此手段无效（见第 10 节）。

### 11.5 手段 3：稳态必须双轴满速 → 时间片交替（兜底）

把两轴切成 30~50ms 时间片交替推进，任何时刻只有一路在大电流换相。代价：

- 停下的一路若保持 `pdEN=1`，其**保持电流仍接近满幅**，削峰效果打折；
- 要真正省电必须 `pd_enable(0)`，而重新使能要走慢路径（`msleep` + 重新上电），会出现周期性顿挫与失步风险；
- 斜向移动观感可接受，快速跟踪场景会抖。

因此这是"电源确实不够"时的最后手段。

### 11.6 手段 4：IRCUT DC 通道与电机互斥

`DC_CTRL`（0x03）单通道 ±0.8A，与双轴运动同时动作会再叠加。在 `ms32008_ircut_set()` 入口加一次"电机运行中则等待空闲"（或反向让电机让路）几乎零成本。

### 11.7 硬件层

| 手段 | 说明 |
|---|---|
| 电源额定 | 双轴满速按 `2 × 1.2A × 80% + 30% 余量 ≈ 2.5A@5V` 设计，按峰值而非均值选型 |
| 储能电容 | VM 就近 ≥470µF 低 ESR；每颗芯片 VM 脚再并 10µF + 0.1µF |
| 走线/地 | VM、MGND 加宽，单点接地；避免大电流回流拉低逻辑地导致 UVLO 误触发 |
| 软启动 | 电源模块若支持则限制上电斜率，否则用软件斜坡替代 |

### 11.8 故障兜底

利用已有状态位闭环：`1DH/2DH` 的 D1=`chipUVLO`、D2=`cacheBusy`、D3=`Running`。

- 双轴运动期间检测到 UVLO 置位 → 立即把 `amp` 降到 50~60%，并把后续运动改为串行；
- 事件位是缓存、不自动清，处理完写 `0DH` 清除；
- `ms32008_set_initstate(0)`（AOV 进入）已清 `g_motor_run_status`，此处无需额外处理。

### 11.9 推荐组合

| 场景 | 方案 |
|---|---|
| 默认（推荐落地） | 手段 1（斜坡 + 双轴错峰 20~50ms）+ 手段 4（DC 互斥） |
| 电源余量不足、可接受轻微扭矩下降 | 再加手段 2（并发降 `amp` 到 60%），仅 2P4W 有效 |
| 电源严重不足 | 手段 3 时间片交替 + 硬件补电容/换电源 |

**落地前需确认**：① 电源规格（5V / 最大电流，POE 或适配器）；② 机型是 2P4W 还是 4P5W（决定降 `amp` 是否有效）；③ 能否接受"启动多 20~50ms、并发时扭矩降一档"。

不建议把 `amp` 降到 60% 以下作为长期默认值：细分下保持力矩同样按比例下降，斜向大行程末端容易失步，表现为"位置慢慢偏"。

---

## 12. 移植/构建注意（本次实际踩到的坑）

原始 patch 直接编译**无法通过 modpost**：

```
ERROR: modpost: "__aeabi_uldivmod" [driver/strnio.ko] undefined!
```

原因：`ktime_get_ns() / 1000000ULL` 与 `(u64)steps * cycle_us / 1000` 在 ARM32 上生成 64/64 除法 libcall。修正为内核 `div_u64()`（走 `do_div` 的常量乘加路径），并补头文件：

```14:14:driver/plat/goke_7206/ms32008.c
#include <linux/math64.h>
```

```811:811:driver/plat/goke_7206/ms32008.c
        uint64_t now_ms = div_u64(ktime_get_ns(), 1000000);
```
```850:850:driver/plat/goke_7206/ms32008.c
        g_chain[id].last_dur_ms = (uint32_t)div_u64((uint64_t)steps * cycle_us, 1000);
```

移植到其它内核的检查项：

1. 是否有 `div_u64()` / `<linux/math64.h>`；
2. 内核是否开启 `CONFIG_AEABI`（影响 `do_div` 的常量优化路径）；
3. 模块编译带 `-Werror` 时，注意 `uint64_t` 比较与符号转换告警。

---

## 13. 验证

**编译**（模块，goke_7206 平台）：

```bash
export LC_ALL=C ARCH=arm \
       CROSS_COMPILE=/opt/toolchains/gk/gk7206/arm-gcc12.2.0-linux-uclibceabi/bin/arm-gcc12.2.0-linux-uclibceabi- \
       DEV_TYPE_CFLAGS=goke_7206 GROUP_TYPE_CFLAGS=home CONFIG_MEARI_STRNIO=m
make -C /home/wuandong/work/goke_repository/os/out/xm7206v11a/linux-5.10.y M=$PWD/driver modules
```

结果：`LD [M] strnio.ko` 通过，`-Werror` 下无告警。

**实测建议**

1. 连续下发同向小段（如 200 步 × 20 段），示波器/电流探头看段间是否有断电间隙——快路径应无间隙；
2. 段间插入 `MOTOR_GET_STEPS` 打印，确认累计值单调、差分≈下发步数；
3. `stop` 后立刻再 `run` 同向：第一段应走慢路径（有一次断电），第二段起恢复快路径；
4. 反向运行：每段都应走慢路径，动作有轻微停顿属预期；
5. AOV 进出后首段：应走慢路径并重新 `init`（日志 `ms32008 init success!`）。

---

## 14. 本次变更文件清单

| 文件 | 行数变化 | 内容 |
|---|---|---|
| `driver/plat/goke_7206/ms32008.c` | +103 / -19 | chain 结构、判定与快慢路径、`ms32008_read_steps()`、`div_u64` 修正 |
| `driver/plat/goke_7206/ms32008.h` | +1 | `extern int ms32008_read_steps(...)` |
| `driver/plat/goke_7206/board.c` | +1 | `.m_motor_read_steps = ms32008_read_steps` |
| `driver/include/pps_strnio.h` | +1 | `MOTOR_GET_STEPS`（cmd 17） |
| `driver/init.c` | +23 | ioctl `case MOTOR_GET_STEPS` |
| `driver/strnio_device.c` | +14 | `pps_step_motor_read_steps()` |
| `driver/strnio_device.h` | +2 | 回调指针 + 函数原型 |

当前构建树使用 `ms32008.o`。

---

## 15. 版本记录

| 日期 | 版本 | 说明 |
|---|---|---|
| 2026-11-23 | v1.0 | 合入 `ms32008-chain_4.patch`；补 ARM32 `div_u64` 修正；补 `board.c` 钩子 |
| 2026-11-23 | v1.1 | 新增第 10 节（2P4W/4P5W 芯片操作差异）、第 11 节（双电机并发电流治理：斜坡错峰、动态降 amp、时间片交替、DC 互斥、硬件与 UVLO 兜底） |
| 2026-11-24 | v1.2 | 删除 V2 相关描述；第 8 节重写为 patch 优化点详解；新增 3.5 续接触发条件与使用场景 |
