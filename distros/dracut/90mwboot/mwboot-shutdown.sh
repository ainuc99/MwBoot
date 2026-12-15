#!/bin/sh
# shutdown 钩子：关机/重启回到 initramfs 时的清理（DESIGN.md §5.8）——
# 断 nbd → 卸载宿主分区 → 卸载 efivarfs。仅当 parse 钩子输出过 need_shutdown 才会执行。
ROOT_MNT="${MW_ROOT_MNT:-/oldroot}"
EFIVARS_DIR="${MW_EFIVARS_DIR:-/sys/firmware/efi/efivars}"
VD_MNT="${MW_VD_MNT:-/run/initramfs/vds}"
NBD_DEV="${MW_NBD_DEV:-/dev/nbd0}"

qemu-nbd --disconnect "$NBD_DEV" 2>/dev/null && echo "mwboot: $NBD_DEV disconnected"
umount "$ROOT_MNT/host" 2>/dev/null || umount "$VD_MNT" 2>/dev/null
umount "$EFIVARS_DIR" 2>/dev/null
exit 0