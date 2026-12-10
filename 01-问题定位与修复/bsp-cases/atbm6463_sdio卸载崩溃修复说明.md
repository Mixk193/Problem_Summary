# atbm6463 SDIO 驱动「卸载时内核 panic」修复说明

> 涉及文件：`hal_apollo/apollo_sdio.c`（唯一改动文件）
> 内核：Linux 4.9.37（xmorca / xm7206v11a / panocore，SDIO WiFi 挂在 mmc1）

---

## 1. 现场现象

### 1.1 日志时序（摘录）

| 时间(jiffies) | 事件 |
|---|---|
| 657.0~657.3 | 应用执行 `Reset_Wifi`：把 SDIO 引脚复用切成 GPIO，WiFi 模组下电 |
| 659.13 | 应用 `rmmod_wifi` → `rmmod atbm6463_wifi_sdio`，驱动开始卸载 |
| 659.2 | `atbm_sdio_disconnect` → `atbm_unregister_common.++` → `atbm_stop`（此后卡在 SDIO 访问上） |
| 667.61 | `mmc1: Timeout waiting for hardware interrupt`，SDHCI 寄存器 dump，`ADMA Err: 0x00000060`（data CRC + end-bit） |
| 667.7~672.3 | 刷屏：`atbm_reg_read_unlock` / `atbm_cmd52_abort,1029 ret -110` / `WARNING ... bh_sdio.c:882`、`:857`、`:194`，每秒约 10 次栈回溯 |
| 672.29 | `atbm_sdio_rx_thread:exit` |
| 672.31 | `atbm_sdio_xmit_deinit` → `atbm_sdio_tx_thread:exit` |
| 672.33 | `atbm_sdio_rev_deinit` |
| 672.33 | `Unable to handle kernel NULL pointer dereference at virtual address 00000000` |
| 672.38 | `kernel BUG at mm/slub.c:3873!`，`CPU:1 PID:2664 Comm: rmmod` → `Kernel panic - not syncing: Fatal exception in interrupt` |

### 1.2 崩溃栈（关键几层）

```
kfree ← rcu_process_callbacks ← __do_softirq ← irq_exit        （空闲/中断上下文）
  └ 被打断的上下文：
     console_unlock ← vprintk_emit ← printk ← show_pte
     ← __do_kernel_fault ← do_page_fault ← do_DataAbort
     ← exit_creds            ← 崩溃点
     ← __put_task_struct
     ← kthread_stop
     ← atbm_unregister_common
     ← atbm_core_release
     ← atbm_sdio_disconnect
     ← sdio_bus_remove ← cleanup_module（rmmod）
```

### 1.3 两个关键判读

1. **崩溃地址是 `0x00000000`，且落在 `exit_creds()`**：
   `exit_creds()` 会对 `tsk->real_cred` / `tsk->cred` 调 `put_cred()`，而 `struct cred` 的 `usage` 字段在偏移 0。
   只有一种情况会让它去 put 一个 `NULL`：**这个 task_struct 已经走过一次 `__put_task_struct()`**（第一次已经把 `cred` 置 NULL），现在被**第二次** put。
2. **`mmc1` 超时 / ADMA 0x60 只是诱因，不是 panic 的直接原因**：
   它让 SDIO 访问全部 `-110`，把卸载流程拖长、把线程推入 `bh_error` 退出路径，从而暴露了下面的线程生命周期缺陷。

---

## 2. 根因

### 2.1 内核语义（Linux 4.9）

```c
/* kernel/kthread.c */
int kthread_stop(struct task_struct *k)
{
        get_task_struct(k);
        kthread = to_live_kthread(k);       /* 线程已 exit 时为 NULL */
        if (kthread) {
                set_bit(KTHREAD_SHOULD_STOP, &kthread->flags);
                __kthread_unpark(k, kthread);
                wake_up_process(k);
                wait_for_completion(&kthread->exited);
                put_task_stack(k);
        }
        ret = k->exit_code;
        put_task_struct(k);                 /* 引用计数 -1 */
        return ret;
}
```

```c
/* kernel/exit.c : exit_notify() */
        } else {
                autoreap = true;            /* 非线程组 leader 的内核线程 */
        }
        tsk->exit_state = autoreap ? EXIT_DEAD : EXIT_ZOMBIE;
        ...
        release_task(p);                    /* EXIT_DEAD 立即回收 → put_task_struct */
```

结论：

- **kthread 一旦从 threadfn 自行 `return`，就会 `do_exit()` → `release_task()` 被立即回收**，`task_struct` 内存归还 slab；
- 此时驱动里保存的 `thread->thread` 变成**悬空指针**；
- 后面再 `kthread_stop(悬空指针)`，`get_task_struct()` 操作的是已释放内存，`put_task_struct()` 让引用计数再次归零 → **第二次 `__put_task_struct()` → `exit_creds()` 里 `cred == NULL` → 空指针**。
- 内存已被复用/踩坏，随后 RCU 回调里的 `kfree` 命不中有效 slab 对象 → `slub.c:3873 BUG` → 中断上下文 panic。

### 2.2 驱动侧 5 处缺陷

| # | 位置（修改前） | 缺陷 |
|---|---|---|
| 1 | `atbm_sdio_rx_thread()` | `bh_error` 时 `break` 出循环 → 线程 `return` → 自行退出被回收 |
| 2 | `atbm_sdio_tx_thread()` | 同上 |
| 3 | `atbm_asynchronize_rcu()` | 名为"同步 RCU"，实际只是 `call_rcu()` 去 `complete()` 一个**没人 wait** 的 completion；且 `init_rcu_head_on_stack()` 被用在**全局对象**上；`init_cnt` 让第一次调用直接跳过 → 等于完全没同步 |
| 4 | `atbm_sdio_thread_deinit()` | `thread->thread` 是裸指针，没有引用；线程自退后指针悬空；重复调用时也没有"已停过"的状态保护 |
| 5 | `apollo_sdio_module_exit()` | 卸载末尾 `wait_for_completion(&atbm_rcu.completion)` 等的是上面那个永远不会被真正触发的 completion |

### 2.3 崩溃时序（修复前）

```
应用 Reset_Wifi（引脚切走/掉电）
        │
        ▼
SDIO 全部超时 -110 → atbm_bh_read_ctrl_reg* 置 bh_error = 1
        │
        ├─► rx 线程：看到 bh_error → break → return → do_exit → release_task（task_struct 已回收）
        │                                              thread->thread 悬空
        ▼
rmmod → atbm_unregister_common()
        └─► sbus_rev_func_deinit() → atbm_sdio_thread_deinit()
                └─► kthread_stop(悬空指针)
                        └─► get/put_task_struct → __put_task_struct → exit_creds(NULL cred)
                                └─► Oops → printk → 软中断里 kfree 踩坏 slab → panic
```

---

## 3. 修改内容（`hal_apollo/apollo_sdio.c`，+36/−31）

### 3.1 让线程"只能被 kthread_stop 结束"

`atbm_sdio_rx_thread()`（`:436-451`）：

```c
/* 修改前 */
if (atbm_bh_is_term(self->core)) {
        pr_err("rx thread wait for stop\n");
        while (!kthread_should_stop()) {
                msleep(100);
        }
        break;                       /* ← 线程自行 return，被内核回收 */
}

/* 修改后 */
if (atbm_bh_is_term(self->core)) {
        pr_err("rx thread wait for stop\n");
        while (!kthread_should_stop()) {
                msleep(100);
        }
        /* kthread_stop() 已置位，落到循环条件由 wait_action 退出 */
}
```

`atbm_sdio_tx_thread()`（`:494-501`）同样处理。

效果：`bh_error` 之后线程原地等待，只有当 `kthread_stop()` 把 `KTHREAD_SHOULD_STOP` 置位、`atbm_sdio_wait_action()` 返回 `-1` 时才退出循环。

反汇编核对（`atbm_sdio_rx_thread`，新模块）：

```
ff8c: bl  atbm_sdio_wait_action
ff92: cbz r0, ffa8              ; 返回 0 → 处理数据
ff94..ffa6: printk ":exit"; pop  ; 只有 wait_action 非 0 才返回
ffb6: beq ff8c                  ; bh_error==0 → 回到循环
ffbe: bl  kthread_should_stop
ffc4: bne ff8c                  ; stop 置位 → 回循环条件，正常退出
ffc6: movs r0,#100; bl msleep   ; 否则 100ms 再查
```

### 3.2 真正的 RCU 同步

```c
/* 修改前 */
static struct atbm_rcu_synchronize atbm_rcu;
static void atbm_wakeme_after_rcu(struct rcu_head *head) { complete(&rcu->completion); }
static void atbm_asynchronize_rcu(void)
{
        static int init_cnt = 0;
        if (init_cnt) {
                init_rcu_head_on_stack(&atbm_rcu.head);   /* 全局对象用"栈初始化" */
                init_completion(&atbm_rcu.completion);
                call_rcu(&atbm_rcu.head, atbm_wakeme_after_rcu);  /* 没人 wait */
        }
        init_cnt++;
}

/* 修改后 */
static void atbm_asynchronize_rcu(void)
{
        synchronize_rcu();
}
```

为什么需要它：`atbm_sdio_thread_wakeup()`（`:580+`）在 `rcu_read_lock()` 里取 `thread->thread` 后直接 `wake_up_process()`。deinit 先摘指针、再 `synchronize_rcu()`，保证所有已进入 RCU 读端的 `wake_up_process()` 都执行完之后才 `kthread_stop()`，不会 wake 到即将释放的 task。

`synchronize_rcu` 在 4.9 是 `EXPORT_SYMBOL_GPL`，本模块 `MODULE_LICENSE("GPL")`，可正常解析（新模块里 `U synchronize_rcu`，`atbm_wakeme_after_rcu` 已消失）。

### 3.3 deinit 幂等 + 引用安全

`atbm_sdio_thread_deinit()`（`:546-586`）修改后逻辑：

```c
if (NULL == self)                       /* probe 早期失败路径，thread 未初始化 */
        return 0;

set_bit(THREAD_SHOULD_STOP, &thread->flags);

spin_lock_bh(&self->bh_lock);           /* 原子摘指针 */
bh = rcu_dereference(thread->thread);
rcu_assign_pointer(thread->thread, NULL);
spin_unlock_bh(&self->bh_lock);

if (bh) {
        atbm_asynchronize_rcu();        /* 真正的宽限期等待 */
        kthread_stop(bh);               /* 此时 bh 一定是活着的 task_struct */
}
```

新增的两条保证：

1. **先摘指针再 stop**：`atbm_wsm_fw_sleep()`（`atbm_ioctl.c:1257-1260`）和 `atbm_unregister_common()`（`main.c:1270-1273`）都会调 deinit。第二次调用拿到 `bh == NULL`，直接返回，**不会再对同一个 task_struct 做第二次 `kthread_stop()/put_task_struct()`**；
2. 因为线程不再自退（3.1），`kthread_stop()` 拿到的一定是有效对象。

反汇编核对（新模块 `atbm_sdio_thread_deinit`）：

```
f918: bl  _set_bit
f91e: bl  _raw_spin_lock_bh
f922: ldr r6,[r4,#4]     ; bh = thread->thread
f928: str r3,[r4,#4]     ; thread->thread = NULL
f92a: bl  _raw_spin_unlock_bh
f92e: cbz r6, f93a       ; bh == NULL 直接返回
f930: bl  synchronize_rcu
f936: bl  kthread_stop
```

### 3.4 清理模块退出里的无效等待

```c
/* 修改前 */
wait_for_completion(&atbm_rcu.completion);
destroy_rcu_head_on_stack(&atbm_rcu.head);

/* 修改后：删除（RCU 同步已在 deinit 内完成） */
```

---

## 4. 修复后的生命周期

```
insmod
  └─ atbm_sdio_xmit_init()/rev_init()
        └─ kthread_create() → thread->thread = task

运行期
  └─ rx/tx 线程循环：wait_action() 等唤醒 / 周期处理
        └─ 若 bh_error 置位：打印 "xxx thread wait for stop"，原地 msleep，
           不再 return

rmmod / atbm_wsm_fw_sleep
  └─ atbm_sdio_thread_deinit()
        ├─ set THREAD_SHOULD_STOP
        ├─ 摘指针（第二次调用只会拿到 NULL）
        ├─ synchronize_rcu()      ← 排空在飞的 wake_up_process()
        └─ kthread_stop()         ← 线程此时才退出，引用计数正常归零
```

---

## 5. 构建与部署

```sh
export PATH=/opt/toolchains/gk/gk7206/arm-gcc12.2.0-linux-uclibceabi/bin:$PATH
cd source/drivers/wifi_drivers/atbm6463
LC_ALL=C make -f Makefile.build.customer ARCH=arm \
  CROSS_COMPILE=arm-gcc12.2.0-linux-uclibceabi- \
  KDIR=<os>/out/xm7206v11a/linux-4.9.y \
  SYS=linux PLAT=PLATFORM_GK7206 ATBM_WIFI__EXT_CCFLAGS=-DATBM_WIFI_PLATFORM=29 modules

cp hal_apollo/atbm6463_wifi_sdio.ko driver_install/
arm-gcc12.2.0-linux-uclibceabi-strip --strip-unneeded driver_install/atbm6463_wifi_sdio.ko
cp driver_install/atbm6463_wifi_sdio.ko ../../../rootfs/meari_rootfs_smb_panocore/lib/modules/
```

注意 `modules` 目标依赖 `clean`，会先删 `hal_apollo/*.ko`、`driver_install/*.ko`。

校验：

```sh
strings -a <ko> | grep vermagic      # 4.9.37 SMP preempt mod_unload ARMv7 thumb2 p2v8
nm <ko> | grep synchronize_rcu       # 应为 U
```

已产出（2026-12-10 13:44）：

| 文件 | 大小 | md5 |
|---|---|---|
| `hal_apollo/atbm6463_wifi_sdio.ko` | 195300 | `0901d890d6d25150e8f0d650398c00dd` |
| `driver_install/atbm6463_wifi_sdio.ko` | 186628 | `84795ab06819fe7749bd9817fc2a7a7f` |
| `rootfs/meari_rootfs_smb_panocore/lib/modules/atbm6463_wifi_sdio.ko` | 186628 | 同上 |

---

## 6. 验证

```sh
# 1) 总线正常时反复加载/卸载
for i in $(seq 20); do rmmod atbm6463_wifi_sdio; insmod /lib/modules/atbm6463_wifi_sdio.ko; done
dmesg | grep -E "Kernel panic|exit_creds|slub"      # 应无输出

# 2) 复现原场景：制造 SDIO 异常后再卸载
xmmm 0x100C0000 0x0000          # 引脚切走，让 bh_error 置位
dmesg | grep "thread wait for stop"                  # 应能看到
rmmod atbm6463_wifi_sdio
dmesg | tail -40                # 不应出现 exit_creds / slub.c:3873 / panic
lsmod | grep atbm               # 应为空
```

判定标准：出现 `atbm_sdio_rx_thread:exit` 属于正常退出；只要不再出现
`Unable to handle kernel NULL pointer dereference`、`kernel BUG at mm/slub.c`、`Kernel panic` 即修复生效。

---

## 7. 本次未覆盖的问题（建议后续处理）

| # | 问题 | 影响 |
|---|---|---|
| 1 | `bh_sdio.c:857/882` 的 `WARN_ON(hw_priv->sbus_ops->abort(...))` 未改 | 卡异常时每次重试都 dump 一次栈（每秒 10+ 条），串口被淹没，卸载被拖到 10 秒级 |
| 2 | `atbm_sdio_irq_period()`（30ms 周期）在 `bh_error` 置位后仍去读控制寄存器 | 刷屏持续到卸载结束；建议 `bh_error` 时直接返回 |
| 3 | `atbm_bh_read_ctrl_reg()`（不带 unlock 的那份）没有 `close_driver` 早退 | 卸载期间仍会往坏总线上重试 |
| 4 | `main.c:1259/1267` 的条件 `(fw < 13549) \|\| (!is_pre_rmmod)` | 老固件（<13549）会在 `atbm_wsm_fw_sleep()` 之后再来一遍 deinit，走"慢卸载"路径；建议升级固件或统一幂等 |
| 5 | 应用侧复位顺序（`Reset_Wifi` 在 `rmmod` 之前执行） | 属于触发条件，不是 panic 根因；长期应改为 `rmmod → 切 GPIO → 下电 → 延时 → 上电/pinmux → insmod` |

---

## 8. 附：本次修改对应的 diff 概要

```
hal_apollo/apollo_sdio.c
  + #include <linux/rcupdate.h>
  ~ atbm_sdio_rx_thread()       : 去掉 bh_error 分支的 break
  ~ atbm_sdio_tx_thread()       : 去掉 bh_error 分支的 break
  ~ atbm_asynchronize_rcu()     : call_rcu + 假 completion → synchronize_rcu()
  ~ atbm_sdio_thread_deinit()   : 先摘指针 + 注释说明 + 依赖"线程不自退"
  ~ apollo_sdio_module_exit()   : 删除 wait_for_completion(&atbm_rcu.completion)
```


## 9、结论

  问题：SDIO rx/tx 内核线程在 SDIO 通信异常（bh_error）时会自行 return 退出，内核随即用 release_task() 回收它的 task_struct，但驱动仍保存着这个裸指针并在 rmmod 时调用 kthread_stop()，于是对已释放对象二次 put_task_struct，在 exit_creds() 里把已置 NULL 的 cred 再释放一次，触发空指针并连带踩坏 slab，最终 kernel panic


  解决：修复的核心是让 SDIO rx/tx 内核线程只在 kthread_stop() 之后退出，并把 atbm_sdio_thread_deinit() 改成「先原子摘指针 → 真 synchronize_rcu() → kthread_stop()」，配合删除那个假的 RCU completion。这样无论卡是否异常、deinit 被调用几次，都不会再对已回收的 task_struct 做第二次 put，也就不会再出现 exit_creds() 空指针和 slub BUG
        