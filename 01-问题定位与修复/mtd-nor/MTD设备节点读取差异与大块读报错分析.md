# `/dev/mtdX` 与 `/dev/mtdblockX` 读取差异及大块读报错分析

> 分析对象：`os/kernel/drivers/mtd/devices/ingenic_sfc_v2/ingenic_sfc_nor.c`（SFC NOR 驱动）
> 相关文件：`os/kernel/drivers/mtd/mtdchar.c`、`mtdblock.c`、`mtd_blkdevs.c`、`mtdcore.c`、`mtdpart.c`

## 1. 结论速览

- 两个节点最终都汇聚到同一个底层函数 `sfc_read()`，但**上层包装、读粒度、缓存行为、解密策略完全不同**。
- `/dev/mtdX` 大块读触发 `sfc_read: read size is too big. len=...` 报错，根本原因是 `CONFIG_SECURE_BOOT` 下解密缓冲区 `g_datasrc` 只有 1024 字节，代码用 `len > sizeof(src)`（`src[1024]`）做了长度硬限制；只要 `len > 1024` 且未进入"升级态"，就会打印该错误并直接返回。
- `mtdblock` 路径下发给 `sfc_read()` 的 `len` 恒为 512，**永远不会触发**这个报错，也永远不会触发升级标志。

## 2. 两个设备节点的源码级区别

| 维度 | `/dev/mtdX`（字符设备） | `/dev/mtdblockX`（块设备） |
|------|------------------------|---------------------------|
| 实现文件 | `mtdchar.c`，`file_operations`（`:1154`） | `mtdblock.c` + `mtd_blkdevs.c`（块设备框架） |
| 读入口 | `mtdchar_read()`（`mtdchar.c:196`） | `mtd_blktrans_work()` → `do_blktrans_request()`（`mtd_blkdevs.c:77,127`） |
| 读粒度 | `len = min(count, size)`（`mtdchar.c:221`），用户 `read()` 多大就多大 | 固定 512 字节/扇区：`do_cached_read(mtdblk, block<<9, 512, buf)`（`mtdblock.c:282`） |
| 缓存 | 无缓存，每次 `read()` 直达驱动 | 有整块缓存 `cache_data`，大小 = `mtd->erasesize`（`mtdblock.c:39-47, 319`）；命中时直接 `memcpy`，**不调用 `sfc_read()`**（`mtdblock.c:252-254`） |
| 特殊能力 | 支持 ioctl：`MEMERASE`、OTP 区、RAW/OOB 读（`mtdchar.c:223-247, 686`） | 仅普通数据读，模拟磁盘语义，可挂载文件系统 |
| 错误处理 | 识别 bitflip/ECC 错误并继续返回数据，支持部分读（`mtdchar.c:257`） | 任一扇区失败即 `-EIO`（`mtd_blkdevs.c:102-103`） |
| 写语义 | 直接 `mtd_write()` | read-modify-write + 延迟擦写（`mtdblock.c:53-60` 注释） |

### 2.1 调用链对比

`/dev/mtdX`：

```
read()
  → mtdchar_read()                    mtdchar.c:196
  → mtd_read()                        mtdchar.c:246
  → mtd->_read() = ingenic_spi_norflash_read()   ingenic_sfc_nor.c:765
  → sfc_read()                        ingenic_sfc_nor.c:770
```

`/dev/mtdblockX`：

```
read()
  → 块设备层 bio/request
  → mtd_blktrans_work()               mtd_blkdevs.c:127
  → do_blktrans_request()             mtd_blkdevs.c:77
  → tr->readsect() = mtdblock_readsect()   mtdblock.c:277
  → do_cached_read()                  mtdblock.c:217
      ├─ 缓存命中 → memcpy，结束（不下到驱动）
      └─ 缓存未命中 → mtd_read()      mtdblock.c:256
  → mtd->_read() = ingenic_spi_norflash_read()
  → sfc_read()
```

### 2.2 安全启动下的解密策略互补

`sfc_read()` 中的解密分支（`ingenic_sfc_nor.c:640-667`）读取地址落在 `app`/`app2` 分区（`mtdpart.c:465-477` 按分区名注册到 `get_app_mtd_size[]`）时生效：

- `/dev/mtdX` 路径：`app_upd_flag == 0` 时**默认解密**；从分区首地址发起非 512 字节读会置位 flag，之后跳过解密。
- `/dev/mtdblockX` 路径：`mtdblock.c:230-235, 257-262` 中**只有 `app_upd_flag == 1` 时才调用 `mtd_block_decrypt()` 解密**，flag=0 时返回密文。

两条路径靠同一个全局标志切换语义，逻辑正好相反。

## 3. 大块读触发 `read size is too big` 报错的原因

### 3.1 报错代码上下文（ingenic_sfc_nor.c:640-667）

```c
#ifdef CONFIG_SECURE_BOOT

    static unsigned int dbg_cnt;
    if (dbg_cnt++ < 10)
        pr_info("WUANDONG DEBUG: %s from=0x%llx len=%zu cnt=%u\n",
                __func__, (unsigned long long)from, len, dbg_cnt);

    if ((from >= get_app_mtd_size[0].start_addr && from < get_app_mtd_size[0].end_addr)
        || (from >= get_app_mtd_size[1].start_addr && from < get_app_mtd_size[1].end_addr)) {

        /* app升级不进行解密，否则校验不过，app升级传输长度64K */
        if ((from == get_app_mtd_size[0].start_addr || from == get_app_mtd_size[1].start_addr) && len != 512) {
            pr_err("start update  ..\n");
            app_upd_flag = 1;
        }
        if (app_upd_flag == 1)
            return ret;

        if (len > sizeof(src)) {                          // ← 第 660 行
            pr_err("sfc_read: read size is too big. len=%u\n", len);
            return ret;
        }

        block_decrypt(buf, len, g_datasrc, len);
        memcpy(buf, g_datasrc, len);
    }
#endif
```

### 3.2 触发条件的完整链条

报错需要**同时**满足以下四个条件：

1. 内核配置了 `CONFIG_SECURE_BOOT`（否则整段不编译）；
2. 读取地址 `from` 落在 `app` 或 `app2` 分区范围内；
3. `app_upd_flag == 0`（尚未进入升级态）；
4. `len > sizeof(src)`，即 `len > 1024` 字节。

第 4 条的根因：`g_datasrc` 是用 `kmalloc(DATA_LEN=1024)` 分配的全局解密缓冲（`ingenic_sfc_nor.c:229, 261`），`src[1024]` 声明后从未用于存数据，仅作为 `sizeof(src)` 的标尺来限制 `len`，防止 `g_datasrc` 溢出。所以**凡是需要走解密路径的读，长度上限就是 1024 字节**。

### 3.3 两种大块读场景的差别（关键）

| 场景 | 读起始地址 | 后续走向 | 是否报 660 行错误 |
|------|-----------|---------|------------------|
| A. 从分区首地址读 64K | `from == start_addr`，`len != 512` | 命中升级判据 → `app_upd_flag = 1` → 提前 `return ret` | **不会**，打印的是 `start update ..` |
| B. 从分区中间偏移读 64K | `start_addr < from < end_addr`，`len != 512` | 不命中升级判据，flag 仍为 0 → 落入 `len > 1024` 判断 | **会**，打印 `read size is too big. len=65536` |

也就是说，同样是大块读，**是否从分区首地址开始**决定了走"升级态"还是走"报错"。另外 `app_upd_flag` 是粘滞的全局标志（本文件只置 1 不清 0），一旦场景 A 发生过，后续所有 app 分区读都会提前返回，场景 B 的报错也不会再出现。

### 3.4 为什么 `/dev/mtdblockX` 不会触发

`mtdblock_readsect()` 固定传 512 字节（`mtdblock.c:282`）：

- `len == 512`，不满足 `len != 512`，不会置升级标志；
- `len == 512 < 1024`，不会触发长度报错；
- 且缓存命中时根本不调用 `sfc_read()`。

因此从块设备节点读 app 分区，既不会报 `read size is too big`，也不会置 `app_upd_flag`。

### 3.5 长度判据汇总

| 来源 | 典型 len | `sfc_read()` 行为 |
|------|---------|------------------|
| `/dev/mtdblockX` | 512 | flag=0 不解密；flag=1 时由 mtdblock 解密；不报错 |
| `/dev/mtdX`，512 字节读 | 512 | 默认解密，返回明文 |
| `/dev/mtdX`，从首地址大块读 | 64K | 置 flag=1，跳过解密，打印 `start update ..` |
| `/dev/mtdX`，从中间偏移大块读 | 64K | 打印 `read size is too big`，返回原始密文 |
| `/dev/mtdX`，1024 字节读（非首地址） | 1024 | 恰好不报错，正常解密（缓冲区刚好占满） |

## 4. 验证方法

在 `sfc_read()` 中已加入的调试打印（前 10 次）可以确认实际传入的 `from` 和 `len`：

```c
static unsigned int dbg_cnt;
if (dbg_cnt++ < 10)
    pr_info("WUANDONG DEBUG: %s from=0x%llx len=%zu cnt=%u\n",
            __func__, (unsigned long long)from, len, dbg_cnt);
```

把它与 `get_app_mtd_size[0/1]` 的起止地址（启动日志中 `app : 0x... 0x...`、`app2 : ...`）对照，即可判断本次读落在哪个分区、是否首地址。

## 5. 规避建议

- 需要读 app 分区明文做校验时，使用 512 字节粒度逐次读取（走正常解密路径）。
- 需要大块回读升级镜像时，从分区首地址开始读，使其命中升级判据。
- 若希望消除该限制，需重新设计解密缓冲（扩大 `g_datasrc` 或改为流式分块解密），但要注意 AES-ECB 按 16 字节块独立解密，分块边界必须对齐 16 字节。
- 注意 `pr_err(... len=%u)` 中的 `%u` 与 `len` 的 `size_t` 类型不匹配，64 位下会截断显示；建议改为 `%zu`。
