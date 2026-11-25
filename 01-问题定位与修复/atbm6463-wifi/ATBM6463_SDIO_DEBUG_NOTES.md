# ATBM6463 SDIO 驱动调试总结

> 记录范围：`source/drivers/wifi_drivers/atbm6463` 从接入到当前工作区状态的全部问题定位与修复。
> 依据：提交 `32a79ef28`（已入库）+ 当前未提交工作区改动（10 个文件，+272/-68 行）+ 代码内调试注释 + 现场串口日志现象。
> 平台：GK7206（xm7206v11a），内核 linux-4.9.y，WiFi 芯片 ATBM6463（高拓，full-mac，SDIO 接口）。

---

## 1. 背景与硬件拓扑

| 项 | 说明 |
| --- | --- |
| 芯片 | ATBM6463，SDIO 接口，固件在驱动 insmod 时下载，驱动向系统注册有线网卡而非 mac80211 设备 |
| SDIO host | `mmc0` = 可插拔 SD 卡槽（dts：`cd-gpios`，removable）；`mmc1` = 板载 WiFi 模组（dts：`non-removable`） |
| 驱动匹配 | `atbm_sdio_ids[]` 原始只有 `SDIO_DEVICE(SDIO_ANY_ID, SDIO_ANY_ID)`，即**匹配系统中所有 SDIO 功能** |
| 驱动实例约束 | 全局平台驱动 `atbm_power` 唯一，驱动只支持单实例 |
| 内核 | linux-4.9.y（`out/xm7206v11a/linux-4.9.y`）；Makefile 已预留 5.10 分支 |
| 交叉编译 | `arm-gcc12.2.0-linux-uclibceabi-` |

拓扑层面有两个先天隐患，后续 80% 的问题都源于此：

1. `SDIO_ANY_ID` 让 WiFi 驱动会去 probe SD 卡槽里的卡；
2. WiFi 只支持单实例，第二次 probe 必然在 `atbm_pm_init()` 里拿到 `-EEXIST`。

---

## 2. 问题现象总览

| 编号 | 现象 | 严重级别 | 根因分类 |
| --- | --- | --- | --- |
| P1 | SD 卡槽插入 SD 卡后内核 panic 重启 | 致命 | probe 抢绑 + 错误路径操作未初始化资源 |
| P2 | WiFi 芯片复位/掉电恢复后 insmod 无法建链，扫卡不生效 | 高 | SDHC 控制器停在异常态，普通 rescan 无法恢复 |
| P3 | rmmod 卡死；异常时 insmod 卡死在内核态不返回 | 高 | 卸载/加载路径缺少退出标志、无限重试 |
| P4 | 卸载/休眠过程中偶发 use-after-free panic | 高 | 定时器/工作队列未同步销毁 |
| P5 | 加载耗时偏长、dmesg 被 Miss/重试日志刷屏 | 低 | 固定延时偏大 + 日志等级不当 |

---

## 3. 问题一：SD 卡槽插入导致内核崩溃（P1）

### 3.1 现象

- 板子插 SD 卡后，`insmod` WiFi 驱动或系统启动过程中直接 panic。
- dmesg 可见两次 `Probe called`；第二次进入 `atbm_pm_init()` 返回 `-EEXIST`，随后在错误路径崩溃。
- 另一种表现：WiFi 已正常工作时插卡，打印 `mmc1 has been attached` 之类信息，卡不被识别或 WiFi 异常。

### 3.2 定位过程

1. 打开 probe 入口打印 `atbm_dbg(ATBM_APOLLO_DBG_INIT, "Probe called")`，确认**插卡会触发 WiFi 驱动的 probe**——因为 `SDIO_ANY_ID` 匹配了卡槽里的卡。
2. 跟踪 probe 失败路径：第二次 probe 在 `atbm_pm_init()` 处失败，走 `err1` 清理。
3. 对照清理函数发现两个越界操作：
   - `atbm_sdio_thread_deinit()` 中 `struct sbus_priv *self = thread->self` 此时为 `NULL`（`atbm_sdio_xmit_init()/rev_init()` 还没跑），随后 `spin_lock_bh(&self->bh_lock)` 解引用 `NULL + offset` → panic。
   - `main.c` 的 `err1` 会调用 `atbm_pm_deinit()`，把**正在正常工作的那个实例**的全局平台驱动注销掉，造成二次故障。
4. 结论：不是"SD 卡驱动有问题"，而是 WiFi 驱动的匹配范围 + 错误路径清理共三处缺陷叠加。

### 3.3 修复（已提交 `32a79ef28`）

| 位置 | 修复 |
| --- | --- |
| `apollo_sdio.c` `atbm_sdio_probe()` | 入口判 `mmc_card_is_removable(func->card->host)`，可移除 host 直接 `return -ENODEV`，从源头拒绝绑定 SD 卡槽 |
| `apollo_sdio.c` `atbm_sdio_thread_deinit()` | 入口判 `thread->self == NULL` 提前返回，杜绝空指针解引用 |
| `main.c` `atbm_core_probe()` | `atbm_pm_init()` 失败不再 `goto err1`，改为 `*pself = NULL; hw_priv->init_done = 0; atbm_free_common(hw_priv); return err;` |

### 3.4 验证要点

- 插卡状态下 `insmod` / 系统启动：不再 panic，dmesg 出现 `Probe called on removable sdio host, not the wifi module, skip`。
- 拔卡/插卡循环、WiFi 正常工作期间热插拔 SD 卡：WiFi 业务不中断。

---

## 4. 问题二：复位后无法重新建链（P2）

### 4.1 现象

- WiFi 模组复位（或异常掉电恢复）后重新 `insmod`，驱动 probe 成功但初始化流程走不通，读控制寄存器持续失败。
- 尝试用 lotus 提供的 `lotus_sdio_rescan`（或写 sysfs 触发 rescan）**不生效**，host 侧始终扫不到卡。

### 4.2 定位过程

1. 确认 `rmmod` + `insmod` 全流程日志，失败点在 `atbm_bh_read_ctrl_reg_unlock()` 反复读 `ATBM_HIFREG_CONTROL_REG_ID` 失败。
2. 排除固件问题（同一固件冷启动可正常工作），判断问题在 SDHC 控制器侧：芯片复位过程中控制器进入 ADMA 错误/中断丢失状态，host 认为卡仍在位（`host->card != NULL`），因此 rescan 不会重新枚举。
3. 关键验证：在 `insmod` 前对 `mci_host[1]` 执行一次 `mmc_hw_reset()`，链路恢复。说明必须做**控制器级复位**，`mmc_detect_change` 级别的重扫不够。
4. 进一步发现 `atbm_detect_card()` 里原有逻辑是"`host->card` 非空就跳过扫卡"，正是这个判断让异常残留的 `host->card` 挡住了重新枚举；同时该函数还漏了 `class_dev_iter_exit()`，存在迭代器泄漏。

### 4.3 修复

| 位置 | 修复 |
| --- | --- |
| `apollo_sdio.c` `atbm_sdio_init()` | 进入初始化时若 `mci_host[1]` 存在：`__mmc_claim_host()` → `mmc_hw_reset()` → `msleep(100)` → `mmc_release_host()`。加锁与 `mmc_rescan` 互斥；100 ms 是等 6463 上电稳定后建链的必要延时 |
| `apollo_sdio.c` `atbm_detect_card()` | 删除 `host->card == NULL` 分支判断，改为无条件 `mmc_detect_change(host, 10)`；补 `class_dev_iter_exit(&iter)` |
| `apollo_sdio.c` 新增 `/proc/sdio_rescan` | 用户态 `echo <slot> > /proc/sdio_rescan` 即对 `mci_host[slot]` 做 `mmc_hw_reset()` + 100 ms 稳定，提供现场强制恢复手段 |
| `atbm_platform.c` `platform_data` | `mmc_id` 由 `"mmc2"` 改为 `"mmc1"`，与板上实际接线（mmc1 = WiFi）及 `mci_host[1]` 对齐 |
| `apollo_sdio.c` `atbm_sdio_on()` | `msleep(200)` → `msleep(100)`，缩短上电后扫卡等待 |

### 4.4 版本兼容处理（重点）

`mmc_claim_host` 在不同内核的可见性不同，因此驱动内自行 `extern` 声明：

| 内核 | `mmc_claim_host` | `__mmc_claim_host` 原型 |
| --- | --- | --- |
| ≤ 4.9 | `include/linux/mmc/core.h` 中 static inline 包装，可用 | `__mmc_claim_host(host, abort)`，2 参数，`EXPORT_SYMBOL` |
| ≥ 5.10 | 声明迁到 `drivers/mmc/core/core.h`（内核内部头文件，外部模块不可 include），不可用 | `__mmc_claim_host(host, ctx, abort)`，3 参数，仍导出 |

代码用 `#if (LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0))` 选择调用形式；`mmc_release_host()` 始终导出，直接 `extern`。

`/proc` 接口同样做了版本区分：4.9 用 `struct file_operations`（`.write`），5.10+ 用 `struct proc_ops`（`.proc_write`）。

### 4.5 验证要点

- 正常上电 insmod：一次成功建链，`/proc/sdio_rescan` 存在。
- 模拟异常（仅 `rmmod` 不做主机复位后重新 `insmod`）：能通过 `atbm_sdio_init()` 内的 hw_reset 自动恢复。
- 极端异常：`echo 1 > /proc/sdio_rescan` 后可恢复，无需重启。

---

## 5. 问题三：rmmod / insmod 卡死（P3）

### 5.1 现象

- `rmmod` 长时间不返回，dmesg 持续出现 `[BH] Failed to read control register`、`Miss` 等打印。
- 异常场景下 `insmod` 卡在内核态不返回，`reload fw` 之后进入无限重试。

### 5.2 定位过程

1. `rmmod` 挂起：`atbm_bh_read_ctrl_reg_unlock()` / `atbm_reg_read_unlock()` 在读失败后 `mdelay(retry)` 累计重试到 `MAX_RETRY`（10 次），卸载流程被拖住；同时 `close_driver` 标志在 `atbm_unregister_common()` 中段才置位，前半段线程仍在访问即将释放的 `sbus_priv`/SDIO func。
2. `insmod` 挂起：`atbm_sdio_probe()` 的 `__wait_start_up` 失败分支在 `sbus_reset_chip` 存在时 `goto reload_fw` 无限重试下载固件；但 SDIO 的 `sbus_reset_chip` 是**空实现**，芯片从未真正复位，重试永远失败。
3. 线程退出时序：rx/tx 线程在 `atbm_bh_is_term()` 成立后自行 `break` 退出，可能与 `kthread_stop()` / `atbm_sdio_thread_deinit()` 的收尾产生时序冲突。

### 5.3 修复

| 位置 | 修复 | 目的 |
| --- | --- | --- |
| `main.c` `atbm_unregister_common()` | `hw_priv->close_driver = 1` 提前到函数最前面（`rtnl_lock()` 之前），删除原位置 | 卸载一开始就让所有工作线程看到退出标志 |
| `apollo_sdio.c` `atbm_sdio_rx_pre_sched()` | 判 `core->close_driver` 直接 `-ENODEV` | 不再对即将失效的 func 发起 abort |
| `apollo_sdio.c` `atbm_sdio_memcpy_fromio/toio()` | 同上 | 避免卸载期 SDIO 访问失败刷屏与访问失效设备 |
| `apollo_sdio.c` `atbm_cmd52_abort()` | 同上 | 跳过无效 CMD52 abort |
| `bh_sdio.c` `atbm_bh_read_ctrl_reg_unlock()` | 入口判 `close_driver` 返回；重试循环内再判一次并 `break` | 卸载时不把 `MAX_RETRY` 跑满 |
| `hwio_sdio.c` `atbm_reg_read_unlock()` | 同上 | 同上 |
| `hwio_sdio.h` | `MAX_RETRY` 10 → 3 | 缩短异常/卸载路径总耗时 |
| `apollo_sdio.c` rx/tx 线程 | `atbm_bh_is_term()` 后不再 `break`，改为 `while (!kthread_should_stop()) msleep(100)` | 由 `kthread_stop()` 统一决定退出时机，避免与 deinit 收尾竞争 |
| `main.c` `__wait_start_up` 失败分支 | `goto reload_fw` → `goto err3` | `sbus_reset_chip` 空实现，无限重试无意义，直接报错退出让 insmod 可返回 |

### 5.4 验证要点

- 反复 `insmod`/`rmmod` 20 次以上：无挂起、无 panic，`rmmod` 在秒级返回。
- 人为制造读寄存器失败（拔天线/干扰/异常卡死）：`rmmod` 仍能退出。
- 异常状态下 `insmod` 失败可快速返回错误码，不再卡死。

---

## 6. 问题四：卸载/休眠时 use-after-free（长期稳定性问题）

### 6.1 现象

偶发在 `rmmod` 或 WiFi 进入低功耗休眠时 panic，栈指向 workqueue 回调（保活/扫描相关）。

### 6.2 定位与修复

`atbm_ioctl.c` `atbm_wsm_fw_sleep()` 原先只调用 `atbm_del_timer()`：

- `atbm_del_timer()` 非同步，若定时器回调已把 work 入队，work 可能在 workqueue 场景之后才执行；
- 原流程也未销毁 workqueue，work 残留到模块卸载后触发 UAF。

修复：

```c
atbm_del_timer_sync(&check_alive_info.timer);
cancel_work_sync(&check_alive_info.work);
destroy_workqueue(check_alive_info.workqueue);
check_alive_info.workqueue = NULL;
check_alive_info.is_start = 0;

if (timer_info.workqueue) {          /* 扫描定时器同样处理 */
    atbm_del_timer_sync(&timer_info.timer);
    cancel_work_sync(&timer_info.work);
    destroy_workqueue(timer_info.workqueue);
    timer_info.workqueue = NULL;
}
```

原则：`del_timer_sync` + `cancel_work_sync` 必须在 `destroy_workqueue` 之前，且销毁后指针置 `NULL` 防重复销毁。

---

## 7. 问题五：日志与加载耗时（体验问题）

| 位置 | 处理 | 原因 |
| --- | --- | --- |
| `apollo_sdio.c` `atbm_sdio_irq_period()` | `Miss` 打印由 `atbm_printk_err` 降为 `atbm_printk_debug` | 该 Miss 极频繁，高拓确认属正常现象无功能影响 |
| `atbm_ioctl.c` `atbm_wsm_fw_sleep()` | 注释掉 `new rmmod version` 打印 | 无信息量的固定打印 |
| `atbm_ioctl.c` `atbm_ioctl_open()` | 仅当 `time_cnt != 100` 时打印耗时 | 正常路径不再刷屏，异常才提示 |
| `apollo_sdio.c` `atbm_sdio_on()` | 200 ms → 100 ms | 实测 100 ms 足够上电稳定，缩短加载时间 |
| `main.c` crypto exp 段（149~197 行） | 仅缩进/空行重排 | 无功能改动，避免误读为逻辑变更 |

---

## 8. 工程化改动

| 文件 | 改动 | 原因 |
| --- | --- | --- |
| `atbm6463/Makefile` | 新增 `KVERSION ?= 5.10`；`PLATFORM_GK7206` 分支按 `KVERSION` 拆 4.9/其他；新增 `SDK_PATH`（由 `$(CURDIR)` 用 `sed` 截取到 `os` 目录） | 为 4.9/5.10 双内核编译预留；路径不再写死，跟随 SDK 位置 |
| `hal_apollo/Makefile` | 新增 `ccflags-y += -I$(SDK_PATH)/source/kernel/linux-4.9.y/lotus/drivers/mmc/host/` | 需要 include `sdhci-lotus.h` 才能拿到 `extern struct mmc_host *mci_host[MCI_SLOT_NUM]` 与 `MCI_SLOT_NUM`（3） |
| `hal_apollo/Makefile` 注释块 | 乱码注释重写为中文 | 纯注释，`CONFIG_*` 开关未变 |
| 新增 `atbm6463/.gitignore` | 忽略 `*.o/*.ko/*.mod*`、`.tmp_versions`、`modules.order`、`Module.symvers`、`driver_install` | 防止构建产物入库 |
| `hal_apollo/svn_version.h` | `DRIVER_VER 0x36b94c02e → 0x5c9e78ed3`，`DRIVER_VER_TIME 2026071009 → 2026112415` | 与高拓新版驱动基线对齐，便于追溯 |

---

## 9. 改动清单（按文件）

| 文件 | 性质 | 主要内容 |
| --- | --- | --- |
| `hal_apollo/apollo_sdio.c` | 功能核心 | probe 拒绝可移除 host；thread_deinit 空指针保护；init 阶段 hw_reset；`/proc/sdio_rescan`；detect_card 无条件 rescan；4 处 `close_driver` 短路；rx/tx 线程等待 `kthread_stop`；`mmc_claim_host` 版本兼容声明 |
| `hal_apollo/main.c` | 功能 | `close_driver` 提前置位；`reload_fw` → `err3`；PM 初始化失败路径重写；crypto exp 段仅重排 |
| `hal_apollo/atbm_ioctl.c` | 稳定性/降噪 | 定时器与 workqueue 同步销毁；两处打印收敛 |
| `hal_apollo/bh_sdio.c` | 稳定性 | 控制寄存器读的卸载短路与重试中断 |
| `hal_apollo/hwio_sdio.c` | 稳定性 | 寄存器读的卸载短路与重试中断 |
| `hal_apollo/hwio_sdio.h` | 调优 | `MAX_RETRY` 10 → 3 |
| `hal_apollo/atbm_platform.c` | 板级配置 | `mmc_id` `mmc2` → `mmc1`（另有缩进规范化） |
| `Makefile` / `hal_apollo/Makefile` | 构建 | `KVERSION`、`SDK_PATH`、lotus mmc host 头文件路径 |
| `hal_apollo/svn_version.h` | 版本 | 驱动版本与时间戳更新 |
| `.gitignore` | 工程 | 忽略编译产物 |

---

## 10. 结论

1. **SD 卡与 WiFi 冲突的本质是匹配范围问题**：`SDIO_ANY_ID` + 单实例全局驱动 → 必须在 probe 层按 host 可移除性过滤，而不是依赖后半段错误处理。错误路径清理也需要按"已初始化到哪一步"分级，不能在 PM 初始化失败时跑全量清理。
2. **SDIO 控制器异常不能靠 rescan 恢复**：芯片复位会留下 `ADMA 错误 / 中断丢失 / host->card 残留`，必须 `mmc_hw_reset`。把复位放进 `atbm_sdio_init()` 实现自愈，同时用 `/proc/sdio_rescan` 保留人工兜底。
3. **卸载可靠性依赖"标志尽早置位 + 重试可中断 + 线程由 kthread_stop 收尾"** 三件套，缺一就会表现为 rmmod 卡死或偶发 panic。
4. **无限重试在嵌入式驱动里等同于死锁**：`sbus_reset_chip` 这种空实现下的 `reload_fw` 只会把 insmod 变成不可中断的长时间阻塞，必须显式失败返回。
5. **异步资源（timer/work/workqueue）必须同步销毁**，且顺序为 `del_timer_sync` → `cancel_work_sync` → `destroy_workqueue` → 指针置 NULL。

---

## 11. 遗留风险与后续建议

| 风险 | 说明 | 建议 |
| --- | --- | --- |
| 硬编码板级拓扑 | `mci_host[1]`、`mmc_id = "mmc1"`、`/proc/sdio_rescan` 的 slot 语义均绑定当前板子 | 后续改为从 dts/`atbm_platform_data` 读取 slot 号 |
| rescan 竞态 | `/proc/sdio_rescan` 直接 `mmc_hw_reset(mci_host[slot])`，未 `mmc_claim_host`，与 `mmc_rescan` 并发不安全 | 与 `atbm_sdio_init()` 一致，补 claim/release |
| 5.10 未真正打通 | `KVERSION` 两分支当前都指向 `linux-4.9.y`；5.10 下 `mmc_hw_reset` 已变 inline 包装，直接 `extern` 声明可能链接失败 | 打通 5.10 编译时改为 extern `__mmc_hw_reset(host)` 并 `#if` 分支 |
| 路径推导脆弱 | `SDK_PATH` 用贪婪 `sed` 正则截取到最后一个 `/os`，路径含多个 `/os` 段时可能截错 | 改用 `realpath` + 固定层级或环境变量传入 |
| `close_driver` 语义重载 | 同一标志同时表示"卸载"和"跳过 SDIO 访问"，后续若新增低功耗路径需注意复用风险 | 必要时拆分为 `closing` / `suspended` 两个状态 |
| `MAX_RETRY` 降为 3 | 弱信号/高干扰场景下正常读失败容忍度下降 | 现场若出现偶发读失败导致初始化失败，需回调该值或改为按场景区分 |
