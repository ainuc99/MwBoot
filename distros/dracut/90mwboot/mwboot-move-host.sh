#!/bin/sh
# pre-pivot 钩子：把 initramfs 内挂载的宿主分区搬进真实根 /host（DESIGN.md §5.7），
# 并把 pre-mount 阶段生成的 systemd host.mount 单元放进真实根 /run/systemd/system，
# 供 systemd 有序关机按单元卸载宿主分区（DESIGN.md §5.8）。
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

# host.mount 单元搬运：/run 在 pre-pivot 前已被搬进真实根（dracut 标准时序），
# 因此状态文件可能位于两处之一，逐一探测
UNIT_SRC=""
STATE_DIR="${MW_STATE_DIR:-/run}"
for cand in "$STATE_DIR"/mwboot-host.mount "$ROOT_MNT"/run/mwboot-host.mount; do
    if [ -e "$cand" ]; then
        UNIT_SRC="$cand"
        break
    fi
done
if [ -n "$UNIT_SRC" ]; then
    mkdir -p "$ROOT_MNT"/run/systemd/system
    cp "$UNIT_SRC" "$ROOT_MNT"/run/systemd/system/host.mount && \
        echo "mwboot: host.mount unit installed for systemd"
    rm -f "$UNIT_SRC"
fi
exit 0