#!/bin/sh
# cmdline 钩子：仅当云固件 v1 契约变量存在时向 dracut 请求关机清理阶段（need_shutdown）。
# 无变量（非云固件启动）时零输出、零副作用——普通本机引导不受影响（DESIGN.md §5.8）。
EFIVARS_DIR="${MW_EFIVARS_DIR:-/sys/firmware/efi/efivars}"
MW_VDINFO_VAR="$EFIVARS_DIR/MwVDInfo-d5b8d8f4-3ff0-4b43-81d5-4af802412a84"

if ! mountpoint -q "$EFIVARS_DIR" 2>/dev/null; then
    mount -t efivarfs none "$EFIVARS_DIR" 2>/dev/null || exit 0
fi

[ -e "$MW_VDINFO_VAR" ] && echo "need_shutdown"
exit 0