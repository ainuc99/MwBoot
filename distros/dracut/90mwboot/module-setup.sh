#!/bin/bash
# dracut 模块 90mwboot：云固件 v1 契约（MwVDInfo EFI 变量）解析与 qemu-nbd 用户空间挂接。
# 钩子时序与设计决策见仓库根 DESIGN.md 第 4/5 章：
#   cmdline    parse-mwboot.sh        仅变量存在时输出 need_shutdown（关机清理门控）
#   pre-mount  mwboot-pre-mount.sh    STEP 0~4：探测/解析/挂宿主/nbd 挂接
#   pre-pivot  mwboot-move-host.sh    STEP 6：宿主分区搬进真实根 /host
#   shutdown   mwboot-shutdown.sh     关机/重启清理

# called by dracut
check() {
    require_binaries qemu-nbd blkid || return 1
    return 255
}

# called by dracut
installkernel() {
    hostonly='' instmods nbd efivarfs ntfs3 exfat fuse ext4 vfat
    return 0
}

depends() {
    return 0
}

# called by dracut
install() {
    # qemu-nbd 与 blkid 必须；ntfs-3g/dd/tr 可选（busybox 提供 dd/tr）
    inst_multiple -o qemu-nbd ntfs-3g blkid dd tr

    inst_hook cmdline 90 "$moddir/parse-mwboot.sh"
    inst_hook pre-mount 90 "$moddir/mwboot-pre-mount.sh"
    inst_hook pre-pivot 90 "$moddir/mwboot-move-host.sh"
    inst_hook shutdown 80 "$moddir/mwboot-shutdown.sh"

    # ntfs-3g（FUSE）传统上需要 /var/lock
    inst_dir /var/lock
}