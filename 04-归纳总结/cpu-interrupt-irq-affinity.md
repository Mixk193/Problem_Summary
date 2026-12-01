# CPU 中断与中断绑核（IRQ Affinity）操作手册

> 适用环境：Linux（x86_64 / ARM64）。操作示例基于 8 核服务器 + 4 队列网卡 `eth0`。

## 目录

- [1. CPU 中断基础](#1-cpu-中断基础)
  - [1.1 中断的分类](#11-中断的分类)
  - [1.2 处理链路](#12-处理链路)
  - [1.3 上半部与下半部](#13-上半部与下半部)
- [2. 中断亲和性（中断绑核 / 换绑）](#2-中断亲和性中断绑核--换绑)
  - [2.1 概念](#21-概念)
  - [2.2 查看与修改接口](#22-查看与修改接口)
  - [2.3 多队列前提](#23-多队列前提)
- [3. 典型换绑场景](#3-典型换绑场景)
- [4. 完整操作示例](#4-完整操作示例)
  - [4.1 确认问题](#41-确认问题)
  - [4.2 定位中断号](#42-定位中断号)
  - [4.3 确认队列数与 NUMA](#43-确认队列数与-numa)
  - [4.4 停掉 irqbalance](#44-停掉-irqbalance)
  - [4.5 逐个绑核](#45-逐个绑核)
  - [4.6 验证](#46-验证)
  - [4.7 持久化](#47-持久化)
  - [4.8 回滚](#48-回滚)
- [5. 常见坑](#5-常见坑)
- [6. 速查表](#6-速查表)

---

## 1. CPU 中断基础

中断可以拆成两个层面理解：

1. **中断是怎么被 CPU 接住并处理的**——硬件通知、中断控制器、ISR、上半部 / 下半部；
2. **中断该由哪个核来接**——中断亲和性（IRQ affinity），也就是常说的“中断绑核 / 中断换绑”。

### 1.1 中断的分类

| 类型 | 触发来源 | 特点 |
|---|---|---|
| 硬件中断（外部中断） | 网卡、磁盘、定时器等外设，经中断线或 MSI-X 消息 | 可屏蔽、异步，与当前指令无关 |
| 异常 / 软件中断 | 缺页、除零、`int 0x80` 等指令 | 同步，由当前指令直接触发 |
| IPI（核间中断） | CPU 与 CPU 之间 | 用于调度唤醒、TLB shootdown 等 |
| NMI（不可屏蔽中断） | 硬件错误、看门狗 | 不可屏蔽，用于致命错误与死锁检测 |

### 1.2 处理链路

外部设备并不会直接“调用”CPU，而是先经过中断控制器。x86 上传统路径是 IOAPIC/LAPIC，现代设备普遍使用 MSI-X 直接向目标核的 LAPIC 写入消息，从而跳过 IOAPIC。

```
硬件设备 ──► 中断控制器 ──► CPU 核 ──► 上半部 ISR ──► 下半部
网卡/磁盘     IOAPIC/MSI-X    IDT 查表     关中断、快速应答   软中断/工作队列
```

CPU 收到中断后：保存现场 → 按 IDT（ARM64 为 VBAR）跳到中断服务程序 → 执行上半部 → 应答中断 → 返回；耗时工作被推迟到下半部异步执行。

### 1.3 上半部与下半部

上半部运行在**中断上下文**，条件苛刻：

- 不能睡眠、不能主动让出 CPU；
- 不能持有会阻塞的锁；
- 执行时间越短越好，否则丢中断、抬高延迟。

因此网卡收包、块设备 I/O 完成等重活都被推迟到下半部：

- `softirq`（如网络收包的 `NET_RX`）、`ksoftirqd` 内核线程；
- `tasklet`、`workqueue`；
- 线程化中断（threaded IRQ）。

这部分开销最终仍然落在**某个具体的 CPU 核**上——这正是后面绑核要解决的问题。

---

## 2. 中断亲和性（中断绑核 / 换绑）

### 2.1 概念

每个中断源在内核中都有一个**亲和性掩码（IRQ affinity）**，决定“哪些 CPU 允许处理这个中断”。

默认由 `irqbalance` 服务动态分配。线上常见现象：所有网卡中断都堆在 CPU0，`top` 中只有一个核的 `si`（软中断）接近 100%，其他核基本空闲。

“中断换绑”即重新设置某个 IRQ 的亲和性，把中断处理迁移到另一个（或另一组）CPU 核上。

### 2.2 查看与修改接口

| 路径 | 说明 |
|---|---|
| `/proc/interrupts` | 每个 IRQ 在各 CPU 上的累计计数 |
| `/proc/irq/<N>/smp_affinity` | 十六进制位掩码（bit 0 = CPU0） |
| `/proc/irq/<N>/smp_affinity_list` | CPU 列表，十进制写法 |
| `/sys/class/net/<if>/device/msi_irqs/` | 网卡 MSI-X 中断号列表 |

两种写法的对应关系：

| 目标 CPU | `smp_affinity`（hex 掩码） | `smp_affinity_list`（CPU 列表） |
|---|---|---|
| CPU0 | `1` | `0` |
| CPU1 | `2` | `1` |
| CPU2 | `4` | `2` |
| CPU4 | `10` | `4` |
| CPU0 + CPU1 | `3` | `0-1` |

> 最容易踩的坑：`echo 10 > smp_affinity` 表示 **CPU4**（十六进制 0x10），
> 而 `echo 10 > smp_affinity_list` 表示 **CPU10**。

### 2.3 多队列前提

“换绑有效”的前提是网卡支持**多队列**：每个 RX 队列对应一个独立的 MSI-X 中断，才能做到“一队列一核”。

```bash
ethtool -l eth0                  # 查看当前队列数 / 最大值
ethtool -L eth0 combined 8       # 把合并队列数调到 8（不超过最大值）
```

如果硬件只有单队列，只能在软件层用 RPS/RFS 把软中断再分发到其他核。

---

## 3. 典型换绑场景

- **CPU0 被打爆**：把网卡、NVMe 的中断从 CPU0 挪走，CPU0 留给系统时钟和调度。
- **降低延迟抖动**：让业务核不收中断（`isolcpus`、cgroup cpuset 隔离），或反过来给中断分配专用核。
- **NUMA 局部性**：绑到与网卡同 socket 的核，避免跨 NUMA 访存。
- **虚拟化 / 设备直通**：VFIO 直通时把设备中断绑到持有对应 vCPU 的物理核，并与 vCPU 绑核、irqfd 配合。
- **Windows 侧**：设备管理器 → 设备属性 → 资源 → “中断亲和性”（需设备工作在 MSI 模式）；网卡另有 RSS 队列。
- **故障迁移**：某个核下线或过热前，把中断临时迁到其他核。

---

## 4. 完整操作示例

**环境假设**

- 8 核服务器（CPU0–CPU7），全部位于 NUMA node 0；
- 网卡 `eth0` 有 4 个收发队列，对应 4 个 MSI-X 中断；
- 现状：4 个中断全部落在 CPU0，`si` 打满；
- 目标：队列 0–3 分别绑到 CPU1–CPU4；CPU0 留作 housekeeping，CPU5–7 给业务。

### 4.1 确认问题

```bash
mpstat -P ALL 1 3
# 或 top 里按 1 展开多核，看 CPU0 的 si 是否接近 100%
```

### 4.2 定位中断号

```bash
$ grep -E 'eth0' /proc/interrupts
           CPU0       CPU1       CPU2  ...  CPU7
 124:  18273645          0          0  ...     0  PCI-MSI 2621440-edge  eth0-TxRx-0
 125:  17920113          0          0  ...     0  PCI-MSI 2621441-edge  eth0-TxRx-1
 126:  18330021          0          0  ...     0  PCI-MSI 2621442-edge  eth0-TxRx-2
 127:  18099988          0          0  ...     0  PCI-MSI 2621443-edge  eth0-TxRx-3

$ cat /proc/irq/124/smp_affinity_list
0
```

四个队列的中断号是 124–127，亲和性均为 `0`，证实“所有中断都只在 CPU0 上处理”。

### 4.3 确认队列数与 NUMA

```bash
$ ethtool -l eth0
Current hardware settings:
Combined:  4          # 有 4 个队列，正好对应 4 个中断

$ cat /sys/class/net/eth0/device/numa_node
0                      # 网卡位于 NUMA node 0
$ lscpu | grep -i numa
NUMA node0 CPU(s): 0-7 # 8 核都在 node0，无需跨节点取舍
```

### 4.4 停掉 irqbalance

```bash
systemctl stop irqbalance
systemctl disable irqbalance
```

如果必须保留 irqbalance，可把它配置成跳过这几个中断。RHEL 系编辑 `/etc/sysconfig/irqbalance`：

```bash
IRQBALANCE_BANNED_INTERRUPTS="124 125 126 127"
```

### 4.5 逐个绑核

```bash
echo 1 > /proc/irq/124/smp_affinity_list   # eth0-TxRx-0 → CPU1
echo 2 > /proc/irq/125/smp_affinity_list   # eth0-TxRx-1 → CPU2
echo 3 > /proc/irq/126/smp_affinity_list   # eth0-TxRx-2 → CPU3
echo 4 > /proc/irq/127/smp_affinity_list   # eth0-TxRx-3 → CPU4
```

等价的位掩码写法：CPU1 → `echo 2`，CPU4 → `echo 10`（均为十六进制）。

### 4.6 验证

```bash
cat /proc/irq/125/smp_affinity_list
# 期望输出：2
```

另开终端压流量，再看计数往哪个核增长。**注意：历史计数不会迁移，只看增量分布。**

```bash
iperf3 -c 10.0.0.20 -t 30 -P 4             # 终端 A
watch -n1 "grep eth0 /proc/interrupts"     # 终端 B
```

期望结果：

```
 124:  18273645   1523450          0          0  ...  eth0-TxRx-0   # CPU1 在涨
 125:  17920113         0    1498823          0  ...  eth0-TxRx-1   # CPU2 在涨
 126:  18330021         0          0    1511220  ...  eth0-TxRx-2   # CPU3 在涨
 127:  18099988         0          0          0  ...  eth0-TxRx-3   # CPU4 在涨
```

```bash
mpstat -P ALL 1
# 确认 CPU0 的 %soft 回落、CPU1–4 的 %soft 各自上升
```

### 4.7 持久化

中断号会随重启、换卡变化，不能写死。建议用脚本按设备名动态查号，并由 systemd 在启动后执行。

```bash
cat > /usr/local/sbin/eth0-irq-affinity.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
iface=eth0
cpus=(1 2 3 4)
mapfile -t irqs < <(grep -oP "^\s*\d+(?=:.*${iface}-TxRx)" /proc/interrupts | tr -d ' ')
for i in "${!irqs[@]}"; do
  [ "$i" -lt "${#cpus[@]}" ] || break
  echo "${cpus[$i]}" > "/proc/irq/${irqs[$i]}/smp_affinity_list"
done
EOF
chmod +x /usr/local/sbin/eth0-irq-affinity.sh
```

```bash
cat > /etc/systemd/system/eth0-irq-affinity.service <<'EOF'
[Unit]
Description=Pin eth0 RX queue IRQs to dedicated CPUs
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/eth0-irq-affinity.sh

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now eth0-irq-affinity.service
```

脚本按 `/proc/interrupts` 中的 `eth0-TxRx-N` 名字动态查号，中断号变化后仍能重新对上。

### 4.8 回滚

```bash
echo 1-7 > /proc/irq/124/smp_affinity_list   # 放开给多个核
systemctl start irqbalance                    # 交还自动均衡
```

---

## 5. 常见坑

| 现象 | 原因 | 处理 |
|---|---|---|
| 改了 `smp_affinity` 过一会儿又变回去 | irqbalance 在自动均衡 | 停掉 irqbalance，或用 `--banirq` / `IRQBALANCE_BANNED_INTERRUPTS` 排除 |
| 绑完流量仍集中在原核 | 看的是累计计数，历史值不会迁移 | 只看增量，用 `watch` 动态观察 |
| 绑定后性能没有提升，仍有单核软中断饱和 | 瓶颈在软中断层（`ksoftirqd` / RPS）而非硬件 IRQ | 配合调整 RPS（`rps_cpus`）和业务线程亲和性 |
| 重启后配置失效 | IRQ 号变化 / 脚本未随开机执行 | 按设备名动态查号并做成 systemd 服务 |
| 容器内无法修改 | `/proc/irq` 在容器内不可见 | 在宿主机上做绑核 |
| 写入掩码后绑到了奇怪的核 | 混淆 hex 掩码与 CPU 列表 | `echo 10 > smp_affinity` = CPU4；`> smp_affinity_list` = CPU10 |
| 所有中断绑到一个核 | 相当于复制了 CPU0 的问题 | 至少留一个 housekeeping 核给系统中断与调度 |

---

## 6. 速查表

```bash
# 查看
grep eth0 /proc/interrupts
cat /proc/irq/<N>/smp_affinity_list
ethtool -l eth0
cat /sys/class/net/eth0/device/numa_node

# 修改
systemctl stop irqbalance
echo <cpu> > /proc/irq/<N>/smp_affinity_list
echo <hex> > /proc/irq/<N>/smp_affinity

# 验证
watch -n1 "grep eth0 /proc/interrupts"
mpstat -P ALL 1

# 队列调整
ethtool -L eth0 combined <N>
```

| 中断软件路径 | 说明 |
|---|---|
| softirq / `ksoftirqd/N` | 软中断，网络收包（NET_RX）等 |
| tasklet | 轻量延迟处理，不能睡眠 |
| workqueue | 进程上下文，可以睡眠 |
| threaded IRQ | 中断线程化，按调度器优先级运行 |

**一句话总结**：中断是硬件向 CPU 发出的通知，中断亲和性决定这个通知发给哪个核，换绑就是把通知改到另一个核上——目的通常是消除单核软中断瓶颈、降低延迟抖动或改善 NUMA 局部性。
