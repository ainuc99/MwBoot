#!/bin/sh
# pre-pivot 钩子：把 initramfs 内挂载的宿主分区搬进真实根 /host（DESIGN.md §5.7）。
ROOT_MNT="${MW_ROOT_MNT:-${NEWROOT:-/sysroot}}"
EFIVARS_DIR="${MW_EFIVARS_DIR:-/sys/firmware/efi/efivars}"
VD_MNT="${MW_VD_MNT:-/run/initramfs/vds}"
MW_VDINFO_VAR="$EFIVARS_DIR/MwVDInfo-d5b8d8f4-3ff0-4b43-81d5-4af802412a84"

[ -e "$MW_VDINFO_VAR" ] || exit 0
[ -d "$ROOT_MNT" ] || { echo "mwboot: no root at $ROOT_MNT, skip host move"; exit 0; }

mkdir -p "$ROOT_MNT/host"
if mount --move "$VD_MNT" "$ROOT_MNT/host" 2>/dev/null; then
    echo "mwboot: host moved to $ROOT_MNT/host"
else
    echo "mwboot: host move failed (stays at $VD_MNT)"
fi
exit 0