# RTC AOV 闹钟校正修改说明

> 涉及内核：`source/kernel/linux-4.9.y`（`linux-5.10.y` 同构改动）
> 涉及文件：
> - `lotus/drivers/rtc/rtc-lotus.c`
> - `include/linux/lotus/rtc.h`（新增）
> - `lotus/machine/xmorca/pm.c`
>
> 来源补丁：`rtc.patch`（目标树版本已偏移，按语义移植）

---

## 1. 一句话结论

在 STR 休眠流程的**最后一跳之前**（`xmorca_dismmu_jump` 之前）插入一次闹钟"末班车"检查 `lotus_rtc_aov_check_alarmtime()`：如果 AOV 定时唤醒的闹钟将在 **30 ms 内到期或已经过期**，就把闹钟重新推到"当前时间 + 一个完整周期"上，避免设备进入低功耗后闹钟条件已被越过、再也醒不过来。

---

## 2. 背景：AOV 场景下 RTC 的角色

AOV（Always On Video）要求设备在 STR（Suspend To RAM）状态下周期性醒来抓帧，因此休眠期间**唯一的时间基准和唤醒源就是 RTC 闹钟**。

RTC 硬件提供两级闹钟匹配寄存器：

| 寄存器 | 地址 | 含义 |
|---|---|---|
| `RTC_MR_10MS` | 0x07 | 闹钟亚秒字段（单位 10 ms，0–99） |
| `RTC_MR_S` | 0x08 | 闹钟秒 |
| `RTC_MR_M` | 0x09 | 闹钟分 |
| `RTC_MR_H` | 0x0A | 闹钟时 |
| `RTC_MR_D_L/H` | 0x0B/0x0C | 闹钟日计数（低/高字节） |

周期由 `lotus_rtc_aov_set_alarm_time(dev, alarm_time, alarm_enable)` 下发，`alarm_time` 的单位是 **10 ms**（源码注释 `// alarm_time:单位为10ms`），保存在 `struct lotus_rtc` 的 `alarm_time` / `alarm_enable` 字段中。

正常流程由电源管理回调完成：

```
lotus_rtc_suspend()   [suspend_late]  ──►  now + alarm_time 写入 RTC 闹钟
        ...
xmorca_str_enter()                     ──►  真正掉电
        ...
（RTC 到期）                           ──►  硬件唤醒
lotus_rtc_resume()    [resume_early]  ──►  重新装载下一次闹钟
```

---

## 3. 修复的问题

### 3.1 问题一（主问题）：休眠收尾耗时吃掉闹钟余量，导致"睡死"

**现象**：AOV 模式下偶发设备进入 STR 后再也无法唤醒，只能靠看门狗/断电恢复。

**根因**：闹钟是在 `lotus_rtc_suspend()`（`suspend_late`）阶段就写好的，而真正掉电要等到 `xmorca_str_enter()` 的最后一句 `xmorca_dismmu_jump()`。这中间还夹着相当耗时的操作：

```181:195:source/kernel/linux-4.9.y/lotus/machine/xmorca/pm.c
	disable_cache();
	flush_cache_all();

	/* wait ddr do not write */
	if (wait_ddr_idle()) {
		pr_err("ddr is busy, can not entry str\n");
		return 1;
	}

	printk("xmorca ready to str ...\n");

	dump_reg("===PMC REG===", local_xmorca_pm_param.base_pmc_vir, BASE_PMC_PHY_ADDR, 0x70, "===END===");

	lotus_rtc_aov_check_alarmtime();
	xmorca_dismmu_jump(local_xmorca_pm_param.lp_entry_addr);
```

其中 `dump_reg()` 长度参数 `0x70` = 112 字节，每 4 字节一次 `printk`，共 **28 条串口日志**：

```7:25:source/kernel/linux-4.9.y/lotus/misc/misc.c
void dump_reg(char *head, u8 *v_addr, phys_addr_t p_addr, u32 length, char *tail)
{
	u32 i;

	if (!v_addr) {
		pr_info("Invalid v addr\n");
		return;
	}

	if (head)
		printk("%s\n", head);

	for (i = 0; i < length; i += 4) {
		printk("0x%X: %08x\n", p_addr + i, *((u32 *)(v_addr + i)));
	}

	if (tail)
		printk("%s\n", tail);
}
```

在 115200 波特率下，28 条 `0x%X: %08x` 级别的日志轻松消耗 **数十毫秒**，再加上 `flush_cache_all()` 与 DDR 空闲等待。于是时间线变成：

```
t0  lotus_rtc_suspend()      写闹钟 = t0 + alarm_time
t1  xmorca_str_enter()       flush_cache_all() / wait_ddr_idle() / 28 条 printk
t2  xmorca_dismmu_jump()     真正掉电
                             ↑ 若 (t2 - t0) >= alarm_time，闹钟匹配点已在
                               CPU 还活着的时候被越过，唤醒事件丢失
```

一旦闹钟匹配点在掉电前被越过，RTC 不会再产生唤醒中断，设备就"睡死"了。

**修复原理**：在 `xmorca_dismmu_jump()` **之前**增加一次兜底检查，把"将要过期"的闹钟重新推到未来一个完整周期。

```747:788:source/kernel/linux-4.9.y/lotus/drivers/rtc/rtc-lotus.c
#ifdef CONFIG_PM
#define AOV_PRECISION_COMPENSATION_MS     3//10ms
void lotus_rtc_aov_check_alarmtime(void)
{
	struct rtc_wkalrm alarm = {0};
	struct rtc_time linuxTime = {0};
	time64_t time, current_time;
	unsigned char ms, ms1, alarm_ms;
	struct lotus_rtc *rtc;
	int ret;

	if (!lotus_rtc_dev)
		return;

	rtc = dev_get_drvdata(lotus_rtc_dev);
	if (!rtc || !rtc->alarm_enable)
		return;

	ret = lotus_rtc_aov_read_time(lotus_rtc_dev, &linuxTime, &ms);
	if (ret != 0) {
		dev_err(lotus_rtc_dev, "read rtc current time failed when check alarm!\n");
		return;
	}

	current_time = rtc_tm_to_time64(&linuxTime) * 100 + ms;
	lotus_rtc_read_alarm(lotus_rtc_dev, &alarm);
	lotus_rtc_read(rtc->regs, RTC_MR_10MS, &alarm_ms);
	if ((current_time + AOV_PRECISION_COMPENSATION_MS)
		< (rtc_tm_to_time64(&alarm.time) * 100 + alarm_ms))
		return;

	time = rtc_tm_to_time64(&linuxTime) + rtc->alarm_time / 100;
	ms1  = ms + (rtc->alarm_time % 100) + 1;
	if (ms1 > 99) {
		time += 1;
		ms1  -= 100;
	}
	rtc_time64_to_tm(time, &alarm.time);
	alarm.enabled = rtc->alarm_enable;
	lotus_rtc_aov_set_alarm(lotus_rtc_dev, &alarm, ms1);
	mdelay(10);
}
```

判定条件（全部换算到 **10 ms 为单位**）：

```c
current_time = seconds * 100 + ms;          // 当前时刻
alarm_time   = seconds * 100 + alarm_ms;    // 已装载的闹钟

if (current_time + 3 < alarm_time)  return; // 还剩 > 30ms，安全，不动
                                            // 否则：重新装载
```

- `AOV_PRECISION_COMPENSATION_MS = 3` → **3 × 10 ms = 30 ms** 的安全余量。
- 这 30 ms 对应的是"检查返回 → `xmorca_dismmu_jump` 关 MMU → PMC/RISC-V 掉电时序"这一段残留路径的耗时。若剩余时间不足以安全走完这段，就认为该闹钟已经"来不及了"。
- 重新装载的目标时刻是 `now + alarm_time`（一个完整周期），并额外 `+1`（10 ms）偏移，避免恰好落在当前 10 ms 刻度上导致边界重复触发。
- 末尾 `mdelay(10)` 是必要的：闹钟寄存器通过 SPI 写入，`lotus_rtc_aov_set_alarm()` 只是把值写进 RTC 寄存器，需要给 RTC 常电域留出锁存时间，否则掉电瞬间新值可能尚未生效。这与驱动里 `RTC_WRITE_TIME_MS = 15` 的写入时序约定同源。

> 说明：`lotus_rtc_suspend()` / `lotus_rtc_resume()` 里也存在完全相同的 `now + alarm_time + 1` 算术，本函数刻意与之保持一致，便于对照维护。

### 3.2 问题二：读回闹钟丢失亚秒精度

`lotus_rtc_read_alarm()` 只回读秒及以上字段，**不读 `RTC_MR_10MS`**：

```485:508:source/kernel/linux-5.10.y/lotus/drivers/rtc/rtc-lotus.c
static int lotus_rtc_read_alarm(struct device *dev,
				struct rtc_wkalrm *alrm)
{
	...
	lotus_rtc_read(rtc->regs, RTC_MR_S, &time_str.second);
	lotus_rtc_read(rtc->regs, RTC_MR_M, &time_str.minute);
	lotus_rtc_read(rtc->regs, RTC_MR_H, &time_str.hour);
	lotus_rtc_read(rtc->regs, RTC_MR_D_L, &time_str.dayl);
	lotus_rtc_read(rtc->regs, RTC_MR_D_H, &time_str.dayh);
```

因此如果只用 `lotus_rtc_read_alarm()` 的返回值做比较，闹钟的 10 ms 分量会被当成 0，比较结果最多偏差 99 × 10 ms ≈ **1 秒**，判定会失真。

**修复原理**：在新函数里显式补读一次亚秒寄存器，把精度补回来：

```c
lotus_rtc_read_alarm(lotus_rtc_dev, &alarm);
lotus_rtc_read(rtc->regs, RTC_MR_10MS, &alarm_ms);   // 补齐 10ms 分量
```

这是本次改动里最关键的一行——没有它，30 ms 级别的余量判定毫无意义。

### 3.3 问题三：`dump_rtc_reg()` 声明分散

修改前，5.10 的 `pm.c` 在函数体附近散落着一个本地 `extern` 声明：

```c
extern void dump_rtc_reg(void);
```

这类"就地 extern"容易与真实原型漂移（参数、返回值、是否改名都无人校验）。

**修复原理**：新增 `include/linux/lotus/rtc.h` 作为 AOV RTC 接口的唯一声明点，`pm.c` 与 `rtc-lotus.c` 统一 `#include <linux/lotus/rtc.h>`，删掉本地 `extern`。

```1:16:source/kernel/linux-4.9.y/include/linux/lotus/rtc.h
#ifndef _LOTUS_RTC_H_
#define _LOTUS_RTC_H_

#include <linux/rtc.h>

extern void lotus_rtc_aov_check_alarmtime(void);

extern int lotus_rtc_aov_read_time(struct device *dev, struct rtc_time *time, unsigned char *ms_count);
extern int lotus_rtc_aov_set_alarm_time(struct device *dev, unsigned int alarm_time, unsigned char alarm_enable);
extern int lotus_rtc_aov_get_resume_time(struct device *dev, struct rtc_time *time, unsigned char *ms_count);
extern int lotus_rtc_aov_get_suspend_time(struct device *dev, struct rtc_time *time, unsigned char *ms);
extern int lotus_rtc_aov_get_current_time(struct device *dev, struct rtc_time *time, unsigned char *ms);

#endif /* _LOTUS_RTC_H_ */
```

> 5.10 版本的头文件额外声明 `extern void dump_rtc_reg(void);`，因为 5.10 的 `pm.c` 会调用它（4.9 的 `pm.c` 不调用）。

### 3.4 附带项：移除 `s_set_default_time`（本树已不存在，无实际改动）

补丁还删除了 `s_set_default_time` 静态变量与 `g_is_set_rtc_default_time()` 导出函数，以及 `lotus_rtc_probe()` 里的 `s_set_default_time = 1;`。

该机制原本用于让其它驱动判断"RTC 时间是否已被初始化过"（典型用途是用编译时间戳兜底设置默认时间）。现在时间基准改由 `register_persistent_clock()` 提供：

```728:740:source/kernel/linux-4.9.y/lotus/drivers/rtc/rtc-lotus.c
static int __init lotus_rtc_late_register(void)
{
	int ret;

	ret = register_persistent_clock(NULL, lotus_rtc_read_persist_clock);
	...
}
late_initcall(lotus_rtc_late_register);
```

**注意**：本次目标树（4.9.y / 5.10.y）中这些代码**早已不存在**，因此该 hunk 属于"已生效内容"，移植时无需再做任何修改。

---

## 4. 改动清单

| 文件 | 类型 | 内容 |
|---|---|---|
| `include/linux/lotus/rtc.h` | 新增 | AOV RTC 接口统一声明（5.10 额外含 `dump_rtc_reg`） |
| `lotus/drivers/rtc/rtc-lotus.c` | 修改 | `+1` 行 include；`+42` 行新增 `lotus_rtc_aov_check_alarmtime()` |
| `lotus/machine/xmorca/pm.c` | 修改 | `+1` 行 include；`+1` 行在 `xmorca_dismmu_jump()` 前调用检查函数；5.10 另删本地 `extern dump_rtc_reg()` |

---

## 5. 调用位置

```189:195:source/kernel/linux-4.9.y/lotus/machine/xmorca/pm.c
	dump_reg("===PMC REG===", local_xmorca_pm_param.base_pmc_vir, BASE_PMC_PHY_ADDR, 0x70, "===END===");

	lotus_rtc_aov_check_alarmtime();
	xmorca_dismmu_jump(local_xmorca_pm_param.lp_entry_addr);
```

必须放在 `xmorca_dismmu_jump()` **之前**：该函数会清 MMU 使能位（`bic r0, r0, #0x1`）并直接 `mov pc, r1` 跳入低功耗入口，之后内核代码与 `ioremap` 映射都不再可用，无法再访问 RTC 寄存器。

```514:523:source/kernel/linux-4.9.y/lotus/machine/xmorca/pm_lp_entry.S
.global xmorca_dismmu_jump
.type   xmorca_dismmu_jump, %function
xmorca_dismmu_jump:
	dsb
	isb
	mov r1, r0
	mrc p15, 0, r0, c1, c0, 0
	bic r0, r0, #0x1
	mcr p15, 0, r0, c1, c0, 0
	mov pc, r1
```

---

## 6. 边界与风险（需注意）

1. **周期漂移而非单次顺延**
   重装载目标是 `now + alarm_time`，即以"检查时刻"为新基准。若某次因日志过长触发了顺延，本次唤醒周期会整体后移一个周期，唤醒节奏出现一次抖动（不会累积放大，但单次采样间隔会变长）。

2. **30 ms 余量是经验值**
   `AOV_PRECISION_COMPENSATION_MS = 3` 覆盖的是"检查返回 → 掉电完成"的残留路径。若后续在这条路径上增加更多 `printk`/延时操作，该值需要同步调大。

3. **`#ifdef CONFIG_PM` 的链接隐含依赖**
   `lotus_rtc_aov_check_alarmtime()` 的定义被包在 `#ifdef CONFIG_PM` 内，但 `pm.c` 中的调用**没有**对应的条件编译保护。当前配置满足条件，可正常链接：
   ```
   CONFIG_PM=y
   CONFIG_PM_SLEEP=y
   CONFIG_SUSPEND=y
   CONFIG_RTC_DRV_LOTUS=y      # 内建，非模块
   ```
   若将来出现 `CONFIG_PM=n` 的配置，`pm.c` 会报未定义引用。

4. **`alarm_enable` 的配置者不在本仓库**
   全树检索未发现 `lotus_rtc_aov_set_alarm_time()` 的调用点（仅有头文件声明与定义），说明 AOV 唤醒周期由仓库外的模块/用户态配置。若 `alarm_enable` 未被置位，新函数会直接返回，不做任何事——这是预期行为。

5. **读写 RTC 失败时静默跳过**
   `lotus_rtc_aov_read_time()` 返回非 0 时只打一条 `dev_err` 就返回，不会阻塞休眠。极端情况下（RTC 总线异常）仍可能出现漏唤醒，但这属于硬件/总线故障，不应在休眠路径上做重试阻塞。

---

## 7. 验证方法

**静态检查**
```bash
grep -n 'lotus_rtc_aov_check_alarmtime' \
  source/kernel/linux-4.9.y/lotus/drivers/rtc/rtc-lotus.c \
  source/kernel/linux-4.9.y/lotus/machine/xmorca/pm.c
```
应能看到定义（rtc-lotus.c）与调用（pm.c）各一处。

**运行时观察**
1. 串口日志中 `===PMC REG===` 之后、`xmorca ready to str ...` 之后应能看到 RTC 相关时间打印（若开启 `_RTC_AOV_DEBUG`）。
2. 将 AOV 周期设为较短值（如 20–30 个 10 ms 单位），反复进出 STR，确认不再出现"进入后无唤醒"。
3. 对比修改前后：修改前在 `dump_reg` 输出较长时命中概率高；修改后应稳定唤醒。

**回归点**
- 正常唤醒后抓帧间隔是否仍在预期范围内（检查第 6.1 条的周期漂移是否可接受）。
- `rtc->alarm_enable == 0` 时（非 AOV 场景）休眠/唤醒行为应完全不变。

---

## 8. 时间基准换算速查

| 量 | 单位 | 换算 |
|---|---|---|
| `alarm_time` | 10 ms | 100 = 1 秒 |
| `ms` / `alarm_ms` | 10 ms（0–99） | 寄存器原始值 |
| `current_time` / `alarm_time` 比较值 | 10 ms | `seconds * 100 + ms` |
| `AOV_PRECISION_COMPENSATION_MS = 3` | 10 ms | 30 ms 余量 |
| 重装载偏移 `+1` | 10 ms | 10 ms，避开当前刻度 |
| `mdelay(10)` | ms | 10 ms 寄存器锁存等待 |
