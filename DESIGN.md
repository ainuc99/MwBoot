# MwBoot 设计说明书：云固件 v1 契约的用户空间实现（三种 initramfs 脚本体系）

> **版本**: v1.0  
> **日期**: 2026-12-15  
> **作者**: 陆伟峰 (wave.lu@gmail.com)  
> **适用范围**: 本仓库 `MwBoot`（`github.com/ainuc99/MwBoot`）——面向 Linux 镜像的 initramfs
> 集成脚本（dracut / initramfs-tools / mkinitcpio 三体系），实现云固件（Multiware）**v1
> 通信契约**的 OS 端用户空间支持；与固件端 `MultiwarePkg`（`Library/MwBootLib/VDInfo.c`）
> 的写端互为对端。  
> **文档定位**: 设计说明书（How）——说明两阶段启动背景、v1 契约格式、三体系钩子时序、统一
> 实现约定与部署/验证方法；事实口径以固件端代码与 `mw-docs` 文档库为准，本文只引用不复制。  
> **文档状态**: 定稿（伴随三体系脚本落地）。

## 目录

1. [文档说明](#1-文档说明)
2. [背景：两阶段启动与 v1 契约](#2-背景两阶段启动与-v1-契约)
3. [总体流程](#3-总体流程)
4. [三体系钩子时序与文件落点](#4-三体系钩子时序与文件落点)
5. [关键实现决策](#5-关键实现决策)
6. [部署方法](#6-部署方法)
7. [验证方法](#7-验证方法)
8. [已知限制与风险](#8-已知限制与风险)

附录：
- [A. 文档日志](#a-文档日志)

---

## 1. 文档说明

- 云固件在预启动阶段把镜像文件（VHD/VHDX/RAW）虚拟为磁盘引导 OS；OS 启动后由 OS 端组件在运行时
  重建虚拟盘。固件与 OS 之间的契约分两代：v1 为 EFI 运行时变量 `MwVDInfo`，v2 为 ACPI 表 / 0x7E00
  Blob（权威规范见 `mw-docs/specs/COMMUNICATION_V2_SPEC.md`）。
- **本仓库只负责 v1 契约的 Linux OS 端实现**：在镜像内 initramfs 里解析变量、挂载宿主分区、用
  `qemu-nbd` 把镜像重新虚拟成块设备，交给各体系的既有 root 挂载流程。v2 契约的 OS 端由
  `mwvd-ko` 内核模块承担（纯固件载荷模式），本仓库不涉及。
- 三套脚本（dracut / initramfs-tools / mkinitcpio）共用同一份流程与解析逻辑，差异只在各自的
  钩子机制与文件落点（第 4 章）。
- 固件端 v1 写端路径：`MultiwarePkg/Library/MwBootLib/VDInfo.c` 的 `MwSetEfiVarVdInfo()`；
  协议版本选择 `MwCfgSelectProtocolVersion()`。除非另有说明，本文对固件行为的描述均以这两处
  代码为准。

## 2. 背景：两阶段启动与 v1 契约

### 2.1 两阶段启动

```
层一（固件端，预启动）                            层二（OS 端，运行时）
MwBoot.efi(加载器) → MW.efi(主程序)               Linux 镜像 initramfs → 真实根
  └─ 镜像虚拟成 BlockIo                              └─ 本仓库脚本：解析 v1 契约
  └─ 启动镜像内 ESP 引导器（GRUB）                      ├─ 定位并挂载宿主分区
  └─ GRUB → kernel + initramfs，root= 指向镜像内分区    ├─ qemu-nbd 重建虚拟盘（/dev/nbd0）
  └─ MwCfgInstallFromEntry() 选择协议并写入契约          └─ 既有 root= 流程挂载 /dev/nbd0pN
```

层一结束后虚拟盘消失，层二必须自己把镜像文件重新虚拟出来，否则 root= 无对端。

### 2.2 v1 契约（本文实现的唯一契约）

固件端 `MwSetEfiVarVdInfo()` 写入的 EFI 变量：

| 项 | 值 |
|----|----|
| 变量名 | `MwVDInfo` |
| GUID | `d5b8d8f4-3ff0-4b43-81d5-4af802412a84` |
| 属性 | `NON_VOLATILE + BOOTSERVICE_ACCESS + RUNTIME_ACCESS` |
| 载荷 | ASCII：`ver=1\npartguid=%s fstype=%s vdisk=%s vdtype=%s` |
| partguid | `%g` 输出的 GPT 分区 GUID，**大写规范形式**（如 `9BE5A3CB-D2A6-4F54-BFEB-C1BD3D0497C6`）；MBR 时代会退化为 `%08x`（已注释停用，不处理） |
| fstype | 宿主分区文件系统名（如 `ntfs`；可能为空） |
| vdisk | 镜像在宿主卷根目录下的相对路径，**分隔符为反斜杠**（如 `\Ubuntu2204\Ubuntu-22.04.2-L3.vhdx`） |
| vdtype | `raw` / `vhd` / `vhdx`（`VdGetTypeName()` 输出，旧固件可能写 `raw` 而实为 vhdx 文件，见 8.3） |

读取端细节：

1. **efivarfs 文件头 4 字节是 EFI 变量属性**（LE `u32`，本变量为 `07 00 00 00`），不属于
   载荷。Linux `efivarfs` 把属性与数据连在一起暴露，解析**必须先跳过 4 字节**（仓库
   `vdinfo.txt` 是从真机捕获的原始样本，可直接对照）。
2. 换行符真机样本为 `\r\n`（固件代码写 `\n`），解析时统一剥掉 `\r` 与 `\0`。
3. 大小写：partguid 落地统一转小写与 `blkid PARTUUID=` 输出对齐（blkid 的 PARTUUID 匹配
   本身大小写不敏感，统一转小写只是保持口径一致）。
4. **v1 何时被写**：主程序 build ≥ 26010 时默认走 v2；只有老主程序或 `minbuild < 26010`
   的条目才写 v1。走 v2 时固件会**主动清除** v1 残余变量（`MwCfgClearV1EfiVar()`），
   因此“变量存在”本身就是可靠的 v1 判定。
5. **v1 无 ACPI 载荷**：`MwVdPublishDevice()` / `MwVdCodePublish()` 只在 v2 分支执行，
   故 mwvd 2.8 纯载荷模式覆盖不了 v1 条目——这正是本仓库继续使用 qemu-nbd 用户空间方案的
   原因（v1 是单镜像契约，也不支持 attach 附加盘）。

### 2.3 技术选型：qemu-nbd 用户空间方案

- 镜像虚拟化用 `qemu-nbd`：纯用户空间、只依赖内核标准 `nbd` 模块，支持 `raw/vpc(vhd)/vhdx`
  三种格式，与固件 `VdGetTypeName` 输出一一对应。
- 宿主分区挂载：优先内核 `ntfs3`（5.15+），失败回退用户空间 `ntfs-3g`（FUSE），exFAT/vFAT/ext4
  直接按探测类型挂载。回退链保证老内核（v1 年代镜像常见）也能工作。
- 方案边界：v1 契约为单镜像、无附加盘、不支持休眠标记等扩展语义；本仓库不实现这些。

## 3. 总体流程

三体系共用同一流程（其中 STEP 4 与关机清理由各体系既有机制承担）：

| 步骤 | 动作 | 失败处理 |
|------|------|----------|
| STEP 0 | 探测：挂载 efivarfs、找 `MwVDInfo` 变量 | 变量不存在（非云固件启动）→ 静默退出，脚本零副作用 |
| STEP 1 | 剥 4 字节属性头、解析 `ver/partguid/vdisk/vdtype/fstype` | 载荷为空 → 退出 |
| STEP 2 | `blkid -t PARTUUID=` 定位宿主设备（有界重试，等 udev） | 超时 → 退出，留给各体系救援提示 |
| STEP 3 | 探测宿主分区类型并挂到 `VD_MNT`（ntfs→ntfs3→ntfs-3g 回退链） | 退出 |
| STEP 4 | `modprobe nbd max_part=16` → `qemu-nbd --fork --connect=<nbd0> --format=<类型> <镜像>` → 等 `/dev/nbd0pX` 出现 | 连接失败回退 `--format=auto` 再试一次；仍失败退出 |
| STEP 5 | **root 挂载**：不改写 root=，由各体系既有流程把 `root=UUID=…` 解析到 `/dev/nbd0pN` | 各体系已有机制兜底 |
| STEP 6 | 宿主分区 mount --move 进真实根 `/host`（保持运行期可用） | 失败只提示不阻断 |
| T | 关机/重启清理：断开 nbd、卸载宿主分区与 efivarfs | 见 5.8，各体系能力不同 |

统一环境变量（运行时可用，缺省即默认路径；调试与沙箱测试用覆盖值）：

| 变量 | 缺省值 | 用途 |
|------|--------|------|
| `MW_EFIVARS_DIR` | `/sys/firmware/efi/efivars` | efivarfs 挂载点/变量所在目录 |
| `MW_VD_MNT` | `/run/initramfs/vds` | 宿主分区挂载点（initramfs 内） |
| `MW_NBD_DEV` | `/dev/nbd0` | nbd 设备节点 |
| `MW_ROOT_MNT` | 各体系不同（见第 4 章） | 真实根挂载点（用于搬移目标 `/host`） |

## 4. 三体系钩子时序与文件落点

| 阶段 | dracut `90mwboot` | initramfs-tools | mkinitcpio |
|------|-------------------|-----------------|------------|
| 构建期打包 | `module-setup.sh`（`check/install/installkernel`） | `hooks/mwboot`（copy_exec/manual_add_modules）、`modules` | `install/mwboot`（add_binary/add_module） |
| 早期判定（关机清理门控） | `parse-mwboot.sh`（cmdline 钩子，输出 `need_shutdown`，仅变量存在时） | — | — |
| 屏蔽/挂接（STEP 0~4） | `mwboot-pre-mount.sh`（pre-mount 90） | `scripts/local-top/mwboot` | `hooks/mwboot` 的 `run_hook()` |
| root 挂载（STEP 5） | dracut 既有 `mount` 阶段 | initramfs-tools 既有 `local` 流程 | mkinitcpio 既有 root 挂载 |
| 宿主搬移（STEP 6） | `mwboot-move-host.sh`（pre-pivot 90） | `scripts/local-bottom/mwboot` | `hooks/mwboot` 的 `run_latehook()` |
| 关机清理 | `mwboot-shutdown.sh`（shutdown 80） | **无重入机制**：交由 systemd-shutdown 收尾（5.8） | `hooks/mwboot` 的 `run_cleanuphook()` |
| 框架配置 | `mwboot.conf`（add_dracutmodules / force_drivers） | —（modules 文件即清单） | `mkinitcpio.conf`（示例 HOOKS） |

各体系真实根挂载点变量映射：

- dracut：`NEWROOT`（缺省 `/sysroot`），pre-pivot 阶段有效；
- initramfs-tools：`rootmnt`（缺省 `/root`）；
- mkinitcpio：`NEWROOT`（缺省 `/new_root`），late hook 与 cleanup hook 阶段有效。

脚本在顶部统一取值：`ROOT_MNT="${MW_ROOT_MNT:-<体系缺省>}"`、`HOST_MNT="$ROOT_MNT/host"`。

## 5. 关键实现决策

### 5.1 efivarfs 幂等挂载与属性头剥离

```sh
if ! mountpoint -q "$EFIVARS_DIR" 2>/dev/null; then
    mount -t efivarfs none "$EFIVARS_DIR" 2>/dev/null || exit 0   # 无 EFI 环境 → 非云固件
fi
[ -e "$MW_VDINFO_VAR" ] || exit 0

# 跳过 4 字节属性头 + 统一换行（crlf/nul 防御）
MW_VDINFO_TEXT=$(dd if="$MW_VDINFO_VAR" bs=4 skip=1 2>/dev/null | tr -d '\000\r')
```

`mountpoint`/`dd`/`tr` 均为 busybox 常用命令，不依赖各体系专有函数，保证三体系脚本可移植且
可沙箱化测试（7.2）。

### 5.2 字段解析

按 IFS 空白切词 + `case` 前缀匹配（三体系固件载荷均无嵌入空格的用例，路径含空格的限制见 8.1）：

```sh
for _kv in $MW_VDINFO_TEXT; do
    case "$_kv" in
        ver=*)      MW_VER=${_kv#ver=} ;;
        partguid=*) MW_PARTGUID=$(printf '%s' "${_kv#partguid=}" | tr 'A-Z' 'a-z') ;;
        vdisk=*)    MW_VDISK=$(printf '%s' "${_kv#vdisk=}" | tr '\\' '/') ;;
        vdtype=*)   MW_VDTYPE=${_kv#vdtype=} ;;
        fstype=*)   MW_FSTYPE=${_kv#fstype=} ;;
    esac
done
```

`ver` 只记录不强制（保持对旧样本的宽容；若未来版本改变载荷结构，在发版时收紧）。

### 5.3 宿主分区定位与挂载策略

- 定位：`blkid -t "PARTUUID=$MW_PARTGUID" -o device`，30 次×1s 有界重试（等 udev 扫盘）。
- 类型：以 `blkid -s TYPE -o value "$HOSTDEV"` 实测为准，变量里的 `fstype` 仅作回退提示。
- 挂载：
  - `ntfs`：`modprobe ntfs3` → `mount -t ntfs3 -o rw`；失败则 `modprobe fuse` →
    `ntfs-3g -o rw,force "$HOSTDEV" "$VD_MNT"`（用户空间回退链）；
  - 其他类型（exfat/vfat/ext4/…）：`mount -o rw "$HOSTDEV" "$VD_MNT"` 按探测类型直挂。
- 挂载点 `VD_MNT` 三体系统一（dracut/initramfs-tools 的 `/run` 是 initramfs tmpfs；
  mkinitcpio 的 base 钩子同样把 `/run` 挂为 tmpfs）。

### 5.4 格式映射与连接

| 契约 `vdtype` | qemu-nbd `--format` |
|---------------|---------------------|
| `raw` | `raw` |
| `vhd` | `vpc` |
| `vhdx` | `vhdx` |
| 其他/空 | 先按 `raw` 尝试，失败回退 `--format=auto` 复测 |

连接命令（现代 qemu 命名）：

```sh
modprobe nbd max_part=16 2>/dev/null || true
# 等 $MW_NBD_DEV 出现（10 次×1s）
qemu-nbd --fork --connect="$MW_NBD_DEV" --format="$QFMT" "$VD_MNT$MW_VDISK"
# 失败且非 auto 时：qemu-nbd --fork --connect=... --format=auto ... 再试一次
# 等任一分区 ${MW_NBD_DEV}p1 可见（30 次×1s；超时不阻断，superfloppy 镜像可直接用 nbd0）
```

`--fork`（qemu ≥ 2.12）让服务进程脱离钩子进程；`--disconnect` 供关机清理复用。不采用旧脚本的
`-c/-d` 短参数与 `exec` 写法（`exec` 会吞掉后续步骤，旧 dracut 脚本因此实际只执行到连接）。

### 5.5 有界等待

全部等待均为 `N 次×1s` 有界循环（宿主设备 30s、nbd 节点 10s、分区 30s），并以日志说明等待对象，
不做无界 `sleep 3` 盲等；单次引导最长新增 ~70s，且只在设备不到位时发生。

### 5.6 root 挂载（STEP 5）交给各体系既有流程

不改写/注入 `root=`：GRUB（镜像内）已把 `root=UUID=<镜像内分区>` 写进 cmdline，nbd 设备起来后
既有 root 解析（dracut udev 规则 / initramfs-tools `local` / mkinitcpio `resolve_device`）
自然落到 `/dev/nbd0pN`。旧脚本输出 `root=block:/dev/root` 的写法废弃：该写法会覆盖
`root=UUID`，且 `/dev/root` 无人创建。

### 5.7 宿主分区搬移进真实根

root 挂好后把宿主分区 `mount --move "$VD_MNT" "$ROOT_MNT/host"`：运行期系统在 `/host` 继续
访问载体分区（firmware 侧镜像与宿主机工具交互的同一入口）。失败只提示不阻断引导。

- dracut：pre-pivot 钩子（`$NEWROOT` 有效，且早于 switch_root）；
- initramfs-tools：local-bottom 脚本（`$rootmnt` 有效）；
- mkinitcpio：run_latehook（root 已挂到 `/new_root`）。

### 5.8 关机/重启清理（三体系能力差异，如实收尾）

| 体系 | 机制 | 清理内容 |
|------|------|----------|
| dracut | `need_shutdown` 门控（仅云固件启动时由 parse 钩子输出）+ `shutdown 80` 钩子 | `umount /oldroot/host` → `qemu-nbd --disconnect` → `umount efivarfs` |
| initramfs-tools | 0.142+ 的 init 无关机重入（源码核实：init 只有 init-top/init-premount/init-bottom 三个阶段） | 不写关机脚本：`/host` 已并入真实根挂载树，qemu-nbd 进程由 systemd-shutdown 的 kill-all 终结、末段统一 umount |
| mkinitcpio | `run_cleanuphook()`（initramfs 关机重入） | `umount /new_root/host` → `qemu-nbd --disconnect` → `umount efivarfs` |

对 initramfs-tools，`qemu-nbd` 服务进程死于关机收尾、nbd 连接随之断开，不会阻止关机；
代价是宿主 NTFS 可能以“未干净卸载”状态落地（8.4）。

### 5.9 环境变量覆盖点

5.3~5.8 涉及的路径全部经 `MW_EFIVARS_DIR / MW_VD_MNT / MW_NBD_DEV / MW_ROOT_MNT` 间接化
（缺省值即生产路径），既保留真机行为不变，又让沙箱冒烟测试无需 root、无需 chroot 即可运行
（7.2）。生产环境无需设置任何变量。

## 6. 部署方法

### 6.1 安装落点（镜像内 guest 系统）

| 体系 | 本仓库文件 | 安装到 | 重建命令 |
|------|-----------|--------|----------|
| dracut（RHEL/Fedora/SUSE 等） | `distros/dracut/90mwboot/{module-setup.sh,parse-mwboot.sh,mwboot-pre-mount.sh,mwboot-move-host.sh,mwboot-shutdown.sh}`、`distros/dracut/mwboot.conf` | `/usr/lib/dracut/modules.d/90mwboot/`、`/etc/dracut.conf.d/mwboot.conf` | `dracut -f` |
| initramfs-tools（Debian/Ubuntu） | `distros/initramfs-tools/{hooks/mwboot,modules}`、`distros/initramfs-tools/scripts/{local-top,local-bottom}/mwboot` | `/etc/initramfs-tools/hooks/mwboot`、`/etc/initramfs-tools/modules`（追加内容）、`/etc/initramfs-tools/scripts/{local-top,local-bottom}/mwboot` | `update-initramfs -u` |
| mkinitcpio（Arch 等） | `distros/mkinitcpio/initcpio/{hooks,install}/mwboot`、`distros/mkinitcpio/mkinitcpio.conf`（参考） | `/usr/lib/initcpio/hooks/mwboot`、`/usr/lib/initcpio/install/mwboot`；`mkinitcpio.conf` 的 `HOOKS` 参考本仓库示例 | `mkinitcpio -P` |

### 6.2 依赖（镜像内 guest 侧）

- `qemu-utils`（提供 `qemu-nbd`，要求支持 `--fork`/`--connect`/`--disconnect`，qemu ≥ 2.12；
  实际上 v1 年代镜像（Ubuntu 22.04 等）的 qemu 6.x 满足）
- `ntfs-3g`（内核无 ntfs3 时的回退挂载路径）
- `util-linux`（`blkid`、`mount`、`mountpoint`）或 busybox 等价命令
- 构建期缺 `qemu-nbd` 时三体系均**跳过打包并提示**（`check()` 返 255 / hook 提前退出 /
  `install` 提前返回），不阻断非云固件环境的正常 initramfs 重建。

### 6.3 首次部署验证点（真机矩阵预留）

镜像内重建 initramfs 后，经云固件（`minbuild < 26010` 条目，确保走 v1）启动，依次核对：
串口/屏幕日志出现宿主分区挂载与 nbd 连接日志 → `/boot` 内 root= 解析成功 → `/host` 可见载体
分区 → 重启/关机走到各体系对应清理分支、无挂起。

## 7. 验证方法

### 7.1 静态语法门禁（每次修改必跑）

```sh
dash -n  <所有 POSIX sh 脚本>     # dracut 运行期脚本 / initramfs-tools 脚本
busybox ash -n distros/mkinitcpio/initcpio/hooks/mwboot   # mkinitcpio 钩子（ash 方言）
bash -n   <module-setup.sh / install/mwboot>              # 构建期脚本（bash）
```

### 7.2 沙箱冒烟（`Test/mwboot-smoke/run-smoke.sh`）

不真机、不起 QEMU：用仓库真实样本 `vdinfo.txt`（含 4 字节属性头与 CRLF）伪造 efivarfs 目录，
PATH 前置命令替身（mount/blkid/modprobe/qemu-nbd/ntfs-3g/sleep/mountpoint/umount），经
`MW_*` 环境变量把路径重定向到临时目录，逐体系执行挂接/搬移/清理脚本并断言替身日志：

- 断言点：efivarfs 幂等挂载、4 字节头剥离后的 `partguid=` 小写命中 blkid、`vdisk=` 反斜杠
  转斜杠后的路径出现在 qemu-nbd 参数中、`ntfs→ntfs3 失败→ntfs-3g` 回退链被执行、
  `vhd→vpc` 格式映射、nbd 设备与分区有界等待命中、`mount --move` 目标为 `<root>/host`、
  关机脚本执行 `--disconnect` 与卸载。
- `parse-mwboot.sh` 单独断言：有变量时 stdout 恰好输出 `need_shutdown`，无变量时零输出。

### 7.3 后续真机测试

接入矩阵见 6.3；在云固件 QEMU 环境（`run_qemu.sh`）先跑通后再上物理机。

## 8. 已知限制与风险

1. **路径含空格不支持**：解析按 IFS 空白切词，镜像路径含空格会截断。固件侧 `vdisk=%s` 原样
   输出、无转义约定，v1 章程默认路径不含空格；如需支持，须固件与 OS 端同时改契约解析。
2. **`ver` 宽容处理**：只记录不强制等于 1。契约未来升版若改载荷结构，需在发版时收紧（拒绝
   或分派解析）。
3. **`vdtype` 与文件实际格式可能不符**：真机样本 `vdinfo.txt` 即 `vdtype=raw` + `.vhdx` 文件
   （旧固件口径）。已用 `--format=auto` 复测回退兜底；若 auto 探测也失败，引导将停在各体系
   救援提示。
4. **宿主分区 rw 挂载**：引导期与运行期（`/host`）宿主分区保持可写，理论上与固件侧写路径
   存在并发窗口；v1 章程沿用历史行为（rw + force），未变更。NTFS 经 ntfs-3g 或 ntfs3 均无
   日志，异常掉电会留脏（需修复时用 `ntfsfix`）。
5. **initramfs-tools 关机无重入**：本体系不提供 nbd 断开时机，依赖 systemd-shutdown 杀死
   `qemu-nbd` 服务进程；与 dracut/mkinitcpio 的“先断 nbd 再卸载”顺序不等价，属体系能力边界。
6. **`max_part=16` 上限**：镜像分区数 ≤ 16（大于此数的 GPT 布局未被 v1 环境实测过）。
7. **单镜像契约**：v1 不支持 attach 附加盘；多镜像切换靠固件菜单，不在本仓库范围。
8. **qemu-nbd 版本**：要求支持 `--fork/--connect/--disconnect`（qemu ≥ 2.12，2018 年发布，
   覆盖 v1 年代全部发行版）。

## A. 文档日志

| 版本 | 日期 | 变更 |
|------|------|------|
| v1.0 | 2026-12-15 | 首版：v1 契约解析与三体系（dracut/initramfs-tools/mkinitcpio）qemu-nbd 用户空间方案定稿，伴随脚本与沙箱冒烟落地 |