# Problem_Summary

个人技术知识库，用来沉淀四类东西：

- **问题定位与修复**：现场崩溃 / 异常现象 → 证据链 → 根因 → 修复 → 验证方法；
- **方案与设计**：新机制、新功能的实现思路、取舍与踩坑记录；
- **方法与工具**：可复用的工程方法论、流程规范、Agent / 调试工具链；
- **归纳总结**：跨问题的原理与机制串讲。

每篇文档都自带可复现的现场信息（日志摘录、调用栈、`文件:行` 定位、变更清单），目标是**几个月后自己还能照着复现和接手**，而不是一份读完就过期的报告。

---

## 目录结构

```text
Problem_Summary/
├── 01-问题定位与修复/           # 故障排查与修复记录（按问题域分子目录）
│   ├── atbm6463-wifi/           # ATBM6463 WiFi(SDIO) 系列
│   ├── emmc_hs200_sample_tunning/  # eMMC HS200 采样点标定（含评审稿 docx）
│   ├── mtd-nor/                 # SFC NOR 驱动：mtdX/mtdblockX 读取差异
│   ├── rtc-aov/                 # AOV 场景 RTC 闹钟校正（STR 睡死）
│   └── bsp-cases/               # 君正平台 BSP 案例库（论坛 / 钉钉来源，11 篇）
├── 02-方案与设计/               # 机制设计、功能实现说明
├── 03-方法与工具/               # 工程方法论、Agent / 调试工具链
│   └── modelwharf/              # 本地网关：手册 + Linux 实做记录 + 启动脚本
├── 04-归纳总结/                 # 原理/机制类归纳（非单一问题的横向总结）
└── README.md
```

分类原则：

| 目录 | 收什么 | 判据 |
| --- | --- | --- |
| `01-问题定位与修复` | 崩溃、卡死、性能异常、识别失败等**被动触发**的问题 | 有明确故障现象 + 根因 + 修复点 |
| `02-方案与设计` | 主动设计的机制、新功能、驱动优化 | 有设计动机、方案对比、边界与限制 |
| `03-方法与工具` | 方法论、流程规范、工具链部署 | 可复用于其它项目，而非针对某个 bug |
| `04-归纳总结` | 跨问题的原理归纳、机制串讲 | 以"讲清一条链路/一套机制"为目标，不绑定单个现场 |

---

## 01 问题定位与修复

### ATBM6463 WiFi（SDIO）系列

平台与版本基线：GK7206 / XM7206V11A（xmorca），Linux 4.9.y（现场为 4.9.37 SMP PREEMPT THUMB2），ATBM6463 高拓 full-mac SDIO 芯片，驱动以有线网卡形式注册。

| 文档 | 记录时间 | 覆盖问题 | 结论 / 状态 |
| --- | --- | --- | --- |
| [SDIO识别崩溃_分析与修复.md](01-问题定位与修复/atbm6463-wifi/SDIO识别崩溃_分析与修复.md) | 2026-11 | mmc0 卡槽插入 SDIO 卡导致内核 panic：驱动用 `SDIO_ANY_ID` 通配匹配抢绑了卡槽里的卡，且 probe 失败路径对未初始化对象加锁（`_raw_spin_lock_bh` 访问 0x78） | 已修复：3 处 / 46 行，probe 入口按 `mmc_card_is_removable()` 跳过可插拔 host |
| [ATBM6463_SDIO_DEBUG_NOTES.md](01-问题定位与修复/atbm6463-wifi/ATBM6463_SDIO_DEBUG_NOTES.md) | 2026-11 | 全景总结 P1~P5：插卡 panic / 复位后无法建链 / rmmod 卡死 / 卸载与休眠 UAF / 加载慢与日志刷屏 | 已修（提交 `32a79ef28` + 工作区 10 文件 `+272/−68`），含改动清单与遗留风险 |
| [atbm6463_WiFi卸载崩溃_问题总结.md](01-问题定位与修复/atbm6463-wifi/atbm6463_WiFi卸载崩溃_问题总结.md) | 2026-11-24 | rmmod 时双 CPU 崩溃：CPU0 RCU 回调 `kfree` 非法对象（`mm/slub.c:3873`），CPU1 `kthread_stop → __put_task_struct` 二次释放 | 已定位根因，修复已合入本工程，待现场验证 |
| [atbm6463_WiFi驱动修复移植说明.md](01-问题定位与修复/atbm6463-wifi/atbm6463_WiFi驱动修复移植说明.md) | 2026-11-24 | 把 5.10（B 版）驱动中针对上述崩溃的防护逐项移植到 4.9（A 版） | 已移植：5 文件 `+150/−10`，含编译验证与未移植项风险提示 |
| [ATBM6463_RMMOD_PANIC_20261125.md](01-问题定位与修复/atbm6463-wifi/ATBM6463_RMMOD_PANIC_20261125.md) | 2026-11-25 | 最新一轮串口日志：`mmc2 is not found` 建链失败 + rmmod `NULL pointer @ wait_for_common` | ①建链问题已修待部署验证；③rmmod 崩溃**未修复**，已定位到 `apollo_sdio.c:537` 的 `atbm_rcu.completion` 未初始化 |

**建议阅读顺序**（同一问题的演进链）：

1. `SDIO识别崩溃_分析与修复.md` —— 先看单个明确 bug 的完整闭环（现象 → 根因 → 修复 → 验证命令）；
2. `ATBM6463_SDIO_DEBUG_NOTES.md` —— 再看全局：5 个问题如何由两个先天隐患（`SDIO_ANY_ID` 通配、驱动单实例）派生；
3. `atbm6463_WiFi卸载崩溃_问题总结.md` → `atbm6463_WiFi驱动修复移植说明.md` —— 卸载崩溃的定位与跨版本移植；
4. `ATBM6463_RMMOD_PANIC_20261125.md` —— 最近一次现场日志，当前仍在收尾的问题。

### eMMC HS200（SDMC）系列

平台与版本基线：U-Boot 引导阶段 + 自研 SDMC 控制器，eMMC HS200（SDR 200 MHz，1.8 V），控制器提供 64 档 TX/RX 采样延迟。

| 文档 | 记录时间 | 覆盖问题 | 结论 / 状态 |
| --- | --- | --- | --- |
| [emmc-hs200-calibration-design.md](01-问题定位与修复/emmc_hs200_sample_tunning/emmc-hs200-calibration-design.md) | 2026-11-26 | ①首次启动 64×64 全组合扫描耗时数秒；②冷机静态标定值扛不住温升漂移，表现为随机 CRC 错误、重试、偶发挂载失败；③存储值无失效条件，换批/换板仍沿用旧值；④OS 阶段无重调路径 | **方案设计 V0.91（评审稿，未实现）**：两段式扫描把首次标定压到 100 ms 内；按窗口形状（含 4.3 选窗算法）选中心值；温度索引表 + 三级重调策略吸收漂移；批次/板卡变更自动作废重标；无法维持 HS200 时降级回退保证可启动。附录 B 给了温箱实测记录模板 |
| [eMMC_HS200_采样点标定与温度漂移补偿方案设计.docx](01-问题定位与修复/emmc_hs200_sample_tunning/eMMC_HS200_采样点标定与温度漂移补偿方案设计.docx) | 2026-11-26 | 同上 | 与 md 同源的评审交付件（Word），供评审传阅；以 md 为唯一维护源 |

> 归类说明：该目录放在 `01` 下是因为它由现场 eMMC 不稳定现象驱动；文档本体是设计规格，评审通过、进入实现后可考虑迁到 `02-方案与设计`。

### SFC NOR（MTD）系列

平台与版本基线：GK7206 / XM7206V11A（xmorca），Linux 4.9.y，`ingenic_sfc_v2` SFC NOR 驱动，`CONFIG_SECURE_BOOT=y`，SPI NOR 16M（`app` / `app2` 分区）。

| 文档 | 记录时间 | 覆盖问题 | 结论 / 状态 |
| --- | --- | --- | --- |
| [MTD设备节点读取差异与大块读报错分析.md](01-问题定位与修复/mtd-nor/MTD设备节点读取差异与大块读报错分析.md) | 2026-12-04 | `/dev/mtdX` 大块读打印 `sfc_read: read size is too big`，而 `/dev/mtdblockX` 同长度读正常 | **已定位（纯分析，未改代码）**：两者最终都到 `sfc_read()`，但 mtdchar 按用户 `len` 直读、mtdblock 恒按 512B 扇区且有 `erasesize` 缓存（命中不调 `sfc_read()`）。报错根因是解密缓冲 `g_datasrc` 为 `kmalloc(1024)`、`src[1024]` 仅作 `sizeof` 标尺，故走解密路径的读硬上限 1024B。另有关键分支：从分区首地址大块读会命中升级判据置 `app_upd_flag`（粘滞全局标志），从中间偏移读才落报错。规避：512B 粒度读明文，或从分区首地址读镜像 |

### RTC / AOV 系列

平台与版本基线：GK7206 / xmorca，Linux 4.9.y（`linux-5.10.y` 同构），AOV（Always On Video）+ STR 休眠，RTC 两级闹钟匹配寄存器（`RTC_MR_10MS/S/M/H`）。

| 文档 | 记录时间 | 覆盖问题 | 结论 / 状态 |
| --- | --- | --- | --- |
| [RTC-AOV闹钟校正修改说明.md](01-问题定位与修复/rtc-aov/RTC-AOV闹钟校正修改说明.md) | 2026-12-04 | AOV 模式偶发进 STR 后再也无法唤醒（只能看门狗/断电），即"睡死"：闹钟在 `lotus_rtc_suspend()`（`suspend_late`）已写好，但到真正掉电的 `xmorca_dismmu_jump()` 之间还夹着 `disable_cache` / `flush_cache_all` / `wait_ddr_idle` / `dump_reg` 等耗时操作，把闹钟余量吃光 | **已修复**：新增 `lotus_rtc_aov_check_alarmtime()`（`rtc-lotus.c +42`），在最后一跳**之前**检查——闹钟将在 30 ms 内到期或已过期，就推后一个完整周期。改动 3 文件：新增 `include/linux/lotus/rtc.h`，`rtc-lotus.c` / `pm.c` 各 `+1` 行 include、`pm.c` 另 `+1` 行调用；5.10 额外删本地 `extern dump_rtc_reg()`。调用点必须在 `xmorca_dismmu_jump()` 前，之后 MMU 已清、`ioremap` 映射不可用 |

### BSP 案例库（君正平台，外部来源）

来自 `IC-Lib/bsp-wiki/bsp-cases`（君正官方论坛文章 + 钉钉对话沉淀），原始文件名为 `CASE-<平台>-<域>-<日期>-<hash>.md`，已按内容重命名为「平台_域_问题_处置」。均保留完整结构：背景与适用范围 / 问题现象 / 环境与版本 / 复现步骤 / 关键日志 / 根因分析 / 解决方案 / 验证结果 / 经验规则。

| 文档 | 平台 / 域 | 现象 → 根因 → 处置 |
| --- | --- | --- |
| [GK7206_UPDATE_MODE改接sensor同步脚导致上电卡死.md](01-问题定位与修复/bsp-cases/GK7206_UPDATE_MODE改接sensor同步脚导致上电卡死.md) | GK7206 / boot | 硬件改版把 `UPDATE_MODE`（启动模式选择脚）接到 sensor 同步信号，上电阶段被拉低 → 启动模式判断出错、流程卡死。sensor 同步脚启动时为高、启动完成后变低且受软件控制，不能当稳定 strap 电平。处置：该脚加**外部上拉电阻**，软件不再依赖其上电电平做启动模式判断 |
| [Ingenic_Flash_IBL单块写保护使用说明.md](01-问题定位与修复/bsp-cases/Ingenic_Flash_IBL单块写保护使用说明.md) | Ingenic / flash | IBL（Individual Block Lock）单块写保护的使用要点。`lock` 失败先查 64 KiB 对齐（地址/长度）、地址范围、JEDEC ID 是否入驱动参数表、WPS 与 WP# 状态；命令返回成功但实际仍可写时，必须用 `sfc_ioctl -D /dev/ingenic_sfc0 read lock_status` 复验并做一次实际写/擦。驱动默认 SR3 bit2 为 WPS 位（掉电不丢），上电 WPS=1 即全片写保护，读写前需解锁 |
| [Ingenic_ISP_画面偏红偏紫_IRCUT与多原因定位.md](01-问题定位与修复/bsp-cases/Ingenic_ISP_画面偏红偏紫_IRCUT与多原因定位.md) | Ingenic / ISP | 偏色先拆光学链路：白天 IR-CUT 红片滤近红外、夜间白片放行更多光，滤片状态不对会改变进入 Sensor 的光谱 → R/G/B 响应比例变化 → 偏红 / 偏紫 / AWB 不稳。工程上先确认实际光学状态、软件目标与机械位置是否一致、ISP Profile 是否匹配该状态，**不要先动 ISP 参数** |
| [T32Pro_Audio_AOV唤醒后音频驱动加载卡死与无法取流.md](01-问题定位与修复/bsp-cases/T32Pro_Audio_AOV唤醒后音频驱动加载卡死与无法取流.md) | T32Pro / audio | AOV 唤醒后音频驱动加载卡死且取不到流，三处逻辑叠加：①休眠清掉 CPM 寄存器但内存 `clk->source->rate` 仍是旧值，唤醒后 `clk_set_rate` 因"目标==缓存"直接返回，AIC 时钟没重配；②唤醒流程未恢复音频依赖的 PDMA；③录/放路径重复使能 clk，引用计数虚高致二次加载跳过硬件使能。处置：强制重配 AIC 时钟、唤醒补 PDMA 恢复、移除重复 clk 使能 |
| [T32VN_Sensor_SC3336P开机偶发ID读错_需先streamon再读.md](01-问题定位与修复/bsp-cases/T32VN_Sensor_SC3336P开机偶发ID读错_需先streamon再读.md) | T32VN / sensor | SC 系列 ID 寄存器 `0x3107/0x3108` 不能上电直读，原厂要求 `stream on → 延时≥5ms → 读 ID → stream off`。原实现未进正确读取窗口，低字节偶发采到 `0x9c40`/`0x9c48`，ID 校验失败后初始化序列加载异常，表现为偶发不启动。SC3336P 期望 ID 为 `0x9c41`（SC2336P 为 `0x9b3a`） |
| [T33_Clock_录音16k改48k后声音异常_CPU与DDR频率组合.md](01-问题定位与修复/bsp-cases/T33_Clock_录音16k改48k后声音异常_CPU与DDR频率组合.md) | T33 / clock | 16k 改 48k 后录音声音异常，与 CPU/DDR 频率组合强相关：891/700 正常，950/650 可复现。根因在音频采样时钟（PLL/分频）于该频率组合下配置异常，常被误判为音频驱动或 codec 问题。**具体音频时钟/PLL 分频机制原文未给出，待音频/BSP 经办人补充** |
| [T33_ISP_画面亮度闪烁_AE层面排查思路.md](01-问题定位与修复/bsp-cases/T33_ISP_画面亮度闪烁_AE层面排查思路.md) | T33 / ISP | 按现象分两类：**AE 在反复调节**（切 Manual 后闪烁消失）→ 查曝光表模式（不支持半行曝光）、驱动传入 VTS/FPS 与抗频闪不匹配、gain 表精度不足、收敛步长/速度上限过大、双摄隔帧生效与 `expo_fs`、高增益段 again 上限与 gain 表档位不一致、高分辨率带宽不足；**AE 算得对但驱动没执行**（luma/增益无跳变而画面仍闪）→ 查 sensor 增益表、上限、隔帧生效与寄存器写入时机。先切 Manual 定性 |
| [T33_Power_AOV双摄休眠唤醒后次摄无流_顶层宽高未切换.md](01-问题定位与修复/bsp-cases/T33_Power_AOV双摄休眠唤醒后次摄无流_顶层宽高未切换.md) | T33 / power | AOV 休眠唤醒后只有次摄取不到流：唤醒阶段顶层（top layer）宽高仍沿用主摄，通道上下文与实际 Sensor 输出不匹配。常被误判为 Sensor 驱动或供电问题。处置：唤醒/切流逻辑把顶层宽高切到次摄；验证需覆盖单/双摄、直通/非直通、主/次摄 |
| [T33_SDIO_大容量SD卡格式化慢_discard_max_bytes过小.md](01-问题定位与修复/bsp-cases/T33_SDIO_大容量SD卡格式化慢_discard_max_bytes过小.md) | T33 / SDIO | 512G 卡 `discard_max_bytes` 异常小，一次大范围 trim 被拆成海量小段，系统调用与下层 IO 次数暴涨、耗时激增甚至超时。该值源自 `max_discard`，由 sdhci default 超时 + erase 扇区时间算出，对大容量卡得过小值。处置：改用卡的实际 erase size 决定 `max_discard`，并配合擦除等待超时（≈6 s）确认擦除完整完成 |
| [T33_Sensor_AOV双摄拼接resume断流_streamon重复执行.md](01-问题定位与修复/bsp-cases/T33_Sensor_AOV双摄拼接resume断流_streamon重复执行.md) | T33 / sensor | 双摄拼接 resume 后断流：唤醒恢复流程把 Sensor 的 `streamon`/`streamoff` 各执行了两次，出流状态机异常。易与拼接算法、sensor 驱动混淆。处置：唤醒路径改为各执行一次；应用层可用 `oneshottick` 兜底；多台长时间挂机验证 |
| [T33_USB_Linux3.10_USB4G模组软重启后连接失败_RXURB回收修复.md](01-问题定位与修复/bsp-cases/T33_USB_Linux3.10_USB4G模组软重启后连接失败_RXURB回收修复.md) | T33 / USB | 模组软重启触发 USB 断开，`rxq` 中未处理完的 skb 对应 URB 被 unlink 后状态为 -131（ECONNRESET），kernel 3.10 实现下该状态 URB 无法完成终止回收，`usbnet_terminate_urbs` 阻塞于等待事件 → usb0 及资源未释放，再次接入概率性连接失败。处置：把 `dev->rxq` 的 URB unlink 改为同步处理；临时规避 `ifconfig usb0 down` |

---

## 02 方案与设计

| 文档 | 领域 | 内容摘要 |
| --- | --- | --- |
| [MS32008电机驱动-chain续接与只读步数机制.md](02-方案与设计/MS32008电机驱动-chain续接与只读步数机制.md) | 电机驱动 / I2C | 原实现每段运动都走"强停 → 断电 → 上电 → 写 7 个寄存器"，段间白停 30~65 ms。利用 `confLoad` 缓存组边界生效的特性实现**段间续接（chain）**，并新增 `MOTOR_GET_STEPS` 只读步数接口；另含 2P4W 与 4P5W 芯片操作差异、双电机并发电流过大的治理方案 |
| [uboot_sdio2eth_and_net_upgrade.md](02-方案与设计/uboot_sdio2eth_and_net_upgrade.md) | U-Boot / SDIO / 网络 | 在 U-Boot 中实现最小 SDIO 客户端协议栈（CMD52/CMD53、CCCR/FBR），在 SDIO function 1 上跑 ESP32 devlink，把以太网帧转发到板载 PHY，从而在 U-Boot 阶段获得网口；配套 `up*` 命令支持 TFTP 网络升级。对应提交 `64dd9ae`（2026-11-06）与 `6cf4727`（2026-11-19） |
| [I3C协议原理与选型总结.md](02-方案与设计/I3C协议原理与选型总结.md) | 总线协议 / I3C | I3C 原理全链路：开漏+推挽混合驱动、帧格式与 T-Bit（写从机/读主机、末字节 T=1）、线与 0 优先仲裁、IBI/二级主控/热接入三类反向请求、DAA（PID 48bit + BCR/DCR、ENTDAA 0x07、SETDASA/SETAASA）、CCC 体系、SDR/HDR 模式切换、与 I2C 共存的三道隔离墙；附 I2C/I3C/SPI 选型表、4 传感器穿戴场景、代价与 Linux `i3c` 子系统对应关系 |

---

## 03 方法与工具

| 文档 | 内容摘要 |
| --- | --- |
| [SDK工程拆解与Agent化设计_v2.md](03-方法与工具/SDK工程拆解与Agent化设计_v2.md) | 把 SDK 工程转成可复现、可追溯、可检索的知识资产：固定拆解维度、专职 Agent 分工、执行状态机与阶段门、llm-wiki 知识层、结构化输出契约与质量验收。同时作为 Agent 可执行规范（MUST / SHOULD / MAY 约定） |
| [qserial-codebuddy-autodebug-deployment.md](03-方法与工具/qserial-codebuddy-autodebug-deployment.md) | 「CodeBuddy → QSerial MCP(SSE) → 串口/SSH/TFTP/截图 → 板卡」自主调试闭环的部署现状：拓扑、组件版本、关键配置、实时状态核查、日常健康检查与待处理项 |
| [MinerU_功能介绍与搭建指南.md](03-方法与工具/MinerU_功能介绍与搭建指南.md) | MinerU 4.x 文档解析工具的选型与落地：多格式输入（PDF/图片/Office）、四档解析质量（Tier）、输出格式与使用方式（CLI/WebUI/API/SDK）、环境要求（Python 3.11–3.14、显存/内存基线）、三种搭建路径（pip/uv、源码、Docker+NVIDIA）、模型下载与 `MINERU_MODEL_SOURCE=local` 离线配置、3.x→4.x 破坏性 API 变更提醒；附常见问题与官方链接。可作为 IC-Lib 文档入库（`01_mineru.md`）链路的工具侧参考 |
| [modelwharf/](03-方法与工具/modelwharf/README.md) | 本地 AI 网关专题（4 份文件）：把 Trae 积分经 `127.0.0.1:8317` 暴露为 OpenAI/Anthropic 兼容 API 供 Claude Code / CodeBuddy 使用。索引页汇总三份材料关系、7 项完成标准（5 达成 / 插件接管待验证 / 自启未配）、5 条关键决策（网关留 Linux、原生模块源码编译、伪造 `APPDATA` 导入凭证、模型统一 Flash、绕代理）与 P1–P16 归组；内含 Windows 操作手册、Linux 实做记录（v1.2）与幂等启动脚本 |

---

## 04 归纳总结

横向讲清一条链路或一套机制的文档，不绑定单个现场故障，也不含具体修复改动；允许附带通用操作手册。

| 文档 | 领域 | 内容摘要 |
| --- | --- | --- |
| [串口日志与接收中断机制.md](04-归纳总结/串口日志与接收中断机制.md) | UART / TTY / printk | 两件事一条线：**打印的代价**与**接收的时序**。①打印：内核 console 路径在 printk 调用者上下文里逐字节忙等 `LSR.THRE`、持 console 锁，115200 8N1 下单字节约 86.8 µs，10 KB/s 日志≈89% 单核；用户态 tty 路径走 THRE 中断/DMA，进程睡眠不占核；5.10+ 无锁环形缓冲与 6.x 控制台 kthread 只是把开销换形式，不是消除。②接收：16550 三个触发源（线路状态 > 水位 > 字符超时 3.5~4 个字符时间≈300~350 µs），FIFO 水位 1/4/8/14 与中断频率换算表，IIR 编码与"必须读 RBR 到低于水位"的易错点，硬中断五步（`serial8250_interrupt` → `handle_irq` → `rx_chars` 上限 256 → `tty_flip_buffer_push` → workqueue `flush_to_ldisc`）与分两层的原因，三处丢字节位置（FIFO 溢出 / flip buffer / n_tty 读缓冲），附现场观测命令、调优清单与寄存器速查 |
| [cpu-interrupt-irq-affinity.md](04-归纳总结/cpu-interrupt-irq-affinity.md) | 中断 / 调度 / 性能调优 | 中断从"怎么被接住"到"由哪个核接"：中断分类与处理链路、上半部/下半部；IRQ affinity 的 `smp_affinity`（hex 掩码）与 `smp_affinity_list`（CPU 列表）区别、多队列前提（RSS/`combined` 通道数）；典型换绑场景（CPU0 被打爆、降抖动、NUMA 局部性、VFIO 直通）；8 核 + 4 队列网卡的完整实操（定位 irq 号 → 确认队列/NUMA → 停 irqbalance → 逐核绑定 → `watch` 看增量验证 → systemd 持久化 → 回滚）；7 条常见坑（掩码写错、只认累计值、瓶颈其实在 RPS/ksoftirqd、重启后 IRQ 号漂移等）与速查表 |
| [U-Boot升级机制说明.md](04-归纳总结/U-Boot升级机制说明.md) | U-Boot / 升级烧录 | 4 条互不依赖的升级通道：①`upa/upk/upf/upb/upc/upm/ups/upe` 命令行单分区/整包；②SD/USB 自动升级（`REG_SYS_BOOT6==0x444f574e` 或 `SYS_STAT.bit2`）；③应用请求的 SD 升级（`sysflg` 里 appinfo 带 `0x3002`）；④复位键维护脚本 `mmcboot`（救砖）。数据源统一 SD-FAT 或 TFTP，写入统一 SPI NOR 物理分区（`partitions[]`）；附 `cmd_meari_smb.c` / `main.c` 代码地图、`main_loop()` 钩子时序与 bootcmd 生成 |
| [U-Boot安全启动说明.md](04-归纳总结/U-Boot安全启动说明.md) | U-Boot / 安全启动 | 先分清两层：①芯片 BootROM 用 OTP 公钥哈希 + 安全启动控制位验证 U-Boot 安全镜像（key 区 / params 区 / auxcode / boot code 区签名 + 可选 AES），信任根在此；②U-Boot 自己加载内核时只用 `sec_file` magic + AES 解密，**不做签名校验**。含 448K boot 分区逐段布局（`create_secure_boot_v4.sh:93-263`）、出包与验签链路、官方手册 V1.2 与仓库代码的合并对照 |

---

## 写作约定

新增文档时按以下约定，保证后续可检索、可复现：

1. **元信息前置**：开头写清平台、内核/驱动版本、日志或提交来源、一句话结论；
2. **结论分级**：明确标注 `已修复` / `待验证` / `未修复`，不要含糊；
3. **证据锚点**：根因必须落到 `文件:行`，关键判断附日志摘录或调用栈原文；
4. **变更可核对**：修复类文档附变更文件清单与行数统计（如 `5 文件 +150/−10`）；
5. **验证可执行**：给出复现步骤与预期日志，而不只是"已修复"；
6. **同域归档**：同一问题域的多篇文档放同一子目录，按日期或阶段区分（如 `_20261125` 后缀）。

---

## 主题速查

| 关键词 | 去哪看 |
| --- | --- |
| 内核 panic / Oops / slub BUG | `01-.../atbm6463-wifi/` 全部 5 篇 |
| SDIO 枚举、`SDIO_ANY_ID`、mmc_rescan | `SDIO识别崩溃_分析与修复.md` |
| rmmod / insmod 卡死、kthread_stop、RCU | `atbm6463_WiFi卸载崩溃_问题总结.md`、`ATBM6463_RMMOD_PANIC_20261125.md` |
| 驱动跨版本移植（5.10 → 4.9） | `atbm6463_WiFi驱动修复移植说明.md` |
| 电机步进驱动 / I2C 寄存器时序 | `02-方案与设计/MS32008电机驱动-*.md` |
| U-Boot 网口 / TFTP 升级 | `02-方案与设计/uboot_sdio2eth_and_net_upgrade.md` |
| I3C 原理 / T-Bit / DAA / IBI / 总线选型 | `02-方案与设计/I3C协议原理与选型总结.md` |
| eMMC / HS200 / 采样点 / 温度漂移 / retune | `01-.../emmc_hs200_sample_tunning/` |
| `/dev/mtdX` vs `/dev/mtdblockX`、`sfc_read` 大块读报错、解密缓冲 1024 | `01-.../mtd-nor/MTD设备节点读取差异与大块读报错分析.md` |
| RTC 闹钟 / AOV / STR 睡死 / 休眠唤醒异常 | `01-.../rtc-aov/RTC-AOV闹钟校正修改说明.md` |
| 君正 T32/T33/GK7206 BSP 案例总览（AE 闪烁、AOV 断流、SD 卡 trim、USB 4G、IBL 写保护） | `01-.../bsp-cases/` 全部 11 篇 |
| sensor ID 读取时序 / SC3336P / 先 stream on 再读 `0x3107` | `01-.../bsp-cases/T32VN_Sensor_*.md` |
| AOV 唤醒后断流 / 双摄 / `streamon` 重复 / 顶层宽高未切换 | `01-.../bsp-cases/T33_Power_*.md`、`T33_Sensor_AOV*.md` |
| 画面偏红偏紫 / IRCUT 滤片状态 / AWB | `01-.../bsp-cases/Ingenic_ISP_*.md` |
| 音频时钟 / `clk_set_rate` 缓存误判 / PDMA 恢复 / clk 引用计数 | `01-.../bsp-cases/T32Pro_Audio_*.md`、`T33_Clock_*.md` |
| IBL 单块写保护 / `sfc_ioctl` / WPS | `01-.../bsp-cases/Ingenic_Flash_*.md` |
| 启动模式 strap 脚 / `UPDATE_MODE` / 上电卡死 | `01-.../bsp-cases/GK7206_UPDATE_MODE*.md` |
| U-Boot 升级通道 / `up*` 命令 / SD 自动升级 / mmcboot 救砖 | `04-归纳总结/U-Boot升级机制说明.md` |
| 安全启动 / SecureBoot / OTP / 安全镜像 / `sec_file` | `04-归纳总结/U-Boot安全启动说明.md` |
| 串口打印慢 / CPU 占用 / printk 卡顿 | `04-归纳总结/串口日志与接收中断机制.md` |
| UART 中断丢失、overrun、FIFO 水位、字符超时 | `04-归纳总结/串口日志与接收中断机制.md` |
| 中断绑核 / irqbalance / smp_affinity / RSS / NUMA | `04-归纳总结/cpu-interrupt-irq-affinity.md` |
| PDF/扫描件解析、OCR、文档入库（MinerU） | `03-方法与工具/MinerU_功能介绍与搭建指南.md` |
| modelwharf / 本地网关 / Trae 积分 / Claude Code 接入 | `03-方法与工具/modelwharf/README.md` |
| 网关排障：glibc、原生模块、DSML、tool_use、账号冷却 | `03-方法与工具/modelwharf/README.md` |
| Agent 工作流 / MCP / 串口自动化 | `03-方法与工具/` 前两篇 |
