#!/bin/sh
# pre-mount 钩子：解析云固件 v1 契约（MwVDInfo EFI 变量），挂载宿主分区并用 qemu-nbd
# 把镜像虚拟为块设备；root 挂载交给 dracut 既有 mount 阶段（DESIGN.md 第 3/4 章）。
# 契约写端：MultiwarePkg/Library/MwBootLib/VDInfo.c 的 MwSetEfiVarVdInfo()。

# 环境路径（缺省 = 生产路径；沙箱/调试用 MW_* 覆盖，DESIGN.md §5.9）
EFIVARS_DIR="${MW_EFIVARS_DIR:-/sys/firmware/efi/efivars}"
VD_MNT="${MW_VD_MNT:-/run/initramfs/vds}"
NBD_DEV="${MW_NBD_DEV:-/dev/nbd0}"
ALIAS_DIR="${MW_ALIAS_DIR:-/sbin}"
STATE_DIR="${MW_STATE_DIR:-/run}"
MW_VDINFO_VAR="$EFIVARS_DIR/MwVDInfo-d5b8d8f4-3ff0-4b43-81d5-4af802412a84"

# STEP 0 探测（DESIGN.md §5.1）：非云固件启动静默退出
if ! mountpoint -q "$EFIVARS_DIR" 2>/dev/null; then
    mount -t efivarfs none "$EFIVARS_DIR" 2>/dev/null || {
        echo "mwboot: efivarfs unavailable, not a Multiware v1 boot"; exit 0; }
fi
[ -e "$MW_VDINFO_VAR" ] || {
    echo "mwboot: no MwVDInfo variable, not a Multiware v1 boot"; exit 0; }

# STEP 1 剥 4 字节属性头并解析字段（DESIGN.md §5.2）
MW_VDINFO_TEXT=$(dd if="$MW_VDINFO_VAR" bs=4 skip=1 2>/dev/null | tr -d '\000\r' || true)
[ -n "$MW_VDINFO_TEXT" ] || { echo "mwboot: empty MwVDInfo payload"; exit 0; }

MW_VER=""; MW_PARTGUID=""; MW_FSTYPE=""; MW_VDISK=""; MW_VDTYPE=""
for _kv in $MW_VDINFO_TEXT; do
    case "$_kv" in
        ver=*)      MW_VER=${_kv#ver=} ;;
        partguid=*) MW_PARTGUID=$(printf '%s' "${_kv#partguid=}" | tr 'A-Z' 'a-z') ;;
        vdisk=*)    MW_VDISK=$(printf '%s' "${_kv#vdisk=}" | tr '\\' '/') ;;
        vdtype=*)   MW_VDTYPE=${_kv#vdtype=} ;;
        fstype=*)   MW_FSTYPE=${_kv#fstype=} ;;
    esac
done
[ -n "$MW_VDISK" ] || { echo "mwboot: no vdisk in MwVDInfo payload"; exit 0; }
echo "mwboot: ver=${MW_VER:-?} partguid=$MW_PARTGUID vdisk=$MW_VDISK vdtype=${MW_VDTYPE:-?}"

# STEP 2 定位宿主设备（有界等待 udev 扫盘）
HOSTDEV=""
i=0
while [ $i -lt 30 ] && [ -z "$HOSTDEV" ]; do
    HOSTDEV=$(blkid -t "PARTUUID=$MW_PARTGUID" -o device 2>/dev/null || true)
    if [ -z "$HOSTDEV" ]; then
        sleep 1; i=$((i+1))
    fi
done
[ -n "$HOSTDEV" ] || {
    echo "mwboot: host partition PARTUUID=$MW_PARTGUID not found"; exit 0; }
echo "mwboot: host device $HOSTDEV"

# STEP 3 探测宿主分区类型并挂载（DESIGN.md §5.3：ntfs→ntfs3 内核→ntfs-3g 回退链）
HOST_FSTYPE=$(blkid -s TYPE -o value "$HOSTDEV" 2>/dev/null || true)
[ -n "$HOST_FSTYPE" ] || HOST_FSTYPE=${MW_FSTYPE}
mkdir -p "$VD_MNT"
case "${HOST_FSTYPE}" in
    ntfs|ntfs3)
        modprobe ntfs3 2>/dev/null || true
        if ! mount -t ntfs3 -o rw "$HOSTDEV" "$VD_MNT" 2>/dev/null; then
            # ntfs-3g 以 @argv[0] 调用：systemd 关机豁免（DESIGN.md §5.8）
            echo "mwboot: ntfs3 mount failed, fall back to ntfs-3g"
            modprobe fuse 2>/dev/null || true
            ln -sfn "$(command -v ntfs-3g)" "$ALIAS_DIR/@ntfs-3g" 2>/dev/null || true
            @ntfs-3g -o rw,force "$HOSTDEV" "$VD_MNT" || {
                echo "mwboot: ntfs-3g mount failed"; exit 0; }
        fi
        ;;
    *)
        mount -o rw "$HOSTDEV" "$VD_MNT" || {
            echo "mwboot: mount host partition ($HOST_FSTYPE) failed"; exit 0; }
        ;;
esac
echo "mwboot: host mounted at $VD_MNT (${HOST_FSTYPE})"

# 生成 systemd host.mount 单元（供 pre-pivot 阶段搬进真实根的 /run/systemd/system，
# 让 systemd 有序关机时按单元卸载宿主分区；DESIGN.md §5.8）
{
    echo "[Unit]"
    echo "Description=Multiware host partition ($HOSTDEV)"
    echo "Conflicts=umount.target"
    echo
    echo "[Mount]"
    echo "What=$HOSTDEV"
    echo "Where=/host"
} > "$STATE_DIR"/mwboot-host.mount

# STEP 4 nbd 挂接（DESIGN.md §5.4）
QFMT="$MW_VDTYPE"
case "$QFMT" in
    vhd) QFMT=vpc ;;
    raw|vpc|vhdx) ;;
    *) echo "mwboot: unknown vdtype '$MW_VDTYPE', try raw"; QFMT=raw ;;
esac

modprobe nbd max_part=16 2>/dev/null || true
i=0
while [ $i -lt 10 ] && [ ! -e "$NBD_DEV" ]; do
    sleep 1; i=$((i+1))
done
[ -e "$NBD_DEV" ] || { echo "mwboot: $NBD_DEV unavailable after modprobe nbd"; exit 0; }

# qemu-nbd 以 @argv[0] 裸名调用（软链 @qemu-nbd）：systemd 关机 SIGTERM/SIGKILL 波豁免
#（root 且 argv[0] 以 @ 开头的进程不杀，root 存储守护进程官方约定，DESIGN.md §5.8），
# 否则 nbd 服务会在 umount 前被杀、根文件系统收尾写丢失。配合 ntfs-3g 的 @ntfs-3g 一并豁免。
ln -sfn "$(command -v qemu-nbd)" "$ALIAS_DIR/@qemu-nbd" 2>/dev/null || true

if ! @qemu-nbd --fork --connect="$NBD_DEV" --format="$QFMT" "$VD_MNT$MW_VDISK"; then
    if [ "$QFMT" != "auto" ]; then
        echo "mwboot: connect with --format=$QFMT failed, retry auto"
        @qemu-nbd --fork --connect="$NBD_DEV" --format=auto "$VD_MNT$MW_VDISK" || {
            echo "mwboot: qemu-nbd auto connect failed"; exit 0; }
    else
        echo "mwboot: qemu-nbd connect failed for $VD_MNT$MW_VDISK"; exit 0
    fi
fi
echo "mwboot: nbd attached $NBD_DEV <= $VD_MNT$MW_VDISK ($QFMT)"

# 等分区可见（30 次×1s 有界；superfloppy 无分区表时不阻断）
i=0
while [ $i -lt 30 ]; do
    [ -e "${NBD_DEV}p1" ] && break
    sleep 1; i=$((i+1))
done
exit 0