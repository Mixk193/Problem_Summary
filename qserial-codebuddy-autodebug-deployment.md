# QSerial + CodeBuddy 自主调试闭环 —— 部署现状参考文档

| 项目 | 内容 |
|---|---|
| 文档用途 | 记录本机「QSerial 串口 MCP + CodeBuddy Agent」自主调试闭环的部署形态、实时状态、使用方式与运维要点 |
| 采集时间 | 2026-11-18 16:40 左右（Asia/Shanghai） |
| 采集方式 | 本机进程/端口/配置读取 + QSerial MCP 实际握手与工具调用 + SSH 到 Linux 工作区核查 |
| 结论 | **闭环已成型并在线可用**：CodeBuddy → QSerial MCP（SSE）→ 串口/SSH/PTY/截图 → 板卡；固件经 TFTP 下发（U-Boot 侧走 `esp0`，即 SDIO 转网络，见第 7 节）。存在 3 个待处理项（见第 8 节） |

---

## 1. 一句话说明这套闭环是什么

CodeBuddy 作为「会思考的执行器」，通过 MCP 协议调用 QSerial 暴露的 47 个终端/串口工具，把 **串口读写、命令下发、回显匹配、SSH/PTY、截图、录屏** 都变成 Agent 可调用的结构化能力；再配合 TFTP 下发固件与 VLC 播放验证，形成「编译 → 烧录 → 运行 → 判据 → 看画面 → 改码重跑」的自动调试回路。

QSerial 本身是一个 Electron 终端工具（串口 / SSH / Telnet / PTY / SFTP / TFTP / NFS / FTP），其内置 MCP Server 是整套闭环的「手和眼」。

板卡侧另有一条独立能力：**U-Boot 里的 SDIO 转网络（`esp0`）+ 网络升级命令**（第 7 节）。它让「进 U-Boot 才能烧固件」这一步不再依赖 SD 卡和手工 `sf` 命令，Agent 可以直接 `ping` / `tftpboot` / `upk` 完成升级。

---

## 2. 部署拓扑

```
┌─────────────────────────────────┐
│ Windows 本机 10.240.107.104      │
│                                 │
│  CodeBuddy CN (IDE / CLI)       │
│        │ MCP SSE                │
│        ▼                        │
│  QSerial 5.9.3                  │
│   · MCP Server 0.0.0.0:9800     │
│   · 串口 COM7 115200 8N1        │
│   · PTY / SSH / 截图 / 录屏      │
│   · TFTP Server UDP 69          │
│        │                        │
└────────┼────────────────────────┘
         │ 串口 COM7                │ SMB: \\10.200.1.240\wuandong
         ▼                          ▼
┌──────────────────────┐   ┌──────────────────────────────┐
│ 板卡 MC806G2Q-HIT     │   │ Linux 工作区 dbi             │
│ · 运行态 10.7.1.26    │   │ 10.200.1.240                 │
│ · U-Boot 10.7.1.200   │   │ · SDK/工具链/编译             │
│ · Linux 4.9.37        │   │ · /home/wuandong/tftpboot     │
└──────────────────────┘   │ · ai-workbench（技能与工程）   │
                           └──────────────────────────────┘
```

关键设计：**QSerial 在 Windows，CodeBuddy 通过 Remote SSH 连到 Linux 工作区，但仍以 SSE 方式访问 Windows 上的 QSerial MCP**（因此 QSerial 的监听地址必须是非 127.0.0.1，并启用 Token）。

---

## 3. 组件与版本清单

| 组件 | 版本 / 标识 | 安装或配置位置 | 状态 |
|---|---|---|---|
| QSerial（应用） | 5.9.3（app.asar 内版本号） | `C:\Users\0924\AppData\Local\Programs\QSerial\` | 运行中，4 个进程 |
| QSerial 运行时 | Electron 35.7.5 | 同上（`QSerial.exe` 元数据） | — |
| qserial-mcp | 0.1.0，协议 2025-03-26 | QSerial 内置，`http://0.0.0.0:9800` | 在线，握手成功 |
| MCP 能力面 | 47 tools / 10 resources / 6 prompts / sampling | 见第 5 节 | 在线 |
| CodeBuddy CN（本机 IDE） | 1.106.1（产品版本 4.12.4，commit 62ef180） | `C:\Users\0924\AppData\Local\Programs\CodeBuddy CN\` | 运行中 |
| CodeBuddy（Linux 侧 CLI/服务） | 使用 `~/.codebuddy` 配置 | Linux `10.200.1.240:/home/wuandong/.codebuddy` | 在线（SSH 可连） |
| TFTP Server | PyInstaller 打包 exe，GUI 版 | Windows，配置 `%APPDATA%\TFTPServer\config.ini` | 4 实例，2 个占用 UDP 69（异常，见第 8 节） |
| 工作台工程 | `ai-workbench` | `10.200.1.240:/home/wuandong/work/ai-workbench` | 已部署 |

---

## 4. 关键配置现状

### 4.1 QSerial 主配置

文件：`C:\Users\0924\AppData\Roaming\QSerial\config.json`

```json
{
  "serial": {
    "defaultBaudRate": 9600,
    "autoReconnect": true,
    "reconnectInterval": 3000,
    "reconnectAttempts": 5
  },
  "mcp": {
    "enabled": true,
    "port": 9800,
    "listenAddress": "0.0.0.0",
    "authPassword": ""
  }
}
```

说明：

- `listenAddress` 已从早期的 `127.0.0.1` 改为 `0.0.0.0`。这是让 Linux 侧 CodeBuddy 能访问 Windows 上 MCP 的必要条件。
- `authPassword` 为空，但监听非本机时 QSerial 会自动生成 Token，并以 `?token=` / `Authorization: Bearer` 两种方式校验。未带 Token 访问 `/sse` 返回 **401**（已实测）。
- MCP Server **不是随应用自动启动**（`autoStart` 默认 false），当前是手动启动后保持运行。

### 4.2 CodeBuddy 侧 MCP 注册（Linux）

文件：`/home/wuandong/.codebuddy/mcp.json`

```json
{
  "mcpServers": {
    "qserial": {
      "type": "sse",
      "url": "http://10.240.107.104:9800/sse?token=<TOKEN>"
    }
  }
}
```

- Token 明文存放在该文件中（本文档不展开具体值，位置已标注）。
- 同文件还注册了 `GitLab`（stdio / npx）和已禁用的 `rea`。
- 配置文件有多个时间戳备份（`mcp.json.bak.*`），说明经过多轮调整，最近一次变更为 2026-11-18 14:30。

### 4.3 TFTP 服务

文件：`C:\Users\0924\AppData\Roaming\TFTPServer\config.ini`

```json
{
  "root_dir": "\\\\10.200.1.240\\wuandong\\tftpboot",
  "port": 69
}
```

- TFTP 根目录不放在 Windows 本地，而是直接挂 Linux 的 Samba 共享，固件只需放到 Linux 一次。
- Linux 侧对应目录：`/home/wuandong/tftpboot`，可写（已实测 `WRITABLE`）。

### 4.4 CodeBuddy 工作台（自主调试的「大脑」）

路径：`/home/wuandong/work/ai-workbench`

- `CODEBUDDY.md`：启用 **superpowers-zh** 技能框架（21 个通用 skills，覆盖 brainstorming、TDD、systematic-debugging、verification-before-completion 等）。
- `.codebuddy/skills/`：除通用技能外，有一套自研 BSP 技能：

| 技能 | 版本 | 作用 |
|---|---|---|
| `bsp-auto-debug` | 0.2.0 | 串口 + PC TFTP 远程烧录：环境自检 → tftpboot → sf erase/write → 回读 cmp 校验 |
| `bsp-auto-media` | 0.3.0 | 媒体出流自动联调：编译烧录内核 → 配网 → 下发 sample → 跑流 → 判据 → VLC 四路同显 → 改码重跑 |
| `bsp-busybox` | 0.1.0 | BusyBox / 板端工具链相关处理 |
| `bsp-strnio` | 1.2.0 | Strnio 驱动相关 |
| `sdk-analysis` | — | SDK 工程拆解分析 |

- `bsp-auto-media/references/deployment-com7.md` 是该闭环最完整的现场手册（拓扑、固定参数、七步流程、判据、排障、红线）。
- `auto-CI/`、`auto-sdk/` 是另一条线（固件自动构建平台 / SDK 导入），与串口闭环并列，不是本文核心。

---

## 5. 实时状态核查结果（2026-11-18）

### 5.1 服务与端口

| 检查项 | 实测结果 | 判定 |
|---|---|---|
| QSerial 进程 | 4 个 `QSerial.exe`，PID 27532 等，启动于 2026-11-12 09:30 | 正常 |
| MCP 监听 | `0.0.0.0:9800`（PID 27532） | 正常 |
| 无 Token 访问 `/sse` | HTTP 401 | 正常（鉴权生效） |
| `initialize` 握手 | 200，`serverInfo: qserial-mcp 0.1.0` | 正常 |
| `tools/list` | 47 个工具 | 正常 |
| `resources/list` | 10 个资源 | 正常 |
| `prompts/list` | 6 个提示模板 | 正常 |
| Linux → Windows MCP | `curl http://10.240.107.104:9800/sse` 返回 **200** | 正常 |
| TFTP UDP 69 | 有监听，但由 **2 个 PID（28148、37896）** 同时占用 | 需关注 |

### 5.2 当前连接（`conn.list`）

| 名称 | 类型 | 状态 | 备注 |
|---|---|---|---|
| 串口 COM7 | serial | connected | 115200 / 8N1 / 无流控，缓冲区为空，`conn.analyze.state = idle` |
| SSH wuandong@10.200.1.240 | ssh | connected | Linux 工作区通道 |
| VLC-Ctl | pty | connected | 用于在 Windows 拉起 VLC |
| VLC-Ctl（另一实例） | pty | error | 重复/失败的 PTY 残留 |
| Windows PowerShell | pty | error | 创建失败，未使用 |
| SSH wuandong@10.200.1.240（旧） | ssh | disconnected | 历史连接，可清理 |

> COM7 处于「已连接但无回显」状态：板卡可能未上电、未输出，或已被前台进程占住 tty。使用前先 `conn.data.clear` + 发 `\r` 验证提示符。

### 5.3 串口端口

| 端口 | 设备 | 用途 |
|---|---|---|
| COM7 | USB-SERIAL CH340（VID_1A86 / PID_7523） | 主用，接板卡 |
| COM10 | USB-SERIAL CH340 | 备用 |
| COM5/6/8/9、CNCA0/CNCB0 | com0com 虚拟串口对 | 本机回环测试用 |

### 5.4 TFTP 与固件目录

`/home/wuandong/tftpboot` 当前内容（节选）：

| 文件 | 大小 | 用途 |
|---|---|---|
| `vio4_1118` | 5,189,708 B | 四路出流 sample（当前版本） |
| `mcu_heart_close` | 291,316 B | 关 MCU 心跳，防 5 分钟自动复位 |
| `mcu.bin` | 45,556 B | MCU 固件 |
| `vlc_show.ps1` / `win_shot.ps1` | 4,036 / 1,853 B | 四路平铺播放 / 截图留证 |
| `vlc_4up_1118.png` | 2,646,245 B | 最近一次四路画面截图 |
| `watch_4up.bat`、`vlc_tile.ps1`、`esc.ps1` 等 | — | 辅助脚本 |

磁盘：根分区 15T，已用 13T，可用 1.3T（92%）。短期不影响，长期需关注。

### 5.5 板卡侧固定参数（来自现场手册实测）

| 项 | 值 |
|---|---|
| 串口 | COM7，115200 8N1 |
| Linux 提示符 | `[@Meari:root]#` / `[@Meari:tmp]#` |
| U-Boot 提示符 | `boot #`，`recovery` + 3 秒内回车，口令 `pps_password` |
| 板端运行 IP | `10.7.1.26/24`，网卡 `meari0`，MTU 1280 |
| U-Boot 网络 | `ipaddr=10.7.1.200`，`serverip=10.240.107.104`，`ethact=esp0` |
| kernel 分区 | 偏移 `0xA0000`，长度 `0x550000`（5,570,560 B） |
| RTSP | `rtsp://10.7.1.26:554/livestream/<0..3>` |

> 表中 `ethact=esp0` 就是第 7 节的 SDIO 转网络网卡：U-Boot 侧没有原生以太网控制器，`10.7.1.200` 是 ESP32（LAN8720）那条链路分配的地址。

---

## 6. 闭环工作流（Agent 视角）

### 6.1 通用回路

```text
CodeBuddy 读取 .codebuddy/skills/<skill>/SKILL.md
  → 通过 MCP 调用 conn.list / device.ports 确认通道
  → conn.data.clear + conn.data.write 验证串口回显
  → conn.data.send / conn.data.expect 执行板端命令
  → conn.data.read 取完整输出（send 可能截断）
  → 判据不通过 → 读日志 → SSH 改代码/重编 → TFTP 下发 → 重跑
  → app.screenshot / win_shot.ps1 留证
```

### 6.2 主线 A：固件远程烧录（`bsp-auto-debug`）

1. **环境自检**：串口可读写、板子 `printenv` 网络参数自洽、`ping` 通 PC 与 Linux、PC 能读 Samba、TFTP 69 在听、小文件 `tftpboot` 成功。
2. **固件就位**：`cp uImage /home/wuandong/tftpboot/`，记录 `md5`、字节数、`xxd` 头。
3. **U-Boot 下载**：`tftpboot 0x40000000 uImage`，以回报的 hex 作为写入长度。
4. **擦写**：`sf erase <分区偏移> <分区大小>` → `sf write 0x40000000 <偏移> <tftp hex>`。
5. **回读校验**：`sf read` + `cmp` + `md.b` 头 96 字节比对。
6. **报告**：文件/大小/md5/偏移/字节数/erase 与 write 回报/cmp 结论。

红线：`saveenv` 只固化已验通的网络参数；`boot` 分区绝不写；`sf write` 长度不手工换算。

> 该流程是「手工逐条 `sf` 命令」版本，适合首次点亮与回读校验。日常升级用第 7.6 节的 `upk` / `upf`，一条命令完成下载 + 擦写，底层落到同一套分区擦写逻辑。

### 6.3 主线 B：媒体出流联调（`bsp-auto-media`）

七步收敛，**收口标准是 PC 端 VLC 同时看到全部通道画面**：

| 步 | 动作 | 判据 |
|---|---|---|
| 0 | 确认平台参数 | 6 项齐全 |
| 1 | 编译并烧录内核（可跳过） | 大小 ≤ 分区 + 回读一致 + 重启后版本对得上 |
| 2 | 板端网络 | 有 IP + ping 通 PC + 有 tftp 客户端 |
| 3 | 下发 sample | 字节数一致 + 可执行 |
| 4 | 运行 sample | 进程存活、日志无 failed |
| 5 | 判出流 | `/tmp/stream_chn*` 逐路持续增长（主判据） |
| 6 | 改码重编重跑 | 回到 Step 3，不重烧内核 |
| 7 | PC 端四路同显 | 4 个 VLC 进程 + 板端 4 条 `:554 ESTAB` + 截图四格互异 |

实测基线：`sample_vio 12 1`，四路 640×480 @10fps，`/tmp/stream_chn0..3.h265` 各约 5.6 MB。

---

## 7. U-Boot 侧 SDIO 转网络（`esp0`）与网络升级

### 7.1 为什么要在 U-Boot 里做这件事

板卡 SoC 侧没有原生以太网：网络能力由「ESP32（SDIO 从机，`esp32_sdio2eth` 固件）+ LAN8720 PHY」提供，Linux 侧呈现为 `meari0`。而 U-Boot 2020.01 既没有 SDIO 协议栈，也没有对应网卡驱动，进 U-Boot 就「断网」，固件只能靠 SD 卡或串口搬运，现场/产线必须拆机取卡。

因此补了两层能力：

1. **SDIO 客户端栈**（`CONFIG_SDIO`）：CMD5/CMD3/CMD7 识别、CCCR/FBR 访问、R5 错误位解析、function enable、块大小协商、CMD52/CMD53 字节/块读写。
2. **ESP32 SDIO 网卡驱动**（`CONFIG_ESP32_SDIO_ETH`）：按厂商 `sdio2ethernet` 的私有 devlink 帧格式收发以太网帧，注册标准网卡 `esp0`。

有了 `esp0`，`ping` / `tftpboot` / `upk` 全部可用，U-Boot 内即具备**免拆机、免 SD 卡的网络升级**通道。

### 7.2 一个开关控制整条链路

| 项 | 内容 |
|---|---|
| 总开关 | `CONFIG_MEARI_SDIO_ETH`（`common/Kconfig`，默认 n） |
| 连带选中 | `NET` / `NETDEVICES` / `CMD_NET` / `CMD_PING` / `CMD_TFTPBOOT` / `SDIO` / `CMD_SDIO` / `ESP32_SDIO_ETH` |
| 体积优化 | `net/Kconfig` 中 `NET` 改为 `default n if TARGET_XMORCA && !MEARI_SDIO_ETH`，xmorca 不开该开关时连 NET 都不编 |
| 编译关系 | `drivers/mmc/Makefile` → `sdio.o`；`drivers/net/Makefile` → `obj-$(CONFIG_ESP32_SDIO_ETH) += esp32_sdio.o` |

关闭该开关的后果：`sdio` / `esp32net` 命令消失、`esp0` 不存在、`up*` 升级命令退回「只认 SD 卡」的旧行为（见 7.6 末段）。

### 7.3 代码分布

| 层 | 文件 | 作用 |
|---|---|---|
| 编译配置 | `common/Kconfig`（`MEARI_SDIO_ETH`）、`drivers/mmc/Kconfig`（`SDIO`）、`drivers/net/Kconfig`（`ESP32_SDIO_ETH`）、`cmd/Kconfig`（`CMD_SDIO`） | 开关与依赖 |
| 协议栈 | `include/sdio.h`、`drivers/mmc/sdio.c` | `sdio_probe()` / `sdio_rw_direct()` / `sdio_rw_buffer()`、CCCR·FBR、块大小与 function enable、PIO/延时/时钟参数 |
| 调试命令 | `cmd/sdio.c` | `sdio` 子命令：probe / info / cccr / rd / wr / esp / esptx / pio / regs / cmd / reset / delay / clock |
| 网卡驱动 | `drivers/net/esp32_sdio.c` | devlink 帧、反向环收发、TOKEN/PKT_LEN 流控、BOOTINFO/ETH_START、注册 `esp0`、`esp32net` 命令 |
| 板级挂钩 | `lotus/machine/xmorca/board.c` | `board_mmc_init()` 注册 SDIO0 端口并记录 `esp32_sdio_mmc_dev`；`board_eth_init()` 调 `esp32_sdio_initialize()` |
| 默认网络参数 | `include/configs/xmorca.h` | `CONFIG_ESP32_SDIO_{IPADDR,NETMASK,GATEWAYIP,SERVERIP}` |
| 网络升级 | `cmd/cmd_meari_smb.c` | `net_down_file()` / `net_is_ready()` / `pps_up_parse()` / 各 `up*` 命令 |

### 7.4 协议与实现要点（排障必看）

- **帧头 12 字节**（小端）：`magic`（host→slave `0x5a5a`，slave→host `0x6a6a`）、`type`（1 命令 / 2 以太网帧 / 3 链路自检）、`ifidx|flags`、`length`（**含头**总长，4 字节对齐）、`cookie`、`pack_num`、`pack_tm`。
- **反向环**：function 1 的 128 KiB 窗口，数据从 `0x1f800` 向前增长（第 N 字节位于 `0x1f800 - 剩余长度`）。
- **流控靠两个从机寄存器**：`PKT_LEN(0x60)` 低 20 位＝从机累计推送字节数（模 `0x100000`，与本地游标之差即待收长度）；`TOKEN_RDATA(0x44)` bit27:16＝空闲 512 B 缓冲数（作 TX 信用，模 `0x1000`）。
- **中断**：`INT_ST(0x58)` / `INT_CLR(0xd4)`，bit23 为 `RX_NEW_PACKET`。初始化时必须整片清一次，否则残留标志会让从机不再推包（现象：能发不能收）。
- **命令通道是必需的**：`ETH_START` 不成功，从机不会调用 `esp_eth_start()`，PHY 一直 down。首次给 5 s 超时（从机内部在启 PHY），失败再补发一次；`BOOTINFO` 返回固件版本 / MAC / link 状态。
- **MAC 只能用从机给的**：ESP32 是总线上唯一 station，驱动 init 时用 `BOOTINFO` 的 MAC 覆盖 `ethaddr`（`eth_env_set_enetaddr_by_index("eth", 0, …)`）。手写 `ethaddr` 会被从机 MAC 过滤丢单播，现象是 TX 正常、ARP 永远解析不了。
- **PIO 默认开**：ESP32 从机不支持 SDMA/ADMA 的非 512 字节传输，`sdio_probe()` 会要求主机走 CPU/BUFFER 口；`sdio pio on|off` 只影响下一次 probe。
- **上电延时与时钟**：首次 CMD5 前默认等约 600 ms（`sdio delay <ms>` 可调）；选卡后时钟可 `sdio clock <hz>` 调，用于信号完整性救火。
- **`eth_halt` 故意空实现**：U-Boot 每条网络命令结束都会 halt，真停链路就得重跑 SDIO 初始化（从机扛不住主机 reset），所以链路始终保活。

### 7.5 手动使用方式

```text
mmc list                        # 先确认 SDIO 端口是 mmc0 还是 mmc1
sdio probe <dev> 1 512          # func1 / 512B；不带参数等价于 0 1 512
sdio info                       # RCA / OCR / function / blksz / pio
sdio esp                        # ESP32 从机状态寄存器
sdio esptx                      # 塞一帧 ARP，看 TOKEN 是否被消费（判断从机是否在工作）
sdio regs                       # 主机控制器寄存器
esp32net                        # esp0 链路状态 + 环形缓冲游标
esp32net init                   # 重发 ETH_START

setenv ipaddr 10.7.1.200
setenv serverip 10.240.107.104
ping 10.240.107.104
tftpboot 0x40000000 uImage
```

**设备号**：SDIO0 端口的 mmc 号由 `board_mmc_init()` 决定——eMMC 启动时 eMMC 占 0、SDIO 是 1；SPI Flash 启动时 SDIO 可能就是 0。以 `mmc list` 为准。

**环境变量优先级**：`ipaddr / netmask / gatewayip / serverip` 与 `ethprime=esp0` 只在 env 未设置时由驱动写入默认值，`saveenv` 过的值永远优先。

### 7.6 网络升级命令（`up*`）

`cmd/cmd_meari_smb.c` 把所有分区升级命令统一成同一套语法：

```text
<cmd>                                    # 自动选路：网络可用走 tftp，否则 SD 卡
<cmd> net                                # 强制 tftp
<cmd> sd                                 # 强制 SD 卡
<cmd> [net|sd] [filename] [serverip]     # 指定文件名 / 临时服务器地址（只写内存 env）
```

| 命令 | 默认文件名 | 目标分区 | 说明 |
|---|---|---|---|
| `upa` | `app.img` | app | 应用镜像 |
| `upk` | `uImage` | kernel | 内核 |
| `upe` | `encrypt.bin` | enc | 加密镜像 |
| `upb` | `u-boot.bin` | u-boot | 升级 U-Boot 自身（掉电风险高，生产优先进整包） |
| `upc` | `config.img` | cfg | 配置分区 |
| `upm` | `mcu.bin` | mcu | MCU 固件 |
| `ups` | `sysflg.bin` | sysflg | 系统标志 |
| `upf` | `upgrade.bin` | kernel + app（整包） | `digicap_unpack()` 解包后逐项写入，完成后自动 `reset` |

实现细节（决定失败时怎么判）：

- 网络分支走 `net_down_file()` → 内部执行 `tftpboot`，**不受** `uartdown` 的 `downStyle` 影响；下载地址固定 `DEFAULT_LOAD_ADDR = 0x41000000`（与 6.2 手工流程的 `0x40000000` 不同，别混）。
- 选路判据 `net_is_ready()`：`serverip` 非空 **且** `ping` 通。ICMP 被屏蔽的网段会被误判为不可用，此时用 `upk net` 强制走网络。
- `AUTO` 模式网络下载失败会**回落到 SD 卡**（此刻 flash 还没擦，安全）；`net` 模式失败直接返回。
- 分区级命令只做两项校验：`size <= 分区大小`、可选 `check()` 回调——实际都传 NULL，**不校验镜像头**，文件名与内容要自己保证；`upf` 走 `digicap_unpack()`，解包失败即中止。
- 擦写复用 `erase_part()`（64 KiB 分块）+ `write_part()`，与 6.2 手工流程同一套逻辑。

典型用法：

```text
upk net uImage 10.240.107.104          # 只换内核
upf net upgrade.bin 10.240.107.104     # 整包升级（kernel + app），完成后自动复位
upa sd                                 # 断网时从 SD 卡取 app.img
```

未开 `CONFIG_MEARI_SDIO_ETH` 时：命令不接受任何参数，走 `pps_down_file()`，由 `uartdown`（`0:tftp 1:uart 2:mmc`，默认 mmc）决定来源，行为与加网络支持前完全一致。

### 7.7 与自动调试闭环的关系

- 烧录主线（6.2）从「一条条 `sf` 命令」升级为「`upk` / `upf` 一条命令」，但**判据不变**：下载字节数 = 文件大小、`size <= 分区`、重启后版本输出对得上。
- 首次点亮、改分区表、需要逐字节回读比对时，仍用 6.2 的手工 `sf erase/write/read + cmp` 流程。
- Agent 侧推荐顺序：`ping`（确认 `esp0` 通）→ `esp32net`（确认 link up）→ `upk net <file> <serverip>` → 复位后校验版本。TFTP 根目录仍复用 `/home/wuandong/tftpboot`（4.3 节），不需要第二套服务。

### 7.8 排障对照

| 现象 | 原因 | 处理 |
|---|---|---|
| `esp: SDIO slot not registered by the board` | `board_mmc_init()` 没注册 SDIO0 端口（开关未开，或启动介质分支没走到） | 确认 `CONFIG_MEARI_SDIO_ETH` 与 `get_boot_media()` 结果 |
| `esp: sdio probe of mmcN failed` | 从机未就绪 / 上电延时不足 / 时钟过高 / 需要 PIO | `sdio delay 800`、`sdio clock 400000`、`sdio pio on` 后重试；仍失败用 `sdio cmd 5 0` 看有无 R4 |
| `esp: link down after ... ms (cable/PHY?)` | 网线未接、ESP32 固件没跑、PHY 供电（GPIO5）没起来 | 查网线/指示灯/`BOOTINFO` 打印的固件版本 |
| TX 有流量但 `ping` / `tftp` 不通 | MAC 用错，从机 MAC 过滤丢单播 | 不手写 `ethaddr`，让它取 `BOOTINFO` 值；必要时删除该 env 变量后重启 |
| `network is not ready (serverip not set or ping failed)` | `serverip` 未设或 ICMP 被屏蔽 | `upk net <file> <serverip>` 强制走网络 |
| `tftpboot` 卡住/反复重传 | serverip 网段不对、TFTP 69 多实例（第 8 节）、tftpboot 目录里没这个文件 | 核对 `ipaddr` 与服务器同网段，清理多余 TFTP 实例 |
| `sdio esptx` 后 TOKEN 不变 | 从机没消费环缓冲 | 检查从机固件、`INT_CLR` 是否清干净、块大小是否 512 |
| `upk` 报 `Bad size!` | 镜像大于分区 | 换镜像或调整分区，不要强写 |

---

## 8. 风险与待处理项

| 优先级 | 问题 | 影响 | 建议 |
|---|---|---|---|
| 高 | MCP Token 明文写在 Linux `~/.codebuddy/mcp.json`，且出现在 URL 查询串中 | 同网段可抓包/读文件复用 | 改用 `Authorization: Bearer` 头；定期轮换；文件权限收紧到 600 |
| 高 | MCP 监听 `0.0.0.0:9800` | 局域网内暴露攻击面 | 若无需跨机访问改回 `127.0.0.1`；否则在 Windows 防火墙只放行 `10.200.1.240`/指定网段 |
| 中 | TFTP 有 4 个进程、2 个同时监听 UDP 69 | 多实例抢端口，易出现「传了旧文件」「时好时坏」 | 保留 1 个实例，其余 `Stop-Process` 后重启；GUI 启动后确认只点一次「开始」 |
| 中 | COM7 已连接但缓冲为空、状态 idle | 无法判断板子是否在位 | 用 `conn.data.clear` → `write("\r")` → `read` 验证提示符；无回显再查供电/波特率/占用 |
| 中 | MCP Server 非自动启动（`autoStart=false`） | 重启电脑后 Agent 直接不可用 | 在 QSerial 设置中评估开启自启，或纳入开机脚本 |
| 低 | 2 个 PTY 连接处于 error（Windows PowerShell、VLC-Ctl 重复实例） | 连接列表噪声，可能误选 | 删除失败连接，保留唯一可用的 VLC-Ctl |
| 低 | Linux 根分区使用率 92% | 大镜像/日志堆积风险 | 定期清理 `tftpboot` 旧镜像与日志 |
| 低 | 旧 SSH 连接 disconnected 残留 | 列表噪声 | 清理 |

---

## 9. 日常启动与健康检查

### 9.1 启动顺序

1. 启动 QSerial，打开目标串口（COM7，115200 8N1）。
2. 在 QSerial「设置 → MCP」中确认服务为「运行中」、监听 `0.0.0.0:9800`、Token 已生成。
3. 启动 TFTPServer（只保留一个实例），确认 UDP 69 在听。
4. 启动 CodeBuddy（Remote SSH 到 `10.200.1.240`，工作区 `ai-workbench`）。
5. 在 CodeBuddy 中确认 `qserial` MCP 已连接。

### 9.2 一条命令级健康检查

Windows（PowerShell）：

```powershell
# MCP 端口
Get-NetTCPConnection -State Listen -LocalPort 9800 | Select-Object LocalAddress,LocalPort,OwningProcess
# MCP 握手（替换 <TOKEN>）
curl.exe -s -X POST http://127.0.0.1:9800/mcp `
  -H "Content-Type: application/json" `
  -H "Accept: application/json, text/event-stream" `
  -H "Authorization: Bearer <TOKEN>" `
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"probe","version":"1.0"}}}'
# TFTP
Get-NetUDPEndpoint -LocalPort 69 | Select-Object LocalAddress,LocalPort,OwningProcess
```

Linux（`10.200.1.240`）：

```bash
curl -s -m 5 -o /dev/null -w '%{http_code}\n' 'http://10.240.107.104:9800/sse?token=<TOKEN>'   # 期望 200
ls -ld /home/wuandong/tftpboot && test -w /home/wuandong/tftpboot && echo WRITABLE
df -h /home/wuandong/tftpboot | tail -1
```

板端（经 MCP）：

```text
conn.data.clear(<COM7 id>)
conn.data.write(<COM7 id>, "\r", response_timeout_ms=1500)   # 期望 [@Meari:tmp]#
conn.data.read(<COM7 id>, consume=false)
conn.analyze.state(<COM7 id>)                                # 期望 shell
```

### 9.3 排障入口

- 串口烧录与网络：`bsp-auto-debug/references/{environment-check,network-fix,uboot-flash,tftp-server}.md`
- U-Boot SDIO 转网络 / `up*` 网络升级：本文第 7 节（协议、命令、排障对照）
- 出流与画面：`bsp-auto-media/references/{platform-goke-gk7206,deployment-com7,vlc-display}.md`
- 通用调试纪律：superpowers 的 `systematic-debugging`、`verification-before-completion`

---

## 10. 关键路径与端口速查

| 类别 | 值 |
|---|---|
| MCP 端点 | `http://10.240.107.104:9800/sse?token=<TOKEN>`（SSE）；`POST /mcp`（streamable-http） |
| QSerial 配置 | `C:\Users\0924\AppData\Roaming\QSerial\config.json` |
| QSerial 安装 | `C:\Users\0924\AppData\Local\Programs\QSerial\` |
| CodeBuddy MCP 配置 | `10.200.1.240:/home/wuandong/.codebuddy/mcp.json` |
| 工作台 | `10.200.1.240:/home/wuandong/work/ai-workbench` |
| TFTP 根 | Linux `/home/wuandong/tftpboot` ＝ Windows `\\10.200.1.240\wuandong\tftpboot` |
| TFTP 服务 | Windows `10.240.107.104` UDP 69 |
| Linux 工作区 | `10.200.1.240`（用户 `wuandong`，SSH key 已配置） |
| 板卡 | 运行 `10.7.1.26`（meari0）；U-Boot `10.7.1.200`；串口 COM7 |
| RTSP | `rtsp://10.7.1.26:554/livestream/0..3` |
| MCP 工具面 | 47 tools / 10 resources / 6 prompts |
| U-Boot 网口 | `esp0`（SDIO func1 → ESP32 → LAN8720），MAC 由 ESP32 `BOOTINFO` 提供 |
| U-Boot 网络升级 | `upa/upk/upf/upb/upc/upm/ups/upe [net\|sd] [file] [serverip]` |
| 升级下载地址 | `0x41000000`（`DEFAULT_LOAD_ADDR`，`up*` 内部使用；手工 `tftpboot` 常用 `0x40000000`） |
