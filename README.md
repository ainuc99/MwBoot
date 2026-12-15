# MwBoot

Multiware boot support files for Linux —— **云固件 v1 通信契约的 OS 端用户空间实现**
（三种 initramfs 脚本体系）。

## 本仓库做什么

云固件（Multiware）在两层启动的**层一**（固件端）把镜像文件虚拟成磁盘引导 Linux；
层一结束后虚拟盘消失。当固件走 **v1 通信契约**（EFI 运行时变量 `MwVDInfo`，
`minbuild < 26010` 的镜像条目）时，本仓库的 initramfs 脚本在**层二**重建虚拟盘：

1. 读取并解析 `MwVDInfo`（跳过 efivarfs 的 4 字节属性头；`partguid/vdisk/vdtype/…`）；
2. 按 `partguid` 定位并挂载宿主分区（NTFS 优先内核 `ntfs3`，回退 `ntfs-3g`）；
3. `qemu-nbd` 把 VHD/VHDX/RAW 镜像挂到 `/dev/nbd0`，交给内核既有 `root=` 流程；
4. root 挂好后把宿主分区搬进 `/host`；关机时断 nbd/卸载（体系能力见 DESIGN.md §5.8）。

契约格式、可信环境、钩子时序与设计决策见 **[DESIGN.md](DESIGN.md)**（唯一权威）。

> v2 契约（ACPI `MWCF` / 0x7E00 Blob）的 OS 端由 `mwvd-ko` 内核模块承担（纯固件载荷
> 模式），与本仓库无关——v1 路径固件不发布 ACPI 载荷，只能走用户空间方案。

## 目录

```
distros/dracut/90mwboot/       dracut 模块（RHEL/Fedora/openSUSE…）
distros/initramfs-tools/       initramfs-tools 钩子（Debian/Ubuntu）
distros/mkinitcpio/            mkinitcpio 钩子（Arch…）
Test/mwboot-smoke/             沙箱冒烟（命令替身 + 伪造 efivarfs，免真机）
vdinfo.txt                     真机捕获的 MwVDInfo 原始样本（含 4 字节属性头）
DESIGN.md                      设计说明书（唯一权威）
```

## 安装（在镜像内 guest 系统执行一次）

### dracut

```sh
cp -a distros/dracut/90mwboot /usr/lib/dracut/modules.d/
cp distros/dracut/mwboot.conf /etc/dracut.conf.d/
dracut -f
```

### initramfs-tools

```sh
cp distros/initramfs-tools/hooks/mwboot /etc/initramfs-tools/hooks/
cat distros/initramfs-tools/modules >> /etc/initramfs-tools/modules
cp distros/initramfs-tools/scripts/local-top/mwboot \
   /etc/initramfs-tools/scripts/local-top/
cp distros/initramfs-tools/scripts/local-bottom/mwboot \
   /etc/initramfs-tools/scripts/local-bottom/
update-initramfs -u
```

### mkinitcpio

```sh
cp distros/mkinitcpio/initcpio/hooks/mwboot /usr/lib/initcpio/hooks/
cp distros/mkinitcpio/initcpio/install/mwboot /usr/lib/initcpio/install/
# /etc/mkinitcpio.conf 的 HOOKS 参考 distros/mkinitcpio/mkinitcpio.conf
# （mwboot 必须置于 fsck 之前：root 设备需先经 qemu-nbd 挂接出来）
mkinitcpio -P
```

### 依赖（guest 侧）

- `qemu-utils`（`qemu-nbd`，要求支持 `--fork/--connect/--disconnect`，qemu ≥ 2.12）；
- `ntfs-3g`（内核无 `ntfs3` 时的宿主 NTFS 回退）；
- `util-linux`（`blkid`/`mount`/`mountpoint`）或 busybox 等价命令。

构建期缺 `qemu-nbd` 时三体系**自动跳过打包**（仅提示），不影响普通 initramfs 重建。

## 验证

```sh
Test/mwboot-smoke/run-smoke.sh
```

执行语法门禁（dash / busybox ash / bash `-n`）+ 三体系挂接/搬移/清理链路沙箱冒烟
（DESIGN.md §7）。真机测试矩阵见 DESIGN.md §6.3。