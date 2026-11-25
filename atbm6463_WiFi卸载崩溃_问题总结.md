# ATBM6463 WiFi 驱动卸载崩溃 —— 问题总结

- 日志：`2026-11-24_172001.log`（11711 行，内核 4.9.37 #1）
- 崩溃时刻：`17:57:48`，内核 uptime `2120.68s`（约 35 分钟）
- 处理结论：已从 5.10 分支驱动移植修复到当前工程，**代码改动 +150/−10 行，5 个文件**

---

## 1. 问题现象

### 1.1 前置异常（崩溃前 23 分钟就开始）

```
17:27  net wireless is abnormal 2 hours, try to reset net module
17:34  sdhci: Cmd 0x353a(SDIO CMD53) 超时, ADMA Err 0x60
       atbm_after_load_firmware: enable_irq: can't read config register
       atbm_load_firmware ERROR! → atbm_sdio_xmit_deinit / rev_deinit
17:42  同样的 CMD53 超时 + atbm_load_firmware ERROR!（第 2 次）
       rmmod_wifi → insmod atbm6463（第 1 轮）
17:50  rmmod_wifi → insmod atbm6463（第 2 轮）+ rmmod_mmc
```

`atbm_cmd52_abort` 在崩溃前共出现 **154 次**（每次 `ret=-110`，即 ETIMEDOUT），说明 SDIO 通道已经完全不通，应用在反复尝试卸载/加载驱动。

### 1.2 崩溃现场

```
17:57:48  pps_system_cmd(rmmod_wifi) → insmod atbm6463
          atbm_sdio_disconnect → atbm_unregister_common
          atbm_sdio_xmit_deinit → tx_thread:exit
          atbm_sdio_rev_deinit
          → Unable to handle kernel NULL pointer dereference at 00000000
          → kernel BUG at mm/slub.c:3873!
          → Kernel panic - not syncing: Fatal exception in interrupt
```

两颗 CPU 同时崩，表现不同：

| CPU | 进程 | 崩溃点 | 直接原因 |
|---|---|---|---|
| CPU0 | `nn.det.3` | `kfree+0x40` ← `rcu_process_callbacks+0x2ad` | RCU 软中断回调里 `kfree()` 了非法对象（slub `BUG_ON(!PageCompound(page))`） |
| CPU1 | `rmmod` | `kthread_stop → exit_creds → __put_task_struct → NULL` | 对已释放/已退出的 `task_struct` 二次 stop |

---

## 2. 根因分析

### 2.1 直接死因

**`slub.c:3873` 的含义：**

```c
page = virt_to_head_page(x);
if (unlikely(!PageSlab(page))) {
    BUG_ON(!PageCompound(page));   /* 3873 */
```

`kfree(x)` 收到的指针既不在 slab page 上也不是 compound page —— 典型的重复释放/野指针。调用来自 RCU 回调链：

```
rcu_process_callbacks (softirq)
  → __rcu_reclaim()          kernel/rcu/rcu.h:106
      → 若 head->func 被识别为 kfree_rcu offset
          → kfree((void *)head - offset)   → BUG_ON
```

**CPU1 的二次崩溃：**

```
atbm_sdio_disconnect → atbm_core_release → atbm_unregister_common
  → sbus_xmit_deinit / rev_deinit
    → atbm_sdio_thread_deinit（栈上显示为 atbm_wakeme_after_rcu+0x5a，内联符号）
      → kthread_stop(bh) → 已释放 task_struct → NULL deref
```

### 2.2 为什么会走到这一步

`atbm_asynchronize_rcu()` 使用**模块级全局 RCU 对象**：

```c
static struct atbm_rcu_synchronize atbm_rcu;          /* 全局 */

static void atbm_asynchronize_rcu(void)
{
    static int init_cnt = 0;                          /* 跨 insmod/rmmod 不重置 */
    if (init_cnt) {
        init_rcu_head_on_stack(&atbm_rcu.head);       /* 对全局对象用 "on_stack" 宏 */
        init_completion(&atbm_rcu.completion);
        call_rcu(&atbm_rcu.head, atbm_wakeme_after_rcu);
    }
    init_cnt++;
}
```

多次 probe 失败 + 多次 rmmod/insmod 下，**同一个全局 `rcu_head` 被重复 `call_rcu`**，前一次回调未执行完就被重置，RCU 回调链被破坏；`rcu_process_callbacks()` 遍历时把垃圾 `func` 误判为 `kfree_rcu` 偏移 → CPU0 的 slub BUG。

同时 RX/TX 线程收到终止标志后直接 `break` 退出，可能先于 `kthread_stop()` 结束，导致后者操作已释放的 task → CPU1 的 NULL deref。

### 2.3 判定

| 层次 | 结论 |
|---|---|
| 触发条件 | SDIO 固件加载持续失败（CMD53 异常），应用反复 rmmod/insmod |
| 直接死因 | RCU 回调链破坏 → 非法 kfree；`kthread_stop` 二次操作 task |
| 代码根因 | 全局 RCU 对象被重复 `call_rcu`；线程退出与 `kthread_stop` 无同步；卸载期间无硬件访问门禁 |
| 内核侧 | 4.9.37 的 `__rcu_reclaim` 对损坏的 `func` 无防御，属受害者 |

---

## 3. 为什么旧分支驱动有修复

对比 `/home/wuandong/work/goke_repository/os/source/wifi_drivers/atbm6463`（5.10 分支），发现它包含多条直接针对该场景的修复，而当前工程版本缺失：

| B 版有、A 版缺 | 对应本问题的哪个环节 |
|---|---|
| RX/TX 线程 `while (!kthread_should_stop()) msleep(100)` | **CPU1 的 `kthread_stop` 二次释放** |
| `close_driver` 尽早设置 + 5 处检查 | 卸载期间不再访问 SDIO/寄存器 |
| `mmc_hw_reset` + `/proc/sdio_rescan` | CMD53 超时/ADMA 错误的 host 异常恢复 |
| ioctl 中 timer/workqueue 完整清理 | 残留 work 回调访问已释放内存 |
| `reload_fw` → `err3` | 避免固件加载失败时 insmod 卡死 |

---

## 4. 已完成的修复

从 B 版移植到当前工程（保留 A 版已有的 probe 过滤、NULL 检查、PM 错误路径修复）：

1. **线程退出等待 `kthread_should_stop()`** —— 解决 CPU1 崩溃
2. **`close_driver` 保护** —— `main.c` 尽早设置，`apollo_sdio.c` 4 处检查
3. **`mmc_hw_reset`** —— 每次加载前复位 SDIO host（4.9/5.10 双 API 适配）
4. **`/proc/sdio_rescan`** —— 运行时恢复节点（`echo 1/2` 复位对应 host）
5. **ioctl timer/workqueue 完整清理**
6. **`reload_fw` → `err3`** —— 避免异常下 insmod 卡死
7. **日志降噪 + `MAX_RETRY` 3** —— 减少刷屏与卸载时长重试
8. **Makefile 支持 `KVERSION=4.9/5.10`** —— 双内核构建

详细变更见 `atbm6463_WiFi驱动修复移植说明.md`。

---

## 5. 验证状态与待办

| 项目 | 状态 |
|---|---|
| C 源码编译（5.10 环境） | ✅ 0 error |
| modpost 链接 | ⚠️ 5.10 内核未开 `CONFIG_MAC80211`，`ieee80211_*` 符号缺失（环境配置问题） |
| 4.9 最终 ko 出包 | ❌ `out/xm7206v11a/linux-4.9.y` 已被清理，需重建内核后编译 |
| 设备现场验证 | ❌ 待出包后验证 |

**下一步**：

```sh
# 1) cfg.mk 切回 linux-4.9.y
# 2) ./build.sh kernel
# 3) cd source/drivers/wifi_drivers/atbm6463
#    make install platform=PLATFORM_GK7206 KVERSION=4.9
#    make strip   platform=PLATFORM_GK7206 KVERSION=4.9
# 4) 替换 rootfs 中 ko 并重新出包
```

---

## 6. 经验与后续建议

1. **不要在 SDIO 通信异常时用 rmmod/insmod 反复重试** —— 这是触发条件。应用侧应改为：固件加载失败 → `echo N > /proc/sdio_rescan` 复位 host → 重试，而不是卸载驱动。
2. **全局 `rcu_head` 是禁忌** —— 每次同步应使用独立对象，或直接 `synchronize_rcu()`。后续应彻底删除 `atbm_rcu` / `atbm_asynchronize_rcu()`，用内核标准 API。
3. **线程退出协议必须完整** —— `rcu_assign_pointer(thread, NULL)` + `kthread_stop()` 之间要有明确的生命周期，避免线程先退出。
4. **两条工作线要合流** —— 当前工程（4.9）和另一仓库（5.10）各自修了不同的问题，长期应统一代码基线，避免重复踩坑。
5. **上板前先确认 `panic_on_oops`** —— 本次两颗 CPU 连续崩，第一现场的 RCU 回调信息被后续崩溃覆盖；建议临时开 `echo 1 > /proc/sys/kernel/panic_on_oops` 抓首现场。
