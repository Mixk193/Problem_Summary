---
title: Flash IBL 单块写保护使用说明
source: https://forum.ingenic.com/article-detail/id-118
final_url: https://forum.ingenic.com/article-detail/id-118
captured_at: '2026-12-09 09:45:57'
platform: ingenic
device_class: flash
tags:
- flash
- ibl
- 写保护
status: published
generator: capture
published_at: '2026-12-09 09:45:57'
---

# Flash IBL 单块写保护使用说明

> 来源：https://forum.ingenic.com/article-detail/id-118
> 抓取时间：2026-12-09 09:45:57
> 平台：ingenic / 器件类别：flash


## 1. 背景与适用范围

任意块写保护（Individual Block Locks，IBL）可实现 Flash 64 KiB 对齐的单块写保护，其中首尾两个块可以做到 4 KiB 对齐，使用起来更加灵活。

Flash 使用 IBL 保护方案，需要 SR3 WPS=1。Flash 上电或复位时，整片 Flash 默认全片写保护；系统启动时需要解锁允许读写的分区，未解锁区域继续保持保护。被保护区域执行 Page Program、Erase 时，Flash 会自动忽略这些指令。

## 2. 问题现象

- `lock` 返回失败。
- 命令成功，但仍然可以写入。
- 写状态寄存器失败。

## 3. 环境与版本

- 内核启用了 Ingenic SFC v2 NOR 驱动。
- Flash 型号的 JEDEC ID 已加入驱动参数表。
- Flash 支持以下命令：`0x36` Individual Block Lock、`0x39` Individual Block Unlock、`0x3d` Read Block Lock Status、`0x7e` Global Block Lock、`0x98` Global Block Unlock。
- Flash 的 WPS 位已按芯片手册要求打开。
- Flash 的 WP# 硬件保护脚没有被拉低。
- 当前没有其它程序同时执行升级、写入或擦除。

## 4. 复现步骤

使用 `./sfc_ioctl [-D device] [arguments]`；地址、长度和寄存器值均使用十六进制，可以带或不带 `0x` 前缀。

1. 读取状态寄存器：`./sfc_ioctl -D /dev/ingenic_sfc0 read sr`。示例输出：`sr1 = 0x00, sr2 = 0x00, sr3 = 0x00`。
2. 配置 WPS：驱动默认 SR3 bit2 作为 WPS 位，有些厂商配置特殊，需要根据厂商手册确认。应先读取原值，再只置位 bit2。例如原值为 `sr3 = 0x00`，写 `0x04` 置位 WPS 开启 IBL：`./sfc_ioctl -D /dev/ingenic_sfc0 write sr3 0x04`。
3. 锁定指定区域，例如锁定从 `0x100000` 开始的 64 KiB：`./sfc_ioctl -D /dev/ingenic_sfc0 lock 0x100000 0x10000`。保护范围为 `[0x100000, 0x110000)`。
4. 查询保护状态：`./sfc_ioctl -D /dev/ingenic_sfc0 read lock_status 0x100000`。返回值含义通常为 `1`：已保护，`0`：未保护。
5. 解除指定区域保护：`./sfc_ioctl -D /dev/ingenic_sfc0 unlock 0x100000 0x10000`。解除后再次查询：`./sfc_ioctl -D /dev/ingenic_sfc0 read lock_status 0x100000`。
6. 当 `len` 等于 Flash 总容量时，驱动会使用 Global Lock/Unlock（正文以 16 MiB Flash 为例）。

## 5. 关键日志与代码

- 读取状态寄存器示例输出：`sr1 = 0x00, sr2 = 0x00, sr3 = 0x00`。
- 配置 WPS 时，原值示例 `sr3 = 0x00`，写入 `0x04` 置位 WPS。
- 锁定示例地址：`0x100000`，长度：`0x10000`，保护范围 `[0x100000, 0x110000)`。
- 查询 `lock_status` 的返回值：`1` 已保护，`0` 未保护。
- 驱动中预留 `ingenic_sfc_nor_lock` 函数，可在 SFC 驱动 probe 完成时调用，解除相应区域的写保护；多个分区地址不连续时可以调用多次。

## 6. 根因分析

- `lock` 返回失败时，重点检查：地址是否 64 KiB 对齐；长度是否 64 KiB 对齐；地址范围是否超过 Flash 容量；Flash 是否支持 Individual Block Lock；JEDEC ID 是否已加入驱动参数表；WPS 是否已经打开；WP# 是否处于硬件保护状态。
- 命令成功但仍然可以写入时，不要只看 ioctl 返回值，应同时执行 `./sfc_ioctl -D /dev/ingenic_sfc0 read lock_status` 并实际执行一次写入或擦除测试。如果状态没有变化，通常是 WPS、Flash 命令集或状态寄存器定义不匹配。
- 写状态寄存器失败时，可能原因包括：WP# 引脚被拉低；Flash 状态寄存器写保护了；Flash 仍处于 Busy 状态；芯片的状态寄存器写法与当前驱动不一致。

## 7. 解决方案

- 使用 IBL 前确认 SR3 WPS=1，并按厂商手册确认 WPS 位定义；驱动默认 SR3 bit2 作为 WPS 位。先读取原值，再只置位 bit2。
- 按 64 KiB 对齐配置锁定/解锁地址和长度，并保证 `addr + len <= Flash 总容量`；不要传入 `len=0`、超出 Flash 容量的范围，或可能导致地址加法溢出的超大数值。
- 当 `len` 等于 Flash 总容量时，使用驱动提供的 Global Lock/Unlock 行为。
- 注意 SR2 WPS bit 是 Volatile/Non-Volatile Writable，掉电不丢失。Flash 上电时 WPS=1 会默认开启全片写保护，需要在读写 Flash 之前解锁对应区域。
- 针对直接挂载可读写文件系统分区的情况，可在 SFC 驱动 probe 完成时调用 `ingenic_s
