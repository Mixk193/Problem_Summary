# SDIO 卡插入卡槽导致内核 panic —— 分析与修复

- 平台：XM7206V11A / xmorca，Linux 4.9.37
- 模块：`atbm6463_wifi_sdio.ko`（atbm WiFi，SDIO 接口）
- 现象：mmc0（SD/SDIO 卡槽）插入 SDIO 卡后，内核 Oops → `Kernel panic - not syncing: Fatal exception in interrupt`
- 结论：**不是 mmc 总线误识别**，而是 WiFi 驱动用 `SDIO_ANY_ID/SDIO_ANY_ID` 通配匹配抢绑了卡槽里的 SDIO 卡，且 probe 失败路径存在 NULL 解引用

---

## 1. 现象与关键日志

```
[307.423941] mmc_rescan ---> scan again                     <- 厂商改的二次扫描，第一次识别失败
[308.169625] mmc0: queuing unknown CIS tuple 0x01 (3 bytes)
[308.253362] mmc0: new high speed SDIO card at address 0001  <- SDIO 枚举成功
[308.259581] [atbm_log]:Probe called                         <- atbm 驱动被调用
[308.274840] Error: Driver 'atbm_power' is already registered, aborting...
[308.281828] [atbm_log]:Cannot init PM. (-16).
[308.290648] Unable to handle kernel NULL pointer dereference at virtual address 00000078
[308.341612] PC is at _raw_spin_lock_bh+0x16/0x40
[308.346338] LR is at atbm_wakeme_after_rcu+0x20/0x68 [atbm6463_wifi_sdio]
[308.393022] r5 : 00000078   r0 : 00000078
```

调用栈（自下向上）：

```
mmc_rescan → mmc_attach_sdio → sdio_add_func → device_add → bus_probe_device
→ __device_attach → sdio_bus_probe
→ atbm_sdio_probe → atbm_core_probe → atbm_sdio_xmit_deinit → (inline atbm_sdio_thread_deinit)
→ _raw_spin_lock_bh  访问地址 0x78
```

---

## 2. 根因分析

### 2.1 mmc 层的识别是正确的

`mmc_rescan_try_freq()` 的枚举顺序是 SDIO → SD → MMC：

```
mmc_power_up → mmc_hw_reset_for_init → sdio_reset(CMD52) → mmc_go_idle(CMD0)
→ mmc_send_if_cond(CMD8) → mmc_attach_sdio(CMD5) → mmc_attach_sd → mmc_attach_mmc
```

日志中 CIS tuple 全部读出来了，并且打印了 `new high speed SDIO card`，说明 **CMD5 确实有响应、CIS 可读**，卡槽里插的确实是 SDIO 器件。如果插的是普通 SD 存储卡，CMD5 不会响应，会直接走到 `mmc_attach_sd()`，不会触发 SDIO 总线 probe。

`mmc_rescan ---> scan again` 是厂商在 `mmc_rescan()` 里额外加的第二轮扫描（首次扫描失败后 `power_off/sleep/power_up` 重扫），与本次崩溃没有因果关系，只能说明插卡瞬间接触有抖动。

### 2.2 第一层原因：atbm 驱动 id_table 通配所有 SDIO 设备

`source/drivers/wifi_drivers/atbm6463/hal_apollo/apollo_sdio.c:142`

```c
static const struct sdio_device_id atbm_sdio_ids[] = {
	{ SDIO_DEVICE(SDIO_ANY_ID, SDIO_ANY_ID) },
	{ /* end: all zeroes */			},
};
```

`SDIO_ANY_ID/SDIO_ANY_ID` 意味着系统里**任何一个** SDIO function 都会命中 `atbm_sdio_probe()`，包括插在可热插拔卡槽（mmc0）上的卡。

本板两个 SDIO host：

| 内核编号 | dts 节点 | 用途 | 关键属性 |
|---|---|---|---|
| mmc0 | `sdhci@0x10040000` | SD/SDIO 卡槽 | `cd-gpios = <&gpio_chip3 4 GPIO_ACTIVE_LOW>`，可热插拔 |
| mmc1 | `sdhci@0x10020000` | 板载 WiFi 模组 | `non-removable`，`cap-sdio-irq` |

### 2.3 第二层原因：驱动只支持单实例，第二次 probe 必然失败

`atbm_core_probe()` → `atbm_pm_init()` → `atbm_pm_init_common()`（`hal_apollo/pm.c:61`）：

```c
ret = platform_driver_register(&atbm_power_driver);
if (ret)
	return ret;                 /* 第二次 probe 时返回 -EEXIST(-16) */
pm->pm_dev = platform_device_alloc("atbm_power", 0);
```

`atbm_power` 是**全局唯一的 platform driver**，mmc1 上正常的 WiFi 实例已经注册过它。卡槽上的第二个 SDIO 设备再进来时，`platform_driver_register()` 返回 `-EEXIST`，打印 `Driver 'atbm_power' is already registered`，`atbm_pm_init()` 返回 `-16`。

### 2.4 第三层原因（直接 panic 点）：错误清理路径与初始化不对称

`hal_apollo/main.c` 原始代码：

```c
	err = atbm_pm_init(&hw_priv->pm_state, hw_priv);
	if (err) {
		atbm_dbg(ATBM_APOLLO_DBG_ERROR, "Cannot init PM. (%d).\n", err);
		goto err1;              /* <-- 问题在这里 */
	}
```

`err1` 标签会执行完整的反初始化：

```c
err1:
	if (hw_priv->sbus_ops->sbus_xmit_func_deinit)
		hw_priv->sbus_ops->sbus_xmit_func_deinit(hw_priv->sbus_priv);
	if (hw_priv->sbus_ops->sbus_rev_func_deinit)
		hw_priv->sbus_ops->sbus_rev_func_deinit(hw_priv->sbus_priv);
	wsm_buf_deinit(&hw_priv->wsm_cmd_buf);
#ifdef CONFIG_PM
	atbm_pm_deinit(&hw_priv->pm_state);      /* 会 unregister 别人的 atbm_power */
#endif
	atbm_free_common(hw_priv);
```

但此时 `sbus_xmit_func_init()` / `sbus_rev_func_init()` **还没有执行**（它们在 `atbm_pm_init()` 之后），于是：

`hal_apollo/apollo_sdio.c`（`atbm_sdio_thread_deinit`）：

```c
	struct sbus_priv *self = thread->self;   /* 仍是 NULL，只有 xmit_init/rev_init 才赋值 */
	...
	spin_lock_bh(&self->bh_lock);            /* NULL + offsetof(bh_lock)=0x78 */
```

`sbus_priv` 是 `atbm_kzalloc()` 出来的，`tx_thread.self` / `rx_thread.self` 都是 0；`bh_lock` 在结构体中的偏移正好是 `0x78`，与 Oops 的 `r0/r5 = 0x78`、`virtual address 00000078` 完全吻合。

> 注：栈回溯里显示的 `atbm_wakeme_after_rcu+0x20` 只是编译器把 `atbm_sdio_thread_deinit` 内联后归到了相邻的静态函数符号上，真实出错语句就是 `atbm_sdio_thread_deinit()` 里的 `spin_lock_bh(&self->bh_lock)`，下一帧 `atbm_sdio_xmit_deinit+0x1a` 可以印证。

### 2.5 附带影响（即使不崩也会出问题）

`err1` 里的 `atbm_pm_deinit()` 会执行 `platform_driver_unregister(&atbm_power_driver)`，把 mmc1 上正在工作的那份 WiFi 的 PM 驱动一起注销掉。也就是说这个错误路径不仅会崩，还会破坏已经正常的 WiFi。

---

## 3. 修复内容

修改文件（均在 `source/drivers/wifi_drivers/atbm6463/`，共 3 处，46 行）：

### 3.1 只在板载（non-removable）WiFi host 上 probe

`hal_apollo/apollo_sdio.c`，`atbm_sdio_probe()` 开头：

```c
	atbm_dbg(ATBM_APOLLO_DBG_INIT, "Probe called\n");

	/*
	 * atbm_sdio_ids[] uses SDIO_DEVICE(SDIO_ANY_ID, SDIO_ANY_ID), so this
	 * probe is invoked for *every* SDIO function in the system, including
	 * cards inserted into the removable SD/SDIO slot.
	 * ...
	 */
	#ifdef LINUX_OS
	if (mmc_card_is_removable(func->card->host)) {
		atbm_printk_err("Probe called on removable sdio host, not the wifi module, skip\n");
		return -ENODEV;
	}
	#endif
```

判据说明：

- 卡槽（mmc0）dts 中没有 `non-removable`（有 `cd-gpios`）→ `mmc_card_is_removable()` 为真 → 直接 `-ENODEV`；
- 板载 WiFi（mmc1）dts 中有 `non-removable` → 正常 probe。

这样卡槽插任何 SDIO 卡都不会再被 WiFi 驱动抢绑，其它 SDIO 驱动（如 `strnio`）也能正常匹配。

### 3.2 未初始化的传输线程不再加锁

`hal_apollo/apollo_sdio.c`，`atbm_sdio_thread_deinit()`：

```c
	/*
	 * thread->self is assigned by atbm_sdio_xmit_init()/atbm_sdio_rev_init().
	 * When probe fails before those init functions run (e.g. atbm_pm_init()
	 * returns -EEXIST), the deinit is still invoked from the error path in
	 * atbm_core_probe(). In that case thread->self is still NULL ...
	 */
	if (NULL == self)
		return 0;
```

`atbm_sdio_rev_deinit()` 复用同一函数，一并覆盖。

### 3.3 PM 初始化失败时走独立清理，不再执行 err1

`hal_apollo/main.c`，`atbm_core_probe()`：

```c
	err = atbm_pm_init(&hw_priv->pm_state, hw_priv);
	if (err) {
		atbm_dbg(ATBM_APOLLO_DBG_ERROR, "Cannot init PM. (%d).\n", err);
		/*
		 * atbm_pm_init() failed ... Nothing else has been initialized at
		 * this point, so do NOT run the err1 cleanup ...
		 */
		*pself = NULL;
		hw_priv->init_done = 0;
		atbm_free_common(hw_priv);
		return err;
	}
```

效果：既不碰未初始化的线程（避免 NULL deref），也不会误 `unregister` 别人的 `atbm_power`。

改动统计：

```
source/drivers/wifi_drivers/atbm6463/hal_apollo/apollo_sdio.c | 32 ++++++++++++++++++++++
source/drivers/wifi_drivers/atbm6463/hal_apollo/main.c        | 15 +++++++++-
2 files changed, 46 insertions(+), 1 deletion(-)
```

---

## 4. 交叉编译

### 4.1 前提

内核必须先编好，`out/xm7206v11a/linux-4.9.y/` 下要有 `.config`、`Module.symvers`、`include/generated/autoconf.h`。

```sh
cd /home/wuandong/work/goke_repository/2c_aov/os
./build.sh kernel
```

### 4.2 编译命令

驱动自带本平台分支（`Makefile` 中 `platform=PLATFORM_GK7206`，`KERDIR` 指向本项目 out 目录）：

```sh
export PATH=/opt/toolchains/gk/gk7206/arm-gcc12.2.0-linux-uclibceabi/bin:$PATH
cd source/drivers/wifi_drivers/atbm6463

# 分两步执行（原因见 4.3）
make install platform=PLATFORM_GK7206
make strip   platform=PLATFORM_GK7206
```

产物：`source/drivers/wifi_drivers/atbm6463/driver_install/atbm6463_wifi_sdio.ko`

编译结果校验：

```
$ file driver_install/atbm6463_wifi_sdio.ko
ELF 32-bit LSB relocatable, ARM, EABI5 version 1 (SYSV) ...

$ readelf -p .modinfo driver_install/atbm6463_wifi_sdio.ko | grep vermagic
vermagic=4.9.37 SMP preempt mod_unload ARMv7 thumb2 p2v8

$ strings driver_install/atbm6463_wifi_sdio.ko | grep -c "Probe called on removable sdio host"
1        # 确认修复代码已编进去

$ md5sum driver_install/atbm6463_wifi_sdio.ko
ced2c82bccf7de0be6682ee3b98af04f        # strip 前 193208 字节 / strip 后 184512 字节
```

### 4.3 两个编译坑（复现时注意）

1. **不要直接 `make platform=PLATFORM_GK7206 -j8`**
   默认目标会并行跑 `install`（编模块）和 `strip`（裁剪 ko），而 `strip` 依赖 `driver_install/atbm6463_wifi_sdio.ko` 已存在，并发时 strip 先跑 → 报错：

   ```
   strip: '.../driver_install/atbm6463_wifi_sdio.ko': No such file
   make[1]: *** [Makefile.build.customer:130: strip] Error 1
   ```

   必须按 4.2 分两步执行。

2. **如果 `rm -rf` 报 `SAFE_DELETE_BULK_GUARD_ERROR ... EACCES`**
   这是编辑器/终端环境的 safe-delete 钩子把回收站目录写到了别的账号下（`/tmp/codebuddy-safe-delete-bulk` 属主不是你），与工程无关。临时指定一个自己可写的目录即可：

   ```sh
   export CODEBUDDY_SAFE_DELETE_BULK_STATE_DIR=/tmp/codebuddy-sd-$USER
   ```

### 4.4 部署（替换 rootfs 中的预编译 ko）

设备上跑的 **不是** SDK 构建出来的 ko，而是 rootfs 里预编译的版本，由 `/usr/sbin/insmod_wifi` 在启动时 `insmod`：

```sh
# 查看当前配置用的是哪个 rootfs
grep XMEDIA_INITRAMFS_SOURCE cfg.mk
```

各 rootfs 中的 ko 位置：

```
source/rootfs/meari_rootfs_smb_panocore/lib/modules/atbm6463_wifi_sdio.ko        （当前 cfg.mk 指向）
source/rootfs/meari_rootfs_smb_wifi/lib/modules/atbm6463_wifi_sdio.ko
source/rootfs/meari_rootfs_v10_kernel4x_smb_wifi/lib/modules/atbm6463_wifi_sdio.ko
```

替换命令（按实际使用的 rootfs 选择）：

```sh
cp source/drivers/wifi_drivers/atbm6463/driver_install/atbm6463_wifi_sdio.ko \
   source/rootfs/meari_rootfs_smb_panocore/lib/modules/
```

> 注意：`source/drivers/wifi_drivers/atbm6463` 不参与 `build.sh` 的构建流程，改了源码必须重新编 ko 并替换 rootfs，否则改动不会生效。

`insmod_wifi` 会根据 `ppsconfig -W` 的返回值选择 `blwnet.ko` 或 `atbm6463_wifi_sdio.ko`，默认 ATBM6463。

---

## 5. 验证方法

### 5.1 设备侧验证修复效果

```sh
# 1) 正常开机（wifi 模组在 mmc1 上，应正常 probe）
dmesg | grep -Ei "atbm|mmc1"
lsmod | grep atbm
ip link | grep wlan

# 2) 往 mmc0 卡槽插 SDIO 卡
#    预期：不再 panic；dmesg 出现
#      mmc0: new high speed SDIO card at address 0001
#      Probe called on removable sdio host, not the wifi module, skip
#    且 wifi 仍工作正常

# 3) 拔插多次，确认稳定
```

### 5.2 不改驱动也能验证根因

```sh
# 临时不加载 WiFi 驱动，再插卡：若不再崩，说明根因判定成立
rmmod atbm6463_wifi_sdio
# 插卡

# 或对已经抢绑成功的 function 解绑
ls /sys/bus/sdio/devices/                       # 卡槽设备名形如 mmc0:0001
echo mmc0:0001 > /sys/bus/sdio/drivers/atbm_wlan/unbind
```

---

## 6. 后续加固建议

1. **收紧 id_table（最根本）**：把 `SDIO_DEVICE(SDIO_ANY_ID, SDIO_ANY_ID)` 换成模组真实的 VID/PID。设备上读取：

   ```sh
   cat /sys/bus/sdio/devices/mmc1:0001/vendor
   cat /sys/bus/sdio/devices/mmc1:0001/device
   ```

   在任何一个多 SDIO 口的板子上，`ANY/ANY` 都是隐患。

2. **加单实例保护**：在 `atbm_sdio_probe()` 最前面判 `if (atomic_read(&g_wtd.wtd_probe) == 1) return -ENODEV;`，避免第二次进入 `atbm_core_probe()`。

3. **`atbm_pm_init_common()` 增加宿主校验**：`platform_driver_register()` 返回 `-EEXIST` 时应视为「已有实例在跑，本次直接退出」，不要继续 `platform_device_alloc`。

4. **mmc 侧可选**：若某产品形态下卡槽不需要 SDIO，可在 `xmorca.dtsi` 对应节点加 `no-sdio;`（`MMC_CAP2_NO_SDIO`），`mmc_attach_sdio()` 会直接跳过。但这会同时失去卡槽的 SDIO 能力，与「卡槽插 SDIO 卡」的需求冲突，本次未采用。

5. **`mmc_rescan()` 的厂商重试逻辑**用 `strcmp("mmc1", mmc_hostname(host))` 硬编码了 host 名，枚举顺序变化时会打错对象，建议换成属性判据（如 `host->caps & MMC_CAP_NONREMOVABLE`）。

---

## 7. 易混淆点：与「mmc0 CMD13 超时」是两件事

同一块板子上另有一条常见日志：

```
mmc0: Timeout waiting for hardware cmd interrupt.
sdhci: REGISTER DUMP (mmc0) ... Cmd: 0x00000d1a  Argument: 0xaaaa0000
```

那是**拔卡后**的探测流程：`mmc_rescan → bus_ops->detect → _mmc_detect_card_removed → bus_ops->alive → mmc_sd_alive → mmc_send_status(CMD13)`。`_mmc_detect_card_removed()` 是先发 CMD13 探活、后看 `get_cd()`，而 sdhci 对无数据命令的超时是硬编码 10 秒，所以拔卡瞬间必然出现一次 CMD13 超时 + 寄存器 dump（`Cmd=0x0d1a` 即 CMD13，`Argument=0xaaaa0000` 即 `RCA<<16`，RCA=0xAAAA）。

它只是刷屏，不会 panic；本次的 panic 完全是 atbm 驱动绑定卡槽 SDIO 卡导致，两者不要混为一谈。若要消掉前者，可在 `_mmc_detect_card_removed()` 里优先用 `host->ops->get_cd()` 判无卡，避免往空总线发 CMD13。

---

## 8. 变更清单

| 文件 | 改动 |
|---|---|
| `source/drivers/wifi_drivers/atbm6463/hal_apollo/apollo_sdio.c` | +32 行：probe 增加 removable host 过滤；`atbm_sdio_thread_deinit()` 增加 `self == NULL` 保护 |
| `source/drivers/wifi_drivers/atbm6463/hal_apollo/main.c` | +14/-1 行：`atbm_pm_init()` 失败改走独立清理，不再执行 `err1` |
| `source/drivers/wifi_drivers/atbm6463/driver_install/atbm6463_wifi_sdio.ko` | 重新交叉编译产物（ARM 32-bit，vermagic 4.9.37 SMP preempt，184512 字节，md5 `ced2c82bccf7de0be6682ee3b98af04f`） |
