# U-Boot 升级机制说明（xmorca / panocore）

> 范围：`source/bootloader/`（`u-boot-2020.01` + `product/`）中与"镜像升级/烧录"相关的实现。
> 板型以 `meari_xmorca_quickstart_panocore` 为例：`CONFIG_QUICKSTART_DEVICE=y`、`CONFIG_SIMPLE_DEVICE=n`、SPI NOR 16M。
> 文中 `文件:行号` 均指本仓库当前代码。

---

## 0. 结论速览

U-Boot 侧一共有 **4 条升级通道**，互不依赖：

| # | 通道 | 入口 | 触发条件 | 典型用途 |
|---|------|------|----------|----------|
| 1 | 命令行单分区/整包升级 | `upa/upk/upf/upb/upc/upm/ups/upe` | 人工在 shell 执行 | 研发、产线单刷 |
| 2 | SD/USB 自动升级 | `xmediaapp` → `auto_update()` | 寄存器 `REG_SYS_BOOT6==0x444f574e` 或 `SYS_STAT.bit2=1` | 售后 SD 卡/U 盘整机升级 |
| 3 | 应用请求的 SD 升级 | `check_sd_upgrade()` → `check_sysflg()` | `sysflg` 分区里写的 appinfo 带 `0x3002` 标志 | 设备联网/APP 升级后重启生效 |
| 4 | 复位键维护脚本 | `check_sd_upgrade()` → `mmcboot` | 上电时复位键被按住 | 救砖 / 任意地址烧写 |

数据来源统一为 **SD 卡 FAT 分区** 或 **TFTP**；写入目标统一为 **SPI NOR 物理分区**（按 `partitions[]` 表）。

---

## 1. 代码地图

| 文件 | 职责 |
|---|---|
| `u-boot-2020.01/cmd/cmd_meari_smb.c` | 主实现：分区表、`up*` 命令、整包解析、SD 升级标志、`mmcboot`、bootcmd 生成（本板生效，`CONFIG_QUICKSTART_DEVICE`） |
| `u-boot-2020.01/cmd/cmd_meari_smb_smp.c` | 同上，SMP/`CONFIG_SIMPLE_DEVICE` 版本（本板不参与编译，见 `cmd/Makefile:13-14`） |
| `u-boot-2020.01/common/main.c` | `main_loop()` 中串起所有升级/启动前钩子 |
| `u-boot-2020.01/lotus/misc/cmd_hw_gunzip.c` | `boothz`：从 flash 读压缩内核 → 硬件解压 → （可选）安全解码 → 启动 |
| `u-boot-2020.01/common/autoboot.c` | 中断自动启动时的口令门（`PASSWD:` / `pps_password`）、seclogin |
| `product/main/xmedia_main.c` | `xmediaapp` 命令 → 调 `auto_update()` |
| `product/update/update.c` | `auto_update()`：读升级触发寄存器 → `do_auto_update()` → 清标志 → 复位 |
| `product/update/auto_update_adapter.c` | 自动升级主体：解析 bootargs 的 mtdparts、遍历 SD 文件、按分区擦写 |
| `product/update/flash/*` | 底层 flash 擦写适配（spinor / nand / emmc） |
| `product/update/store/*` | 存储介质初始化（mmc / usb） |
| `u-boot-2020.01/env/secure_env.c`、`env/sf.c` | 环境变量加密存储（ESEC） |
| `u-boot-2020.01/lib/secureboot/secureboot.c` | 镜像安全解码（RSA1024 + AES） |
| `secureboot/` | 主机侧 U-Boot 签名/加密打包脚本（`create_secure_boot_v*.sh`、密钥、输出镜像） |
| `build/bootloader.mk`、`build/kernel.mk` | 构建入口（本板配 `configs/xm7206v11a/xm7206v11arba_linux-5.10_quickstart_cfg_panocore.mk`） |

---

## 2. 启动流程中的升级钩子

`common/main.c:55` 的 `main_loop()` 顺序（本板 `CONFIG_SMB_DEVICE=y`）：

```
cli_init()
pps_init_mtd_partition()   // 依 flash 容量选分区表，把 mtdparts 写回 bootargs
check_sd_upgrand()         // 读 sysflg 的 appinfo，设置"V2 升级"运行状态标志
pps_set_flag()             // 依状态改写 bootargs 里的 ppsAppParts=
pps_set_venc_flag()        // 单/双画面 mmz 参数兼容（非升级）
pps_gpio_init()            // GPIO/LED/复位键
check_sd_upgrade()         // 复位键按下 -> mmcboot 脚本；否则读 sysflg 的 SD 升级标志
do_load_kernel()           // 必要时把 bootcmd 改成 boothz ...（真正启动内核）
bootdelay_process() -> autoboot_command(bootcmd)
cli_loop()                 // 自动启动失败才进 shell
```

要点：
- 以上钩子都在 **autoboot 之前** 执行，所以 SD 升级可以在无人干预下完成。
- `bootargs` 里的 `mtdparts`、`ppsAppParts` 都是 U-Boot **运行时**生成的，不依赖出厂 cfg 分区内容。

---

## 3. Flash 分区与 mtdparts

### 3.1 分区表（唯一事实来源）

`cmd/cmd_meari_smb.c:224` 起有三份表：`partition_8m[]`（历史遗留、已禁用）、`partition_16m[]`、`partition_32m[]`；
枚举顺序固定为 `UBOOT/ENC/DDR_ARAM/SYS/APP/MCU/CFG/SYSFLG`（`cmd_meari_smb.c:454`）。

**16M + panocore（`CONFIG_PANOCORE_4C`）**：

| # | 名称 | 偏移 | 大小 | 用途 | 升级命令 / 文件名 |
|---|------|------|------|------|------------------|
| 0 | boot | 0x0 | 448K | U-Boot（env 在 0x68000，32K，占尾部） | `upb` / `u-boot.bin` |
| 1 | enc | 0x70000 | 64K | 加密数据区（U-Boot 只写不读） | `upe` / `encrypt.bin` |
| 2 | ddr_param | 0x80000 | 128K | DDR 参数 | 无专用命令 |
| 3 | kernel | 0xA0000 | 5440K | 内核（hw-gzip + dtb） | `upk` / `uImage` |
| 4 | app | 0x5F0000 | 9.125M | 应用 + 模型 | `upa` / `app.img` |
| 5 | mcu | 0xF10000 | 128K | MCU 固件 | `upm` / `mcu.bin` |
| 6 | cfg | 0xF30000 | 768K | 应用配置 | `upc` / `config.img` |
| 7 | sysflg | 0xFF0000 | 64K | appinfo + 升级标志 | `ups` / `sysflg.bin` |

非 panocore 的 16M 布局：kernel 4928K、app 10M、mcu 0xF70000、cfg 384K（`cmd_meari_smb.c:351-395`）。
32M 布局：app 扩到 26M（models 分区已取消并入 app，`cmd_meari_smb.c:429`）。

> 注意：app 分区大小两次被挪用（`CONFIG_PANOCORE_4C` 把 512K 给 kernel、384K 给 cfg），内核侧 `/dev/mtdN` 编号不变，但 **mtdparts 字符串长度/偏移随板型不同**。

### 3.2 容量选择与 mtdparts 生成

- `select_part_table(flash->size)`（`cmd_meari_smb.c:512`）按**真实容量**匹配档位（≤16M 用 16M 表，16M<x≤32M 用 32M 表）；容量不认识时**保持默认表并告警**，绝不切到错位的 8M 表。
- `build_mtdparts()`（`:989`）由分区表**自动拼接** `mtdparts=sfc:448k(boot),...`，mtd 名必须是内核注册的 `sfc`（见 `lotus/drivers/mtd/fmc100/fmc100_spinor.c`）。
- `init_mtd_partition()`（`:1033`）先用 `strip_bootargs_token()` 删掉旧的 `mtdparts=`，再追加新串，并 `env_save()`；启动时若已一致则不写 env，避免每次启动都擦 env。

---

## 4. 命令行升级

### 4.1 命令与默认文件名（`cmd/cmd_meari_smb.c:4228-4254`）

| 命令 | 目标分区 | 默认文件 |
|---|---|---|
| `upa` | app | `app.img` |
| `upk` | kernel | `uImage` |
| `upe` | enc | `encrypt.bin` |
| `upf` | 整包（uboot+kernel+app+mcu） | `upgrade.bin` |
| `upb` | boot | `u-boot.bin` |
| `upc` | cfg | `config.img` |
| `upm` | mcu | `mcu.bin` |
| `ups` | sysflg | `sysflg.bin` |
| `uartdown` | — | 设置下载方式 `0:tftp 1:uart 2:mmc`（默认 mmc） |
| `mmcboot` | — | 执行 SD 卡上的 `ppsMmcTool.txt` |

### 4.2 参数与下载通道

`pps_up_parse()`（`:1511`）——**只有开了 `CONFIG_MEARI_SDIO_ETH` 才接受参数**：

```
<cmd> [net|sd] [filename] [serverip]
```
- 不带参数：`UP_MODE_AUTO` —— `serverip` 已设置且 `ping` 通就走 TFTP，否则读 SD 卡；
- `net`：只走 TFTP；`sd`：只走 SD 卡；
- 第 3 个参数只写进**内存**环境变量 `serverip`（不 saveenv）。

未开 `CONFIG_MEARI_SDIO_ETH` 时：`mode` 固定 SD，实际下载方式仍受 `uartdown` 的 `downStyle` 影响（`pps_down_file()`，`:1199`；`uart` 分支目前未实现，直接返回 0）。

下载地址：`DEFAULT_LOAD_ADDR = 0x41000000`（`:86`）。

### 4.3 单分区写入流程

`update_partition_with()`（`:1602`）：

```
下载到 0x41000000 → size 校验 → size 是否超分区 → erase_part()（64K 分块擦，带 LED 指示）
→ write_part()（128K 分块写）→ put_flash()
```
`do_update_part()`（`:1672`）是 `upa/upk/upb/upc/upm/ups/upe` 的公共壳，只负责解析参数 + 打印分区信息。

擦写都会闪灯：擦除时红灯灭、蓝灯闪；写失败转红灯（`erase_part()`/`write_part()` 内 `#if DEBUG_CODE`）。

### 4.4 整包升级 `upf`

`do_upgrade()`（`:2312`）→ `pps_down_image()` → `digicap_unpack()`（`:2021`）→ `update_firms()`（`:2134`）→ `do_reset()`。

**包格式**（全部经过 `convert_data()` 的 XOR 混淆，密钥见 `:1903`）：

- 外层 `sys_pack_head`（`:205`）：magic `0x484b3230`（`"HK20"`），`header_check_sum` = 从第 12 字节到包头的**字节累加和**，后跟 N 个 `upgrade_file_header`（32B 文件名 + 偏移 + 长度 + 校验和）。
- 单固件格式：magic `0x5354524e`（`"STRN"`），结构为 `firmware_header` + N 个文件头 + 数据；
- 每个文件的数据再做一次**逐字节累加和**校验（`update_firms()` 内）。

`update_firms()` 按文件名分发（`:2194-2262`）：

| 包内文件名 | 写入分区 |
|---|---|
| `u-boot.bin` | boot |
| `uImage` | kernel |
| `app.img` | app |
| `mcu.bin` | mcu |
| 其它 | 打印 `Skip file` 跳过 |

**注意**：`cfg`、`enc`、`sysflg` **不在** 整包里，需要 `upc/upe/ups` 单独升。

---

## 5. SD/USB 自动升级（`xmediaapp`）

出厂默认 `bootcmd=xmediaapp`（defconfig）。注意 `xmediaapp` 本身**只做自动升级检查、不启动内核**；真正启动内核的命令由 `do_load_kernel()` 在 autoboot 前写进 `bootcmd`（见第 8 节）。所以这条通道的可达性取决于 `bootcmd` 的最终值：手工执行 `xmediaapp` 一定可达；是否每次上电自动执行，需要实机确认 `bootcmd`（第 8 节末尾有说明）。

```
do_xmediaapp (product/main/xmedia_main.c:9)
  └─ auto_update() (product/update/update.c:90)
       ├─ check_update_button()
       │    REG_SYS_BOOT6 == 0x444f574e ("DOWN")  -> SD 卡升级
       │    SYS_STAT.bit2 == 1                   -> U 盘升级
       ├─ do_auto_update() -> update_by_mmc()/update_by_usb()
       └─ clear_update_flag(); do_reset()
```

本板开关（`include/configs/xmorca.h:207-212`）：`CONFIG_AUTO_UPDATE=1`、`CONFIG_AUTO_SD_UPDATE=1`、`CONFIG_AUTO_USB_UPDATE=0`。

### 5.1 介质与文件名规则

`update_by_mmc()`（`auto_update_adapter.c:1140`）：

1. `is_mmc()`：在 mmc0 的 0~4 号 FAT 分区里找 `u-boot.bin` 或 `config`，找到才算"有升级卡"；
2. `au_flash_init(get_boot_info())`：按 `SYSSTAT` 判断 SPINOR/SPINAND/EMMC；
3. `get_env_from_config()`：读 SD 上 `config` 文件，用 `bootargs='...'`（单引号）形式覆盖环境变量 `bootargs`；
4. `bootargs_analyze()`：从 `bootargs` 的 `mtdparts` 里解析出**分区名/大小/偏移**，`aufile[i]` 直接用**分区名**当文件名；
5. `update_to_flash()`：逐个 `fat_exists()` → 校验是否超分区 → 擦写。

> 也就是说自动升级卡上放的是 **`boot`、`kernel`、`app`、`mcu`、`cfg`、`sysflg`、`enc`、`ddr_param`** 这些以分区命名的文件，而不是 `u-boot.bin`/`app.img`。`u-boot.bin`/`config` 只用于"探测是不是升级卡"。

`do_update_special_img()`（`:886`）额外支持 **sparse ext4** 镜像（`SPARSE_HEADER_MAGIC`），非 sparse 则退回普通整块写。

---

## 6. 应用请求的 SD 升级（`sysflg` / appinfo）

### 6.1 标志格式

`sysflg` 分区开头是 `appinfo_header`（28B，`cmd_meari_smb.c:170`）：

```
magic(=CFG_MAGIC^0x31) | info_type | resver[4] | check
```
- `info_type` 高 16 位与低 16 位必须相等（`info_type >> 16 == info_type & 0xffff`）；
- `check` = 前面各 32bit 字的累加，每步再异或 `CFG_MAGIC`；
- 头后面跟着文件名（最长 68B）。

`read_appinfo_header()`（`:2632`）读 `sysflg` 并做上述校验。

### 6.2 两种信息类型

| info_type | 含义 | 处理 |
|---|---|---|
| `0x3002` | SD 升级请求（`UBOOT_APP_INFO_TYPE_SD_UPGRAND`） | `check_sd_upgrade()` → `check_sysflg()` → `mmc_check_load_upgrand(filename)`：从 SD 读该文件 → 整包解析 → 写 flash → `erase_appinfo()` → 复位 |
| `0x3010` | V2 分步升级（`UPGRAND_V2`） | `check_sd_upgrand()` 把文件名区当 3 个状态字，决定本次从 kernel 还是 app 启动（下面 6.3） |

> `0x3002` 对应 `ups` 写入的 `sysflg.bin` 内容；实际由应用层在重启前写入。

### 6.3 V2 分步升级的"保命启动"

`check_sd_upgrand()`（`:3255`）：
- 文件名以 `MTD_` 开头 → `form_recover_start=0x5a`（从"恢复内核"启动）；
- `info_type==0x3010` 时，按文件名区第 1/2/3 个字是否为 `0xffffffff` 推断阶段：
  `START / KERNELBAK / KERNELUPG / APPUPG`，置 `form_recover_app`。

`do_load_kernel()`（`:3292`）据此改写 `bootcmd`：
- `KERNELUPG` 阶段：从 **app 分区** 启动内核（kernel 分区正在被写，避免变砖）；
- 其它升级阶段：从 kernel 分区启动；
- 普通启动：判定"已设置"则不动，否则写成 `boothz ...`（见第 8 节）。

`pps_set_flag()`（`:3351`）按状态改写 `bootargs` 的 `ppsAppParts=`：
`1`（升级中） / `8`（恢复启动） / `7`（正常）。应用层靠这个值判断本次启动的分区语义。

---

## 7. 复位键维护脚本（`ppsMmcTool.txt`）

`check_sd_upgrade()`（`:3225`）：

```c
is_pressed = pps_reset_key_is_on();   // 连读 3 次 GPIO，均为低才算按下
if (!is_pressed) { check_sysflg(); return; }
printf("reset key pressed!\n");
run_command("mmcboot", 0);
```

`mmcboot` → `do_load_mmc_check()`（`:2595`）→ 读 SD 上的 `ppsMmcTool.txt`（≤2KB），逐行解析：

| 字段 | 说明 |
|---|---|
| `style=run,,` | 直接执行当前 `bootcmd` |
| `style=mmc,,` / `style=tftp,,` | 用 fatload / tftp 把 `fileName=` 读到 `0x41000004` |
| `style=upgrade,,` | 直接走整包升级（`mmc_check_load_upgrand`） |
| `writeAddr=` `writeLen=` | 目标 flash 偏移/长度（hex） |
| `password=` | 校验字：CRC16（poly 0x1021，初值 0xFFFF）覆盖 `0x5612,0x1234 + 数据` |

校验通过后执行 `sf probe; sf erase; sf write`，然后复位。文件首字符为 `#` 表示禁用。

**限制**：`writeAddr + writeLen > 16M` 会被直接拒绝（`:2511` 硬编码 16M），32M 板不能用它写高 16M 区域。

---

## 8. 启动前检查与 bootcmd 生成

`do_load_kernel()`（`:3292`）在 autoboot 前按需把 `bootcmd` 改写成硬件解压启动命令：

```
sf probe; boothz 0x40FFFFC0 0x40208000 <kernel 偏移> <kernel 大小>
```

- `DEFAULT_COMPRESS_ADDR = 0x40FFFFC0`（压缩数据暂存）、`DEFAULT_COMPRESS_LOAD_ADDR = 0x40208000`（解压目标）；
- `boothz`（`lotus/misc/cmd_hw_gunzip.c:219`）：按 `DEFAULT_STEP=256K`（最小 128K，`HW_GUNZIP_STEP_MIN=0x20000`）分块从 flash 读 → 硬件 GZIP 解压 → `read_dtb()` 取 dtb → （安全启动时）`do_secure_boot_decode()` → `bootm`；
- 默认 `bootcmd=xmediaapp` 只负责自动升级检查，**真正启动内核靠这里改写后的 bootcmd（若被改写）**。

> 代码气味：判断"bootcmd 是否已经设置过"用的是 `strstr(tmp, partitions[SYS_PART].offset)`，把 `ulong` 偏移（0xA0000）当字符串指针传入（两个版本文件都一样），语义不可靠，是遗留隐患。
>
> **待实机确认**：这个判断的结果直接决定 `bootcmd` 会不会被改写成 `boothz`，也决定 `xmediaapp`（自动升级）在每次上电时到底跑不跑。排查方法：进 shell 看 `printenv bootcmd`；若打印的是 `sf probe;boothz ...`，说明 `xmediaapp` 只在手工执行时才生效。

---

## 9. 安全相关

### 9.1 环境变量加密（`CONFIG_ENV_SECURE=y`）

- env 位于 SPI NOR `0x68000`，长度 `0x8000`（正好落在 **boot 分区尾部**）。
- 存储格式 `ESEC`（`env/secure_env.h`）：64B 头（magic `'ESEC'`、version、明文长度、flags、16B IV、32B HMAC）+ AES-256-CTR 密文；
- 密钥由 `include/secureboot/frag_a.h`、`frag_b.h` 两段拼接派生；
- `env_sf_save()`（`env/sf.c:234+`）保存前加密，`env_sf_load()`（`:310+`）读取后验 HMAC 再解密；HMAC 失败按"环境变量损坏"处理回默认值。

**重要副作用**：`upb` / `upf` 擦除整个 boot 分区（448K）时会把 env 一起擦掉，升级后环境变量回退到编译默认值（含 `bootcmd`、`bootargs`、`serverip` 等）。

### 9.2 镜像安全解码

- `xmorca.h:447` 恒定义 `CONFIG_SECURE_BOOT`；
- `boothz` 在 `CONFIG_SECURE_BOOT && CONFIG_QUICKSTART_DEVICE` 下对解压后的内核做 `do_secure_boot_decode()`（`lib/secureboot/secureboot.c:54`）：校验 `sec_file` magic `0xe8125f5f` → RSA1024 解出 AES key → AES 解密；magic 不对直接返回错误，日志打印 `Secure boot decode failed`；
- `common/bootm.c:729` 在 `CONFIG_SIMPLE_DEVICE` 下对 `bootm` 的镜像做同样处理；
- `secureboot/` 目录是 **主机侧** 工具：`make CHIP=xm7206v11a [AES_ENC=true]` 生成 `output/uboot_<chip>_sig[_enc].bin` / `Finalboot.bin`，密钥在 `secureboot/rsa4096pem/`；
- shell 里 `secureboot decode <src> <dst>` 仅在 `CONFIG_SECURE_BOOT_DEBUG` 下编译（本板未开）。

### 9.3 命令行访问控制

- `CONFIG_ENABLE_SECLOGIN` 在 `xmorca.h:443` 恒开：`debug_mode=0`（默认 `bootargs` 里的值）时，中断自动启动要过 `do_seclogin()` 挑战/应答；`debug_mode=1` 才走 `PASSWD:` 口令（`pps_password`，`common/autoboot.c:429-441`）。所以上电看到 `PASSWD:` 说明 `debug_mode=1`，看到 seclogin 挑战说明 `debug_mode=0`；
- `boothz/hwgunzip` 在参数非法或解压失败时调用 `seclogin_gate()` 锁死后续操作（`cmd_hw_gunzip.c:33`）。

---

## 10. 风险与遗留问题（按优先级）

1. **无 A/B 备份**：`CONFIG_SUPPORT_DUALPART` 未定义，`cmd_meari_smb.c:581/1359/2687` 的双备份/checksum 逻辑是死代码；`upb`、`upf` 边擦边写，升级中掉电即变砖。
2. **`upb`/`upf` 会清掉 env**（env 在 boot 分区内），升级后网络参数、`bootargs` 全部回默认。
3. **按当前代码，`upf` 的多包（`"HK20"`）路径走不通**：`do_upgrade()` 调 `digicap_unpack(addr, 0, ...)` 传 `size=0`，而 `digicap_unpack()` 对 HK20 包头会校验 `pack_size == size`（`:2071`），必然失败；只有单固件 `"STRN"` 包能成功。`mmc_check_load_upgrand()`（`:2375`）同样传 0。若现场确实在用 HK20 整包，这里需要修。
4. **`mmcboot` 脚本 16M 上限定死**（`:2511`），32M 板写不到高 16M。
5. **`do_load_kernel()` 的 `strstr(tmp, offset)`** 把偏移当字符串指针，判断不可靠（详见第 8 节）。
6. **`enc` 分区在 U-Boot 侧只写不读**：除 `upe` 外无消费方，用途需与应用/内核侧确认。
7. **`upf` 只覆盖 4 个分区**（boot/kernel/app/mcu），cfg/enc/sysflg 必须单独升级。
8. **`uartdown` 的 uart 方式未实现**（`pps_down_file()` 对 `PPS_DOWN_STYLE_UART` 返回 0）。

---

## 11. 操作速查

### 11.1 进 shell

上电后 3 秒（`CONFIG_BOOTDELAY=3`）内打断；`debug_mode=0` 时需要 seclogin token，`debug_mode=1` 时输入 `pps_password`。
（`debug_mode` 由 `bootargs` 决定，可用 shell 里的 `debug_mode 1` / `debug_mode 2` 永久切换，见 `cmd_meari_smb.c:4104`。）

### 11.2 SD 卡升级（FAT，文件放根目录）

```
# 单分区
upa                     # app.img
upk                     # uImage
upb                     # u-boot.bin
upc                     # config.img
upm                     # mcu.bin
ups                     # sysflg.bin
upe                     # encrypt.bin
# 整包
upf                     # upgrade.bin
# 指定文件名/服务器
upk sd my_uImage
upk net uImage 192.168.1.10
```

### 11.3 TFTP 升级

```
setenv serverip 192.168.1.10      # 或用命令第 4 个参数临时指定
upf net upgrade.bin
```

### 11.4 自动升级（售后）

1. 让系统进入升级模式：`REG_SYS_BOOT6 = 0x444f574e`（"DOWN"）或 `SYS_STAT.bit2 = 1`；
2. SD 卡根目录放 `u-boot.bin` 或 `config`（用于探测），以及按分区命名的镜像：`boot`、`kernel`、`app`、`mcu`、`cfg`、`sysflg`…；
3. 上电（或手工执行 `xmediaapp`）→ 自动擦写 → 清标志 → 自动复位。

### 11.5 应用触发 SD 升级

应用把 `appinfo_header.info_type=0x3002` + 文件名写入 `sysflg` 分区，重启后 U-Boot 自动从 SD 读该文件升级并清除标志。

### 11.6 复位键维护

SD 卡根目录放 `ppsMmcTool.txt`（格式见第 7 节），按住复位键上电即可执行任意擦写脚本。
