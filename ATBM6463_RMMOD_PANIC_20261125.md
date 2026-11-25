# ATBM6463 rmmod 崩溃（NULL pointer @ wait_for_common）日志分析

> 分析对象：`long_text_DCC7BF96-9528-4A9E-8189-3AF4B0C29593.txt`（2026-11-25 13:23:39 ~ 13:23:47 串口日志）
> 设备侧驱动版本：`SVN_VER=c9e78ed3, SVN_TIME=2026112415`（对应 `svn_version.h` 的 `0x5c9e78ed3 / 2026112415`）
> 内核：4.9.37，SMP PREEMPT THUMB2
> 结论：**日志暴露两个独立问题，一个已被当前工作区修复（需重新部署验证），另一个（rmmod 崩溃）尚未修复，本次已定位到确切代码行。**

---

## 1. 关键日志摘录

```
[-SYLG-]2026-11-25 13:23:39-410 reset net module
pps_system_cmd(Reset_Wifi)>>>
pps_system_cmd(insmod_4g) ret[256]>>>ok              ← 4G 未插入，脚本返回非 0 但当作 ok
...
pps_system_cmd(rmmod_wifi)>>>
rmmod: can't unload module 'atbm6463_wifi_sdio': No such file or directory   ← 此前未加载成功
pps_system_cmd(/usr/bin/rmmod_mmc)>>>
rmmod: can't unload module 'sdhci_lotus': No such file or directory
pps_system_cmd(/usr/bin/insmod_mmc) ret[0]>>>ok
pps_system_cmd(insmod_wifi)>>>
insmod atbm6463
[ 1292.828898] [atbm_log]:atbm_init_firmware
[ 1293.715565] [atbm_log]:SVN_VER=c9e78ed3,SVN_TIME=2026112415,DPLL_CLOCK=24
[ 1293.725063] [atbm_log]:----drvier support chip EROS
[ 1293.940694] [atbm_log]:atbm: mmc2 is not found.          ← ① 建链失败
pps_system_cmd(insmod_wifi) ret[0]>>>ok                    ← insmod 返回 0（模块已插入，但未绑定设备）
pps_system_cmd(echo INSERT > /sys/devices/platform/jz-sdhci.0/present)>>>
/bin/sh: can't create .../jz-sdhci.0/present: nonexistent directory   ← ② 用户态强制插卡恢复路径不存在
pps_system_cmd(rmmod_wifi)>>>
[ 1295.197569] [atbm_log]:atbm_release_firmware
[ 1295.202416] Unable to handle kernel NULL pointer dereference at virtual address 00000000   ← ③ panic
[ 1295.219497] Internal error: Oops: 817 [#1] PREEMPT SMP THUMB2
[ 1295.225233] Modules linked in: atbm6463_wifi_sdio(O-) mmc_block sdhci_lotus ...
[ 1295.237005] CPU: 0 PID: 3045 Comm: rmmod Tainted: G W O 4.9.37 #1
[ 1295.253357] PC is at wait_for_common+0x54/0xd8
[ 1295.278920] r7 : 00000002  r6 : bf850258  r5 : bf850254  r4 : 7fffffff
[ 1295.285440] r3 : 00000000  r2 : c2d6bf28  r1 : bf85025c  r0 : c2d6bf1c
[ 1295.384034] [<c0660268>] (wait_for_common) from [<c034f32b>] (SyS_delete_module+0xd7/0x12c)
[ 1295.400652] Code: 68eb 9104 60ea 9305 (601a) f8d8
[ 1295.410051] note: rmmod[3045] exited with preempt_count 1
...
insmod: can't insert '/lib/modules/atbm6463_wifi_sdio.ko': File exists   ← ④ 崩溃后模块无法再加载
```

---

## 2. 时间线还原

| 时间 | 事件 | 说明 |
| --- | --- | --- |
| 13:23:39.410 | 上层触发 `Reset_Wifi` | 业务侧"复位 WiFi"流程 |
| 13:23:39 | `rmmod_wifi` 失败（模块没加载）→ `rmmod_mmc` 失败 → `insmod_mmc` 成功 → `insmod_wifi` | 先卸载 MMC host 再重装，模拟 SDIO 复位 |
| 13:23:39.9 | `insmod atbm6463` 成功，日志 `atbm: mmc2 is not found.` | 驱动内 `atbm_detect_card()` 在系统里找不到 `mmc2` 主机 |
| 13:23:40.0 | 上层尝试 `echo INSERT > /sys/devices/platform/jz-sdhci.0/present` | 想靠 sysfs 人为触发插卡事件，**路径不存在，失败** |
| 13:23:41.4 | 上层 `rmmod_wifi` | 触发模块卸载 |
| 13:23:41.57 | `atbm_release_firmware` 打印后立刻 NULL deref panic | `rmmod` 进程被 Oops 中断 |
| 之后 | `insmod: File exists` | 模块停在 GOING 状态未释放，只能重启恢复 |

---

## 3. 问题①：`mmc2 is not found` —— 建链失败（当前工作区已修，待部署验证）

### 3.1 原因

- 日志运行的是 `platform_data.mmc_id = "mmc2"` 的旧配置版本；本板实际是 **mmc0 = SD 卡槽、mmc1 = 板载 WiFi**，`mmc2` 根本不存在，`atbm_detect_card()` 找不到 host，probe 不绑定设备。
- 进一步地，即便 `mmc_id` 正确，WiFi 复位后 SDHC 控制器可能停在 ADMA 错误/无中断状态，`mmc_detect_change` 级别的 rescan 不生效，必须 `mmc_hw_reset()`。

### 3.2 当前工作区的对应修复

| 改动 | 位置 | 状态 |
| --- | --- | --- |
| `mmc_id` `"mmc2"` → `"mmc1"` | `atbm_platform.c` `platform_data` | 已改 |
| `atbm_sdio_init()` 内对 `mci_host[1]` 做 `__mmc_claim_host` + `mmc_hw_reset` + 100 ms | `apollo_sdio.c` | 已改 |
| `atbm_detect_card()` 去掉 `host->card != NULL` 跳过逻辑 | `apollo_sdio.c` | 已改 |
| 新增 `/proc/sdio_rescan` 供用户态强制复位 | `apollo_sdio.c` | 已改 |

> 注意：日志里的驱动版本号与工作区 `svn_version.h` 一致，但打印的仍是 `mmc2`，说明**设备上运行的 `.ko` 并非由当前工作区源码编译**（或改了没重新编译/替换）。需要重新编译部署后再验证本节。

---

## 4. 问题③：rmmod 时 NULL pointer dereference —— **未修复，本次已定位根因**

### 4.1 崩溃点定位（证据链）

1. panic 前最后一条驱动日志是 `atbm_release_firmware`，位于 `apollo_sdio.c:1800` `apollo_sdio_module_exit()` 中。
2. `atbm_release_firmware()` 之后、`wait_for_completion()` 之前只有 `unregister_reboot_notifier / atbm_module_attribute_exit / ieee80211_atbm_mem_exit / ieee80211_atbm_skb_exit` 四个收尾调用，随后即：

```c
/* apollo_sdio.c:1805-1810 */
#ifdef LINUX_OS
	/* wait rcu sync complete */
	wait_for_completion(&atbm_rcu.completion);
	destroy_rcu_head_on_stack(&atbm_rcu.head);
#endif
```

3. PC 落在内核 `wait_for_common+0x54`；寄存器 `r5 = bf850254`、`r6 = bf850258`、`r1 = bf85025c` 均为**模块 .data/.bss 地址**（模块加载基址 `bf8xxxxx`），与 `&atbm_rcu` 位置吻合——说明是模块代码调用内核 `wait_for_completion(&atbm_rcu.completion)`。栈里只显示 `SyS_delete_module` 是 THUMB2 回溯丢失模块帧所致（4.9 的 `delete_module` 本身并不调用 `wait_for_common`）。
4. 反汇编片段 `(601a)` = `str r2, [r3, #0]`，而 `r3 = 00000000` → **向地址 0 写入**，即链表操作里 `prev->next = new` 的 `prev` 为 NULL。
5. 该行为正是 `do_wait_for_common()` 在 `x->done == 0` 时执行 `__add_wait_queue_tail(&x->wait, &wait)` 的结果：`completion.wait` 的 `wait_queue_head` 未被初始化（`head.next/prev == NULL`）。

### 4.2 根因代码

```c
/* apollo_sdio.c:537-547 */
static void atbm_asynchronize_rcu(void)
{
	static int init_cnt = 0;

	if (init_cnt){
		init_rcu_head_on_stack(&atbm_rcu.head);
		init_completion(&atbm_rcu.completion);   /* ← 只在 init_cnt != 0 时才初始化 */
		call_rcu(&atbm_rcu.head, atbm_wakeme_after_rcu);
	}
	init_cnt++;
}
```

`/proc/kallsyms` 之外无需其他证据即可判定缺陷：

1. `atbm_rcu` 是**静态全局**变量（`apollo_sdio.c:527`），初始零值：`completion.done = 0`、`completion.wait.head.next = NULL`。
2. `init_completion(&atbm_rcu.completion)` 被 `if (init_cnt)` 包裹，而 `init_cnt` 初值为 0。
3. `atbm_asynchronize_rcu()` **唯一的调用点**是 `atbm_sdio_thread_deinit()` 内的 `if (bh) { atbm_asynchronize_rcu(); kthread_stop(bh); }`（`apollo_sdio.c:572-575`）。
4. 本次日志中驱动根本没建成链路（`mmc2 is not found`），rx/tx 线程未启动或 `thread->thread` 为 NULL → `bh == NULL` → `atbm_asynchronize_rcu()` **从未执行**，`init_cnt` 始终为 0，`completion` **从未初始化**。
5. `apollo_sdio_module_exit()` 却**无条件**调用 `wait_for_completion(&atbm_rcu.completion)` → `do_wait_for_common()` 对未初始化的 `wait_queue_head` 做 `list_add_tail` → 写 NULL → Oops。

### 4.3 影响面（比日志更广）

| 场景 | 是否崩溃 | 说明 |
| --- | --- | --- |
| insmod 未绑定设备（找不到 host / 固件下载失败 / probe 失败）后 rmmod | **必崩** | `bh == NULL`，completion 从未初始化，即本次日志场景 |
| insmod 正常，rx+tx 两个线程都启动，rmmod | 不崩，但存在隐患 | 第二次调用时才 `init_completion` + `call_rcu`；只等最后一次 |
| 只有一个线程启动（如 rev 成功、xmit 失败） | **必崩** | 只调用一次 `atbm_asynchronize_rcu()`，落在 `init_cnt==0` 分支，不初始化 |
| 模块反复 insmod/rmmod | 每次都按上面重演 | `init_cnt` 是模块内 `static`，重新加载后 .bss 清零回到 0 |

另外两个潜在缺陷：
- `atbm_rcu.head` 是**静态全局**，却被 `init_rcu_head_on_stack()/destroy_rcu_head_on_stack()` 当作栈对象管理，属 API 误用（DEBUG_OBJECTS_RCU_HEAD 打开时会报错）。
- 若 rx/tx 都 `bh != NULL`，会**连续两次对同一个 `rcu_head` 调用 `call_rcu()`**，第二次可能覆盖仍在 RCU 队列中的节点，且 `init_completion()` 会把前一次的 `complete()` 结果清掉——属于潜在的 RCU 队列损坏/丢唤醒。

---

## 5. 修复方案（建议）

### 5.1 推荐：在卸载路径直接用同步 RCU

`atbm_sdio_thread_deinit()` 运行在进程上下文（rmmod / probe 错误路径），可以睡眠，直接用 `synchronize_rcu()` 最稳，同时彻底删掉异步 completion 机制：

```c
/* 删除 atbm_rcu_synchronize 结构、atbm_wakeme_after_rcu、atbm_rcu、
 * atbm_asynchronize_rcu，以及 module_exit 里的 wait_for_completion/destroy_rcu_head_on_stack */

static void atbm_synchronize_rcu(void)
{
	synchronize_rcu();
}

/* atbm_sdio_thread_deinit() 内 */
	if (bh) {
		atbm_synchronize_rcu();
		kthread_stop(bh);
	}
```

若担心 rmmod 耗时，也只是等一个 RCU 宽限期（毫秒级），远优于崩溃。

### 5.2 若要保留异步语义

必须做到"投递与等待严格配对"，且 `rcu_head` 不可跨调用复用同一个静态对象：

```c
/* 每个等待点独立分配，或每个线程一个 */
struct atbm_rcu_sync {
	struct rcu_head head;
	struct completion done;
};

static int atbm_asynchronize_rcu(struct atbm_rcu_sync *sync)
{
	init_completion(&sync->done);
	call_rcu(&sync->head, atbm_wakeme_after_rcu);
	return 0;   /* 由调用者负责 wait_for_completion(&sync->done) */
}
```

并在 `module_exit` 中改为：**只有确实投递过才等待**（用 `completion_done()` 或显式标志位判断），不要无条件 `wait_for_completion()`。

### 5.3 最小改动（不重构结构，1 行级）

如果只想立刻止血，把 `module_exit` 里的等待改为条件等待：

```c
#ifdef LINUX_OS
	if (completion_done(&atbm_rcu.completion))
		wait_for_completion(&atbm_rcu.completion);
	destroy_rcu_head_on_stack(&atbm_rcu.head);
#endif
```

> 说明：`completion_done()` 在 `done == 0` 时返回 false，可跳过未初始化场景的等待；但这只是绕过，未解决 5.3 表格中"只启动一个线程"和"重复 call_rcu"两个隐患，长期建议 5.1。

---

## 6. 问题② / ④ 的说明

- **② `/sys/devices/platform/jz-sdhci.0/present` 不存在**：上层脚本沿用的是早期平台的 sysfs 恢复路径，本平台 lotus sdhci 没有该节点，所以"强制插卡"动作一直无效——这也是现场必须靠反复 `rmmod/insmod` 硬恢复的原因。当前工作区新增的 `/proc/sdio_rescan` 正好可以替代，建议上层脚本改为：
  ```
  echo 1 > /proc/sdio_rescan      # slot 号：mmc1 → 1
  ```
  注意需在 atbm6463 模块加载后才有该节点。
- **④ `insmod: File exists`**：rmmod 过程中 Oops，模块停在 `GOING` 状态且未 `free_module()`，内核认为它仍存在，无法再次加载，只能重启。这是崩溃的后果，不是独立问题；根因修掉后自然消失。

---

## 7. 当前工作区改动与该日志问题的覆盖关系

| 日志问题 | 工作区是否已覆盖 | 说明 |
| --- | --- | --- |
| ① `mmc2 is not found` | ✅ 已覆盖 | `mmc_id` → `mmc1` + `atbm_sdio_init` 里 `mmc_hw_reset`；需重新编译部署验证 |
| ② 用户态 sysfs 恢复路径无效 | ✅ 部分覆盖 | 新增 `/proc/sdio_rescan`，但上层脚本未改（仍写 `jz-sdhci.0/present`） |
| ③ rmmod NULL deref panic | ❌ **未覆盖** | `atbm_asynchronize_rcu()` 的 `init_cnt` 逻辑与 `module_exit` 无条件 `wait_for_completion()` 均未改动 |
| ④ 崩溃后 `insmod: File exists` | ❌ 未覆盖（依赖 ③） | 修掉 ③ 后不再出现 |

---

## 8. 验证方法（修复 ③ 之后）

1. **必崩场景复现**：`rmmod sdhci_lotus` 后 `insmod atbm6463_wifi_sdio.ko`（此时必然 `mmc1 is not found` 或 probe 失败），再 `rmmod atbm6463_wifi_sdio`，循环 20 次：不出现 Oops。
2. **正常场景**：正常建链后 `rmmod`/`insmod` 20 次，`dmesg` 无 `wait_for_common`、无 `preempt_count` 告警。
3. **建链验证**：`dmesg | grep "is not found"` 应无输出；`ls /proc/sdio_rescan` 存在；`echo 1 > /proc/sdio_rescan` 后可重新识别到模组。
4. **回归**：插 SD 卡 + WiFi 同时工作，确认 `Probe called on removable sdio host` 过滤仍生效。

---

## 9. 结论

1. 这份日志里的 rmmod panic **不是** SD 卡抢绑问题、也**不是** `close_driver` 时序问题，而是 `atbm_rcu.completion` 在"驱动未建链（线程未启动）"时从未初始化，`module_exit` 却无条件 `wait_for_completion()` 导致的 NULL 链表写入。
2. 该缺陷的触发条件恰好被"WiFi 复位后找不到 host"放大：建链失败 → 线程不启动 → rmmod 必崩，形成"复位失败→rmmod 崩溃→模块卡在 GOING→只能重启"的死循环。
3. 当前工作区修复了建链失败的**诱因**（`mmc1` + `mmc_hw_reset`），因此现象可能不再出现；但代码缺陷仍在，任何 probe 失败路径（固件下载失败、SDIO 超时、线程创建失败）下的 rmmod 依然会崩，**必须独立修复**。
