# U-Boot SDIO2ETH 与网络升级功能说明

本文档整理以下两个提交的实现内容：

| 提交 | 作者 | 日期 | 说明 |
| --- | --- | --- | --- |
| `64dd9ae56db5eac54e18fa0eb5f848b12858571d` | wuandong | 2026-11-06 | [ADD] U-Boot 下支持 sdio2eth，配置开关 `CONFIG_MEARI_SDIO_ETH` |
| `6cf472732d75450810b124df007dfc302d974961` | mengzhenyu | 2026-11-19 | [CHGLOG] up 升级命令适配网络升级，文件系统新增 tftp |

两者是配套关系：前者打通 U-Boot 中「SDIO → ESP32 → 以太网」的链路，后者让 `up*` 系列升级命令能够通过 TFTP 走网络升级。

---

## 一、SDIO2ETH（提交 64dd9ae）

### 1. 总体思路

板上的 ESP32 通过 SDIO 作为 slave 挂到 SoC 的第二个 SD 控制器（SDIO0）。U-Boot 在 MMC 之上实现一套最小 SDIO 客户端协议栈，再在 SDIO function 1 上跑 ESP32 的 vendor「devlink」协议，把以太网帧转发到 ESP32 侧的真实 PHY（LAN8720），从而在 U-Boot 阶段获得一个可用网口，用于 TFTP 下载升级。

```
U-Boot net 协议栈 (ping / tftpboot)
        │
drivers/net/esp32_sdio.c      ← devlink 帧封装，MAC 取自 slave BOOTINFO
        │
drivers/mmc/sdio.c            ← SDIO 客户端栈：CMD52/CMD53、CCCR/FBR、功能使能
        │
drivers/mmc/sdhci.c           ← SDHCI 主机侧扩展：PIO 模式、SDIO 准备、寄存器 dump
        │
SDIO0 控制器  →  ESP32 (esp32_sdio2eth 固件)  →  LAN8720 PHY
```

### 2. 新增/修改文件

| 文件 | 变更 | 内容 |
| --- | --- | --- |
| `drivers/mmc/sdio.c` | 新增 578 行 | SDIO 客户端协议栈：CMD5/CMD3/CMD7 卡识别、CMD52/CMD53 寄存器与缓冲区访问、CCCR/FBR 处理、功能使能与 block size 配置 |
| `include/sdio.h` | 新增 133 行 | `struct sdio_func` 等对外接口定义 |
| `drivers/mmc/sdhci.c` | +148 行 | 新增 `mmc_host_set_pio_mode()` / `mmc_host_get_pio_mode()` / `mmc_host_prepare_sdio()` / `mmc_host_power_cycle()` / `mmc_host_dump_regs()` |
| `include/sdhci.h` | +42 行 | 上述接口声明 |
| `drivers/net/esp32_sdio.c` | 新增 855 行 | ESP32 SDIO slave 以太网驱动，`esp32_sdio_initialize()`；12 字节 devlink 帧头（magic/type/length/cookie）+ 以太网帧；读写 slave 地址空间 0x1f800 处结尾的反向环形缓冲；由 `TOKEN_RDATA` / `PKT_LEN` 寄存器做流控 |
| `cmd/sdio.c` | 新增 573 行 | 板级调试命令 `sdio` |
| `drivers/mmc/mmc.c` | +9/-3 | 将 `mmc_host_power_cycle()` 改名 `mmc_ops_host_power_cycle()`，避免与 SDIO 栈导出的同名全局符号冲突 |
| `include/netdev.h` | +3 行 | 导出 `esp32_sdio_initialize(bd_t *bis)` 声明 |
| `include/configs/xmorca.h` | +31/-9 | 新增默认网络参数；SDHCI 最大时钟 25MHz → 100MHz；删除注释掉的救砖 `CONFIG_EXTRA_ENV_SETTINGS` 说明 |
| `lotus/machine/xmorca/board.c` | +24/-2 | 记录 SDIO0 对应的 mmc 设备号；注册 ESP32 网卡；SDIO0 注册条件扩展 |
| `common/Kconfig` 等 5 个 Kconfig + 3 个 Makefile | 新增配置项 | 见下节 |

### 3. 编译开关

总开关只有一个：

```
CONFIG_MEARI_SDIO_ETH
```

它在 `common/Kconfig` 中 `select` 出所有依赖项，关掉即整体移除：

```
NET / NETDEVICES / CMD_NET / CMD_PING / CMD_TFTPBOOT
SDIO / CMD_SDIO / ESP32_SDIO_ETH
```

各自独立的子开关：

| 配置项 | 位置 | 作用 |
| --- | --- | --- |
| `SDIO` | `drivers/mmc/Kconfig` | SDIO 客户端（I/O 卡）支持，依赖 `MMC` |
| `CMD_SDIO` | `cmd/Kconfig` | `sdio` 调试命令 |
| `ESP32_SDIO_ETH` | `drivers/net/Kconfig` | ESP32 SDIO slave 以太网驱动 |
| `PANOCORE_4C` | `common/Kconfig` | 同提交附带：16M flash 四目板分区调整（kernel +512K、app -512K） |

另外 `net/Kconfig` 中 `NET` 的默认值改为：

```
default n if TARGET_XMORCA && !MEARI_SDIO_ETH
```

即 XMORCA 平台不开 SDIO 网络时默认不编译网络栈，节省 U-Boot 体积。

### 4. 板级适配

- `board_eth_init()`：新增 `esp32_sdio_initialize(bis)` 注册网卡。
- `board_mmc_init()`：SDIO0 端口原来只在 `CONFIG_AUTO_SD_UPDATE` 时注册（作为 SD 卡升级槽），现在条件改为 `CONFIG_AUTO_SD_UPDATE || CONFIG_ESP32_SDIO_ETH`，并在注册后把设备号写入全局 `esp32_sdio_mmc_dev`。该变量为 `-1` 表示端口未注册，网络驱动会直接放弃初始化。
- 注意：SDIO0 在两种用途间是复用的（SD 卡升级槽 / ESP32 链路），同一时刻只能选其一。

### 5. 默认网络参数（`include/configs/xmorca.h`）

```c
#define CONFIG_ESP32_SDIO_IPADDR     "10.7.1.200"
#define CONFIG_ESP32_SDIO_NETMASK    "255.255.255.0"
#define CONFIG_ESP32_SDIO_GATEWAYIP  "10.7.1.1"
#define CONFIG_ESP32_SDIO_SERVERIP   "10.240.107.104"
```

- 这些值由 `esp32_sdio_initialize()` 在**变量不存在时**写入环境变量；已经 `saveenv` 保存过的值优先级更高。
- MAC 地址不可配：PHY 归 ESP32 所有，总线上只有它一个站点，驱动始终采用 slave `BOOTINFO` 回报的 MAC，初始化时会覆盖 `ethaddr`。
- 部署时按现场网段修改，留空则保持 U-Boot 原有的未设置行为。

### 6. 调试命令 `sdio`

```
sdio probe [dev] [func] [blksz]   对指定 mmc 设备跑一次 SDIO 初始化（默认 dev=0 func=1 blksz=512）
sdio info                         打印当前卡/功能状态
sdio cccr                         导出 CCCR 寄存器
sdio rd <func> <addr> <len>       读功能地址空间并 hex dump
sdio wr <func> <addr> <val>       写一个字节
sdio esp                          读 ESP32 SDIO slave 状态寄存器
```

其中 `sdio esp` 读取的寄存器：`0x44` TOKEN_RDATA、`0x60` PKT_LEN、`0x58` INT_ST、`0xd4` INT_CLR，数据区结束地址 `0x1f800`。

---

## 二、网络升级（提交 6cf4727）

### 1. 命令语法统一

所有升级命令统一为：

```
<cmd> [net|sd] [filename] [serverip]
```

- 三个参数都可省略，顺序固定；`serverip` 只写入内存环境变量，供本次 TFTP 使用，不会持久化。
- 开启 `CONFIG_MEARI_SDIO_ETH` 时 `PPS_UP_MAXARGS = 4`；未开启时为 `1`，命令不接受参数，升级方式与改动前完全一致（仍按 `uartdown` 设置的 `downStyle` 下载，默认 SD 卡）。

命令帮助文本由 `PPS_UP_USAGE` 宏生成：

```
upa [net|sd] [filename] [serverip]
    - default file <APP_PART_FILE>, no arg means: tftp when serverip is
      reachable, otherwise read the sd card
```

适用命令：`upa`（app）、`upk`（kernel/sys）、`upe`（enc）、`upf`（整包升级）、`upb`（uboot）、`upc`（cfg）、`upm`（mcu）、`ups`（sysflg）。

### 2. 下载方式选择

新增三种模式：

| 模式 | 行为 |
| --- | --- |
| `UP_MODE_AUTO`（默认） | 先探测网络，可用则走 TFTP；下载失败则回落到 SD 卡 |
| `UP_MODE_NET` | 只走 TFTP，失败即返回 |
| `UP_MODE_SD` | 只读 SD 卡 |

关键函数：

- `net_is_ready()`：`serverip` 非空**且** `ping serverip` 成功才判定网络可用，避免无网络时 TFTP 反复重传导致长时间卡住。
- `net_down_file(file, addr)`：执行 `tftpboot <addr> <file>`，通过 `filesize` 环境变量取实际下载长度；`serverip` 未配置时直接报错返回。
- `pps_down_image(file, mode)`：按上述三态策略把镜像下载到 `DEFAULT_LOAD_ADDR`，返回字节数，`<= 0` 为失败。

> 注意：部分网络会屏蔽 ICMP，此时 `AUTO` 会误判为网络不可用，需要用 `upk net` 之类的命令强制走网络。

### 3. 代码结构重构

- 新增 `do_update_part(cmdtp, flag, argc, argv, part, def_file)`，作为 `upa/upk/upb/upc/upm/ups/upe/upf` 的公共实现；各命令本身只剩一行转发。
- `update_partition()` 拆分为 `update_partition_with(part, file, mode, check)`，下载环节改为调用 `pps_down_image()`。
- 删除各命令中重复的 `check_upgrade_file_correct()` 调用与样板代码；老函数保留但标记 `__maybe_unused`（仅 `#if 0` / `CONFIG_PETCUBE` 分支仍在调用）。旧 `update_partition()` 亦保留给这些老分支使用。
- `do_upgrade()`（`upf`）改为走 `pps_down_image()`，并打印实际下载字节数。
- 删除 `upmo` 命令及 `do_update_models()`：models 分区已取消，模型文件随 app 镜像一起升级。

### 4. rootfs 变更

两套 rootfs 同步更新：

| 路径 | 变更 |
| --- | --- |
| `source/rootfs/meari_rootfs_v10_kernel4x_smb/bin/busybox` | 升级（354764 → 358864 字节），新增 tftp applet |
| `source/rootfs/meari_rootfs_v10_kernel4x_smb/usr/bin/tftp` | 新增（busybox 副本） |
| `source/rootfs/meari_rootfs_v10_kernel4x_smb_wifi/bin/busybox` | 同上 |
| `source/rootfs/meari_rootfs_v10_kernel4x_smb_wifi/usr/bin/tftp` | 同上 |

---

## 三、典型使用流程

1. 打开 `CONFIG_MEARI_SDIO_ETH`，重新编译 U-Boot 并烧写。
2. 启动进入 U-Boot，确认链路：

   ```
   ping 10.240.107.104
   tftpboot 0x41000000 uImage          # 0x41000000 即 DEFAULT_LOAD_ADDR
   ```

   链路异常时先用 `sdio probe 1 1 512`、`sdio info`、`sdio cccr`、`sdio esp` 定位卡/功能是否正常。

3. 升级镜像（按需选择路径）：

   ```
   upk                      # 自动：网络可用走 tftp，否则读 SD 卡
   upk net                  # 强制 tftp
   upk sd                   # 强制读 SD 卡
   upk net uImage 10.240.107.104     # 指定文件名与服务器 IP
   upf net                  # 整包升级（upgrade.bin），tftp 下载后解包
   ```

4. 需要长期生效的网络参数请用 `setenv` + `saveenv` 保存（优先级高于编译期默认值）。

---

## 四、注意事项

- `CONFIG_MEARI_SDIO_ETH` 关闭时：无网络栈、无 `sdio` 命令、`up*` 命令行为与改动前完全一致，因此该改动对未启用板型是零影响。
- SDIO0 端口在「SD 卡升级」与「ESP32 网络」之间复用，不能同时使用。
- 网络升级依赖 ESP32 侧运行 `esp32_sdio2eth` 固件，否则 SDIO 枚举或 devlink 帧收发会失败。
- TFTP 下载失败回落到 SD 卡是安全的：此时 flash 尚未擦写。
