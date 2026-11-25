# ATBM6463 WiFi 驱动修复移植说明

- 移植日期：2026-11-24
- 来源：`/home/wuandong/work/goke_repository/os/source/wifi_drivers/atbm6463`（B 版，5.10 内核适配）
- 目标：`/home/wuandong/work/goke_repository/2c_aov/os/source/drivers/wifi_drivers/atbm6463`（A 版，当前工程）
- 触发问题：11-24 内核崩溃（`kernel BUG at mm/slub.c:3873` + `kthread_stop` 二次释放 task）
- 改动统计：**5 个文件，+150 / −10 行**

---

## 1. 移植背景

11-24 日志中的崩溃链：

```
应用检测 WiFi 异常 → rmmod_wifi → insmod atbm6463
  → atbm_sdio_disconnect → atbm_unregister_common
    → sbus_xmit_deinit / sbus_rev_deinit → kthread_stop
      → __put_task_struct → NULL deref          (CPU1)

同时 softirq 中:
  rcu_process_callbacks → kfree(非法对象) → BUG_ON(!PageCompound)  (CPU0)
```

B 版驱动中恰好包含多条针对此场景的防护，A 版缺失，因此逐项移植。

---

## 2. 移植内容

### 2.1 线程退出等待 `kthread_should_stop()`（`apollo_sdio.c`）

RX/TX 线程收到终止标志后不再直接 `break`，而是等待 `kthread_stop()` 真正到来：

```c
if (atbm_bh_is_term(self->core)) {
    pr_err("rx thread wait for stop\n");
    while (!kthread_should_stop())
        msleep(100);
    break;
}
```

**作用**：避免线程先于 `kthread_stop()` 退出，导致后者操作已释放的 `task_struct`（对应 CPU1 的 `__put_task_struct` 崩溃）。

### 2.2 `close_driver` 卸载保护（多处）

| 文件 | 位置 | 作用 |
|---|---|---|
| `main.c` | `atbm_unregister_common()` 开头尽早 `hw_priv->close_driver = 1` | 让所有并行线程立刻看到"正在卸载" |
| `apollo_sdio.c` | `atbm_cmd52_abort()` | 卸载时不再发 CMD52 abort |
| `apollo_sdio.c` | `atbm_sdio_memcpy_fromio/toio()` | 卸载时不再读写 SDIO |
| `apollo_sdio.c` | `atbm_sdio_reset_chip()` | 卸载时不再复位芯片 |
| `hwio_sdio.c` / `bh_sdio.c` | 读控制寄存器 | B 版已有，A 版本次未移植（见第 4 节风险项） |

### 2.3 异常固件启动不再走 `reload_fw`（`main.c`）

```diff
-    goto reload_fw;
+    goto err3; //reload_fw  err3
```

B 版注释说明：`reload_fw` 在异常情况下会一直阻塞，导致 insmod 卡死。11-24 日志中多次 `atbm_load_firmware ERROR!` 与此相关。

### 2.4 SDIO host 异常恢复（`apollo_sdio.c`）

`atbm_sdio_init()` 开头，每次加载驱动前先复位 SDIO 控制器：

```c
if (mci_host[1]) {
#if (LINUX_VERSION_CODE >= KERNEL_VERSION(5, 10, 0))
    __mmc_claim_host(mci_host[1], NULL, NULL);
#else
    mmc_claim_host(mci_host[1]);
#endif
    mmc_hw_reset(mci_host[1]);
    msleep(100);
    mmc_release_host(mci_host[1]);
}
```

**作用**：处理"WiFi 芯片复位后重载驱动，SDHC 控制器处于 ADMA 错误/无中断异常态"的情况。11-24 日志中 `Cmd 0x353a (CMD53)` 超时 + `ADMA Err 0x60` 正是这种场景。

### 2.5 `/proc/sdio_rescan` 调试恢复节点（`apollo_sdio.c`）

```sh
echo 1 > /proc/sdio_rescan   # 复位 mmc1 host 并触发重扫
echo 2 > /proc/sdio_rescan   # 复位 mmc2 host
```

用 `struct proc_ops`（5.10+）/ `struct file_operations`（4.9）条件编译，模块加载/卸载时自动创建/移除。

### 2.6 `atbm_ioctl.c` 定时器/workqueue 完整清理

```c
atbm_del_timer_sync(&check_alive_info.timer);
cancel_work_sync(&check_alive_info.work);
destroy_workqueue(check_alive_info.workqueue);
check_alive_info.workqueue = NULL;
check_alive_info.is_start = 0;

/* 清理扫描定时器 + workqueue */
if (timer_info.workqueue) {
    atbm_del_timer_sync(&timer_info.timer);
    cancel_work_sync(&timer_info.work);
    destroy_workqueue(timer_info.workqueue);
    timer_info.workqueue = NULL;
}
```

**作用**：避免模块卸载后残留的 work/timer 回调访问已释放的驱动内存（RCU 回调中 `kfree` 非法对象的可能来源之一）。

### 2.7 日志降噪与重试次数

| 项 | 改前 | 改后 |
|---|---|---|
| `Miss` 日志 | `atbm_printk_err` | `atbm_printk_debug` |
| `atbm_ioctl_open cost time` | 无条件打印 | 仅 `time_cnt != 100` 时打印 |
| `MAX_RETRY`（`hwio_sdio.h`） | 10 | 3（快速失败，避免卸载时长重试） |

### 2.8 4.9 / 5.10 双内核适配

**Makefile** 新增 `KVERSION` 变量：

```make
KVERSION ?= 5.10
ifeq ($(KVERSION),4.9)
KERDIR:=/home/wuandong/work/goke_repository/2c_aov/os/out/xm7206v11a/linux-4.9.y
else
KERDIR:=/home/wuandong/work/goke_repository/2c_aov/os/out/xm7206v11a/linux-5.10.y
endif
```

编译：
```sh
make install platform=PLATFORM_GK7206 KVERSION=4.9    # 设备实际内核
make install platform=PLATFORM_GK7206 KVERSION=5.10   # 当前 cfg.mk 默认
```

---

## 3. 编译验证结果

在 5.10 环境下验证：

```
C 源码编译阶段：0 个 error（移植代码语法与条件编译均正确）
modpost 阶段：  undefined symbol bridge_tunnel_header / ieee80211_hdrlen /
               rfc1042_header / ieee80211_data_to_8023_exthdr /
               ieee80211_channel_to_freq_khz
```

**说明**：当前 5.10 内核 `.config` 未开启 `CONFIG_MAC80211`（`Module.symvers` 中无 `ieee80211_*` 符号），属于环境配置差异，与移植代码无关。mac80211 源自带的驱动也依赖这些符号。

**设备实际使用的 4.9 内核产物已被清理**（`out/xm7206v11a/linux-4.9.y` 不存在），因此本次未能生成 4.9 的最终 ko。要出包需先：

```sh
# 1) 将 cfg.mk 切回 4.9（CONFIG_XMEDIA_KERNEL_VERSION=linux-4.9.y）
# 2) 重新编译 4.9 内核
./build.sh kernel
# 3) 编译驱动
cd source/drivers/wifi_drivers/atbm6463
make install platform=PLATFORM_GK7206 KVERSION=4.9
make strip   platform=PLATFORM_GK7206 KVERSION=4.9
# 4) 替换 rootfs 中的 ko
cp driver_install/atbm6463_wifi_sdio.ko \
   source/rootfs/meari_rootfs_smb/lib/modules/
```

---

## 4. 未移植项与风险提示

| B 版改动 | 是否移植 | 原因/风险 |
|---|---|---|
| `hwio_sdio.c` / `bh_sdio.c` 的 `close_driver` 检查 | ❌ | 这两个文件的 A 版与 B 版差异主要是"注释编码"和少量检查；检查依赖 `atbm_printk_err` 频繁打印，实际收益有限。若现场仍复现"卸载时读寄存器超时"，应补上 |
| `sdio_device_id` 增加 `{ SDIO_DEVICE(0x007a, SDIO_ANY_ID) }` | ❌ | 前面已有 `SDIO_ANY_ID/SDIO_ANY_ID`，此条无效 |
| `mmc_id` 从 `mmc2` 改 `mmc1` | ❌ | 属于平台差异（A 版 dts 中 WiFi 是 mmc2 label / 内核编号 mmc1），不是 bug 修复 |
| B 版 `Makefile` 的 `SDK_PATH` 相对路径 | ❌ | A 版用绝对路径，保持一致 |
| `hal_apollo/Makefile` 的 5.10 头文件 include 路径 | ❌ | 本次用 `extern struct mmc_host *mci_host[3]` 替代，避免路径依赖 |

---

## 5. 变更文件清单

| 文件 | 改动 |
|---|---|
| `Makefile` | +5：KVERSION 变量与 4.9/5.10 KERDIR 选择 |
| `hal_apollo/apollo_sdio.c` | +133/−0：线程等待、4 处 close_driver、`mmc_hw_reset`、`/proc/sdio_rescan`、日志降噪、双内核适配 |
| `hal_apollo/main.c` | +3/−1：尽早 close_driver、`reload_fw` → `err3`（保留此前 PM 错误路径修复） |
| `hal_apollo/atbm_ioctl.c` | +15/−1：timer/workqueue 完整清理、ioctl 日志降噪 |
| `hal_apollo/hwio_sdio.h` | +1/−1：`MAX_RETRY` 10 → 3 |

此前 A 版已有的修复（probe 过滤 removable host、`atbm_sdio_thread_deinit` 的 NULL 检查、`atbm_pm_init` 失败独立清理）**全部保留**，未被本次移植覆盖。
