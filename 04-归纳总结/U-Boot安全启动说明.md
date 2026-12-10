# U-Boot 安全启动（SecureBoot）说明（代码 + 官方手册合并版）

> 合并来源：
> - 官方《安全启动使用指南》V1.2（2025-08-20，`source/bootloader/safe_boot.md`），覆盖 XM7606V13 / XM7206V11A；
> - 本仓库代码：`source/bootloader/secureboot/`（主机侧出包）、`u-boot-2020.01/lib/secureboot`、`env/secure_env`、`common/seclogin`；
> - 板型背景：xmorca / xm7206v11a / panocore，SPI NOR 16M，boot 分区 448K。

---

## 0. 先分清两件事

| 层 | 谁验证 | 验什么 | 位置 |
|---|---|---|---|
| **① U-Boot 自身的安全镜像** | 芯片 BootROM（OTP 里的公钥哈希 + 安全启动控制位） | key 区哈希、params 区签名、auxcode（ROM 内置密钥）、boot code 区签名 + 可选 AES 解密 | `secureboot/create_secure_boot_v4.sh`（主机出包）；验证在 ROM，不在本仓库 |
| **② U-Boot 加载内核时的解码** | U-Boot 自己 | 镜像头 `sec_file` magic + AES 解密 | `lib/secureboot/`（**只有解码，没有签名校验**） |

信任根在 ①。② 只是用「藏在已验签 U-Boot 里的 AES 密钥」给内核镜像做解密/混淆。

---

## 1. 安全镜像结构（448K = boot 分区大小）

官方描述：**普通安全镜像的 auxcode 区就是密文**（由 BootROM 内置私钥解密并校验），其余区域明文；**加密安全镜像**在此基础上再把 boot code 区用 OTP 里的 AES key 加密。

`create_secure_boot_v4.sh:93-263` 的实际布局：

| 偏移 | 长度 | 内容 | 脚本动作 |
|---|---|---|---|
| 0x0000 | 1024 | **key area：RSA-4096 公钥**（PEM 解 base64 后 skip 33 取 512B + 509 个 0 + 3B） | 由 `rsa4096pem/rsa_pub_4096.pem` 重新生成覆盖 |
| 0x0400 | 8640 | **params area**（长度/加密标志/IV，见 1.1） | 原样拷贝；`AES_ENC=true` 时改写 +0x10 加密标志、+0x28 BOOT_IV |
| 0x25C0 | 512 | **params 区签名** | RSA-4096-PSS（SHA256，`-sigopt rsa_pss_saltlen:-1`） |
| 0x27C0 | 64 | **unchecked area**（不参与签名校验） | 原样拷贝 |
| 0x2800 | auxcode_len | **auxcode 区**（密文，ROM 用内置私钥解密/校验） | 原样拷贝，脚本不再签名/加密（相关代码已注释） |
| … | mcu_len | MCU 固件区 | 原样拷贝（长度 0 则空文件） |
| … | boot_len | **boot code 区** | 原样拷贝 → `boot_sig.bin`（512B，RSA-4096-PSS）→ 可选 AES-256-CBC 加密 |
| … | lbist_len | **LBIST 测试图样** | 原样拷贝 |

拼接顺序固定，产出 `Finalboot.bin` 与 `uboot_<chip>_sig[_enc].bin`；当前 `output/Finalboot.bin` = 458752 = 448K，正好整个 boot 分区。

### 1.1 Params area（官方表，偏移按整镜像计）

| 偏移 | 字段 | 说明 |
|---|---|---|
| 0x0400 | `AUXCODE_AREA_LEN` | 本仓库产物 = 0x3800 = 14336 |
| 0x0404 | `BOOT_CODE_AREA_LEN` | 产物 = 0x27400 = 160768 |
| 0x0408 | `TOTAL_BOOT_AREA_LEN` | boot code + 签名（产物 = 0x27600） |
| 0x040C | `PARAMS_FORM_LEN` | 参数表单长度 |
| 0x0410 | `BOOT_ENC_FLAG` | `AES_ENC=true` 时脚本写 `0x12c8132a`（文件里字节序 `12 c8 13 2a`，产物中已确认置位） |
| 0x0414 | `BOOT_ENTRY_POINT` | boot code 入口（产物 = 0x40706000） |
| 0x0418 | `AUXCODE_AES_IV` | 16B |
| 0x0428 | `BOOT_AES_IV` | 16B；脚本写 `BOOT_IV` |
| 0x0438 | `PARAMS_FORM(REG)` | 寄存器参数表，延伸到 0x2030 附近 |
| 0x2030 | `PARAMS_FORM(REG)`（8B） | |
| 0x2038 | `LOAD_MCU_FW_FLAG` | |
| 0x203C | `MCU_FW_AREA_LEN` | v4 脚本用 `-s 8252`（=0x203C）读 |
| 0x2040 | `LBIST_TEST_PATTERN_OFF` | |
| 0x2044 | `LBIST_TEST_PATTERN_LEN` | v4 脚本用 `-s 8260`（=0x2044）读 |
| 0x2048 | `LBIST_TEST_PATTERN_HASH` | 32B |
| 0x2068 | `AUXCODE_ALG_FLAG` | 算法标志 |

> 脚本只**改写** `+0x10`（加密标志）和 `+0x28`（BOOT_IV），其余字段来自输入的非安全镜像。

---

## 2. BootROM 启动流程（官方 9 步）

```
① 上电，BootROM 运行
② 读 key area → SHA256，与 OTP 中的公钥哈希比对；失败挂起
③ 读 params area → 用 key area 的公钥验签；失败挂起
④ 读 auxcode area → 用固化在 BootROM 里的私钥解密并校验；失败挂起
⑤ 执行 auxcode 里的 DDR init
⑥ 读 boot code area 到 DDR：
     已加密 → 先用 OTP 的 AES key 解密，再用公钥验签
     明文   → 直接用公钥验签
   失败挂起
⑦ 执行 U-Boot
⑧ U-Boot 加载并运行 kernel（本板走 boothz，见第 5 节）
⑨ Kernel 启动、挂载文件系统
```

要点：
- auxcode 的信任来自 **ROM 内置密钥**，不依赖 OTP，也不经过 params 签名 —— 所以即使 `AES_ENC=false`，auxcode 仍是密文。
- OTP 里只有「公钥哈希」和「安全启动控制位」（+ 可选 AES key），**没有公钥本体**；公钥在镜像里，靠哈希绑定。
- 控制位没烧之前 ROM 不做校验（方便开发调试）；**一旦烧写，未签名镜像直接挂起**。

---

## 3. 主机侧出包

### 3.1 步骤（官方 2.1 节）

```sh
# 1) 先按 SDK 流程编出非安全 u-boot.bin
# 2) 拷到 secureboot 目录并改名
cp <build>/u-boot.bin source/bootloader/secureboot/uboot.bin
# 3)（可选）修改 create_secure_boot_v3.sh / v4.sh 里的 ROOT_KEY0、BOOT_IV
cd source/bootloader/secureboot
make CHIP=xm7206v11a AES_ENC=false     # 普通安全镜像
make CHIP=xm7206v11a AES_ENC=true      # 加密安全镜像（boot code 也加密）
# 产物：output/Finalboot.bin、output/uboot_<chip>_sig[_enc].bin
```

- XM7606V13 用 `create_secure_boot_v3.sh`；XM7206V11A 用 `create_secure_boot_v4.sh`（仓库 `Makefile` 固定调 v4）。
- 首次编译自动生成 RSA-4096 密钥对，之后**一直复用**；要换密钥必须手动删掉 `rsa4096pem/`。
- `make clean` 只删 `output/`；`make distclean` 连密钥目录一起删。

### 3.2 密钥文件

```
rsa4096pem/rsa4096_pem_hash_val.txt   # 公钥 HASH 的 OTP 写寄存器命令
rsa4096pem/rsa_priv_4096.pem          # PEM 私钥（签名用）
rsa4096pem/rsa_pub_4096.bin           # 裸公钥（1024B，写进 key area）
rsa4096pem/rsa_pub_4096.pem           # PEM 公钥
rsa4096pem/rsa_pub_4096_sha256.txt    # 公钥 SHA256 文本
aes_otp_cfg.txt                       # AES KEY 的 OTP 写寄存器命令
```

### 3.3 boot code 的 AES 加密原理

- 脚本写死 `BOOT_IV=00ffeeddccbbaa998877665544332211`、`ROOT_KEY0=67452301…ffeeddcc`（`create_secure_boot_v4.sh:16-24`）；
- 用 `ROOT_KEY0` 以 **AES-256-ECB 解密**两段固定 seed，拼出真正的 AES-256 key（`:231-236`）；
- 用该 key + `BOOT_IV` 以 **AES-256-CBC** 加密 boot code 区（`:242`）；
- ROM 侧：`ROOT_KEY0` 来自 OTP、IV 来自 params，两者一起还原 key。

---

## 4. OTP 烧写（不可逆，务必按官方 PDF 逐条核对）

### 4.1 通用顺序（两块芯片一致）

1. 烧**非安全** u-boot，能进 U-Boot 命令行；
2. 烧公钥哈希（**必选**）；
3. 烧 AES KEY（**仅加密镜像需要**）；
4. **模拟验证**：把签名后镜像 `0x27C0` 处的 `0x69875AB4` 改成其它值 → 烧进去 → 上电：
   - 能正常启动（说明还没开启强制校验，符合预期）→ 继续步骤 5；
   - **不能启动 → 绝对不要烧控制位**，否则单板变砖；
5. 烧**安全启动控制位**（**必选，烧完不可逆**）；
6. 烧安全镜像（U-Boot 里 `upb`，或产线烧写工具）。

> 手册提示：`0x` 前缀里的 `x` 必须小写。

### 4.2 XM7206V11A（v4）

```sh
# 步骤2：RSA 公钥哈希（8 个 32bit 字直接 copy rsa4096_pem_hash_val.txt）
mw 0x100a0008 0x4
mw 0x100a000c 0xXXXXXXXX
mw 0x100a0010 0xXXXXXXXX
mw 0x100a0014 0xXXXXXXXX
mw 0x100a0018 0xXXXXXXXX
mw 0x100a001c 0xXXXXXXXX
mw 0x100a0020 0xXXXXXXXX
mw 0x100a0024 0xXXXXXXXX
mw 0x100a0028 0xXXXXXXXX
mw 0x100a0000 0x3

# 步骤3：AES KEY（可选，仅加密镜像；8 个字 copy aes_otp_cfg.txt）
mw 0x100a0008 0x0
mw 0x100a000c 0xXXXXXXXX
mw 0x100a0010 0xXXXXXXXX
mw 0x100a0014 0xXXXXXXXX
mw 0x100a0018 0xXXXXXXXX
mw 0x100a001c 0xXXXXXXXX
mw 0x100a0020 0xXXXXXXXX
mw 0x100a0024 0xXXXXXXXX
mw 0x100a0028 0xXXXXXXXX
mw 0x100a0000 0x3

# 步骤5：安全启动控制位（burn 前先完成步骤4 的模拟验证）
mw 0x100a0030 0x1
mw 0x100a0000 0x5
mw 0x100a0004 0x1acce551
```

### 4.3 XM7606V13（v3）

```sh
# 步骤2：RSA 公钥哈希
mw 0x10090400 0x6
mw 0x1009040c 0xXXXXXXXX
mw 0x10090410 0xXXXXXXXX
mw 0x10090414 0xXXXXXXXX
mw 0x10090418 0xXXXXXXXX
mw 0x1009041c 0xXXXXXXXX
mw 0x10090420 0xXXXXXXXX
mw 0x10090424 0xXXXXXXXX
mw 0x10090428 0xXXXXXXXX
mw 0x10090408 0x2
mw 0x10090404 0x1adde888

# 步骤3：AES KEY（可选）
mw 0x10090400 0x0
mw 0x1009040c 0xXXXXXXXX
mw 0x10090410 0xXXXXXXXX
mw 0x10090414 0xXXXXXXXX
mw 0x10090418 0xXXXXXXXX
mw 0x1009041c 0xXXXXXXXX
mw 0x10090420 0xXXXXXXXX
mw 0x10090424 0xXXXXXXXX
mw 0x10090428 0xXXXXXXXX
mw 0x10090408 0x2
mw 0x10090404 0x1adde888

# 步骤5：安全启动控制位
mw 0x10090430 0x0
mw 0x10090434 0x1
mw 0x10090408 0x4
mw 0x10090404 0x1adde888
```

> 两套芯片 **不只是基址不同**：提交/解锁魔数也不同（`0x1acce551` vs `0x1adde888`），且写寄存器顺序在手册里分散在正文和"注意"里，实际烧写请以官方 PDF 为准。

---

## 5. U-Boot 运行时（内核镜像解码）

### 5.1 编译开关（`include/configs/xmorca.h:442-453`，本板恒定打开）

```c
#define CONFIG_SECURE_BOOT          // 编入 lib/secureboot
#define CONFIG_SECUREBOOT_AES_SW    // 软件 AES（aes-smp.c）
#define CONFIG_SECUREBOOT_RSA_SW    // 软件 RSA（rsa-smp.c + bignum.c）
#define CONFIG_ENABLE_ESYSEC        // 安全登录（seclogin）扩展；alg/aes-esy.o 的编译目前是注释掉的
```

这些是**板级头文件里的 `#define`，不是 Kconfig**。U-Boot 构建会生成 `include/autoconf.mk`（由 `u-boot.cfg` 反推），`Makefile:791` 的 `ifdef CONFIG_SECURE_BOOT` 才会成立并把 `lib/secureboot/` 加进 `libs-y`；`lib/secureboot/Makefile` 再按 `CONFIG_SECUREBOOT_{AES,RSA}_{SW,HW}` 选实现。

### 5.2 镜像头（`include/secureboot/secureboot.h:35-68`）

```c
struct sec_file {
    unsigned int magic;     // 0xe8125f5f 才认定是加密镜像
    unsigned int version;
    unsigned int sectype;   // SECRSA=1 / SECAES=2
    unsigned int usepart;   // 0:整体加密 1:仅 sp[] 列出的分段
    struct sec_part sp[16]; // {offset, partsize}
    unsigned int mbdtype, sbdtype;
    unsigned int obyte;     // 每次加解密的字节数（RSA1024 时为 128）
    unsigned int ssize;     // 明文长度
    unsigned int esize;     // 密文长度
    unsigned int private;   // 运行时传 AES key 指针
};
```

### 5.3 解码流程（`lib/secureboot/secureboot.c:54-100`）

```
do_secure_boot_decode(src, dst)
  1. 读 sec_file 头；magic != 0xe8125f5f → 返回 -2（不解密）
  2. rsa_dec(): 用内置 RSA-1024 公钥（rsa_1024_e=0x10001，rsa_1024_n 见 rsakey.h）
     对镜像里写死的 rsa_1024_raw[32] 做 RSA 解密 → 128B，去 padding 得 AES key
  3. aes_dec(): 以 obyte 为块遍历 esize 字节
       - usepart=0：全部解密
       - usepart=1：只解密 sp[] 中列出的 offset（最多 16 段）
       - CONFIG_QUICKSTART_DEVICE：只解密前 MODIFY_ENC_SIZE = 10K，其余原样 memcpy
```

关键点：**AES 密钥是编译进 U-Boot 的常量**，不是每台设备一份；U-Boot 对内核镜像**不做哈希/签名校验**，只做「magic + 解密」。

### 5.4 调用点

| 位置 | 条件 | 作用 |
|---|---|---|
| `lotus/misc/cmd_hw_gunzip.c:284-302` | `CONFIG_SECURE_BOOT && CONFIG_QUICKSTART_DEVICE` | `boothz` 硬件解压完内核后解码；失败打印 `Secure boot decode failed` 并返回 -1（不启动） |
| `common/bootm.c:729-733` | `CONFIG_SECURE_BOOT && CONFIG_SIMPLE_DEVICE` | SIMPLE_DEVICE 版本在 `bootm` 前解码（本板不走） |
| `cmd/cmd_meari_smb.c:4171-4204` | `CONFIG_SECURE_BOOT && CONFIG_SECURE_BOOT_DEBUG` | shell 命令 `secureboot decode <src> <dst>`（本板未开 DEBUG，不编译） |

---

## 6. 配套的其它安全机制

| 机制 | 开关 | 说明 |
|---|---|---|
| **环境变量加密** | `CONFIG_ENV_SECURE=y`（Kconfig） | env 以 `ESEC` 存 flash（`0x68000`，32K）：64B 头（`'ESEC'`、明文长度、IV、HMAC-SHA256）+ AES-256-CTR 密文；密钥由 `include/secureboot/frag_a.h`、`frag_b.h` 拼接派生。见 `env/sf.c:234+`/`:310+`、`env/secure_env.c` |
| **shell 安全登录** | `CONFIG_SECLOGIN=y`、`CONFIG_ENABLE_SECLOGIN=y` | `common/seclogin/` 挑战/应答换 token，按位给权限；`debug_mode=0` 时中断自动启动必须先过 `do_seclogin()`（`common/autoboot.c:417-427`） |
| **失败锁死** | `seclogin_gate()`（`cmd_hw_gunzip.c:33`） | `boothz/hwgunzip` 参数非法、解压/解码失败后锁住 |
| **控制台静默** | `bootargs` 的 `debug_mode` | `debug_mode=0` 时 U-Boot 不直接给 shell |

---

## 7. 现状、与官方手册的差异、风险

1. **SDK 构建不自动签名**：`build/bootloader.mk` 只 `make u-boot-z.bin`，不调用 `secureboot/`。`./build.sh` 出的是**未签名** U-Boot，安全镜像必须手工 `make CHIP=...` 再单独烧；`output/` 里那份 `uboot_xm7206v11a_sig_enc.bin`（2026-10-22）是历史手工产物。
2. **密钥在仓库里**：`BOOT_IV`、`ROOT_KEY0` 明文写在 `create_secure_boot_v4.sh:16-24`，私钥 `rsa4096pem/rsa_priv_4096.pem` 也在仓库。只有把 OTP 里的 ROOT_KEY0 换成仓库外的值（并同步改脚本）这层加密才真正有效。
3. **auxcode 不经过 params 签名**（更正上一版说法）：官方流程是 ROM 用**内置私钥**解密/校验 auxcode；`create_secure_boot_v4.sh` 里 auxcode 的签名/加密整段被注释，只是因为输入镜像里的 auxcode 已是密文，脚本只做搬运。
4. **内核镜像只有解码、没有验签**：AES key 是 U-Boot 内固定的一份，防的是"直接读 flash 拿内核"，不是"篡改内核"；且快速启动只解密前 10K（`aes-core.c:57`）。
5. **内核镜像的 `sec_file` 编码工具不在本仓库**：`secureboot/` 只管 U-Boot；`tools/linux/utils/bin/hwgzip` 只做压缩，`arch/arm/boot/Makefile:67-69` 生成的 `hwzImage-dtb` 不带 `sec_file` 头。按代码，本板用 `boothz` 启动内核时一定会调用 `do_secure_boot_decode()`，普通镜像会打印 `Secure boot decode failed` 并拒绝启动 —— 现网镜像的 `sec_file` 头由谁加，需要和出包工具/产线确认（**当前最需要落实的点**）。
6. **OTP 不可逆**：控制位一旦烧写，未签名镜像无法启动；手册要求先做"改 0x27C0 模拟验证"再烧控制位，顺序不能颠倒。
7. **v3/v4 的 OTP 寄存器与魔数不同**（`0x100904xx`/`0x1adde888` vs `0x100a00xx`/`0x1acce551`），换芯片必须按手册重核，不能照抄。
8. **`usepart` 最多 16 段**（`MAXPARTSZ=16`），分段加密粒度有限。
9. **升级会清掉 env**：`upb`/`upf` 擦整个 boot 分区（448K），env（`0x68000`，32K）也在里面，升级后 `serverip`/`bootargs` 等回默认 —— 与安全启动无关但常一起出现，注意别把配置丢掉。

---

## 8. 速查

```sh
# 1) 出安全镜像
cd source/bootloader/secureboot
cp <build>/u-boot.bin uboot.bin
make CHIP=xm7206v11a AES_ENC=true

# 2) 看产物
ls -l output/Finalboot.bin          # 458752 = 448K
cat rsa4096pem/rsa4096_pem_hash_val.txt
cat aes_otp_cfg.txt

# 3) OTP（先模拟验证，再烧控制位；见第 4 节）
# 4) 烧安全镜像：U-Boot 内 upb（SD 卡上命名为 u-boot.bin），或产线工具

# 5) 运行时观察
#    boothz 启动时打印 "Secure boot decode failed" 表示解码失败；
#    "--->sb spend <n> ms" 表示解码成功（需 CONFIG_SECURE_BOOT_DEBUG 才有细节）
```

开关位置一览：

| 开关 | 位置 | 本板 |
|---|---|---|
| `CONFIG_SECURE_BOOT` | `include/configs/xmorca.h:447` | y |
| `CONFIG_SECUREBOOT_AES_SW` / `RSA_SW` | `include/configs/xmorca.h:452-453` | y（软件实现） |
| `CONFIG_SECURE_BOOT_DEBUG` | `include/configs/xmorca.h:446` | 注释掉 |
| `CONFIG_ENV_SECURE` / `CONFIG_SECLOGIN` | Kconfig（`.config`） | y |
