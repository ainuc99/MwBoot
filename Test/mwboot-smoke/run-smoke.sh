#!/bin/sh
# 沙箱冒烟：不起 QEMU、不真机，用命令替身 + 伪造 efivarfs 验证三体系脚本的
# 挂接/搬移/清理链路（DESIGN.md §7.2）。
# 用法（任意 POSIX sh，dash/bash 均可）：
#     Test/mwboot-smoke/run-smoke.sh
# 依赖：dash（语法门禁 + sh -e 执行）、busybox（ash -n）、bash（构建期脚本语法）。
# 提示与错误回显使用英文（运行终端可能不支持中文）；注释保留中文。

set -u

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
WORK=$(mktemp -d) || exit 1
# MW_KEEP_WORK=1 时保留现场（冒烟日志在 $WORK/logs），便于排查断言
if [ "${MW_KEEP_WORK:-0}" != "1" ]; then
    trap 'rm -rf "$WORK"' EXIT INT TERM
fi

PASS=0
FAIL=0
SYNTAX_FAIL=0

ok()  { echo "  ok   - $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL - $1"; FAIL=$((FAIL+1)); }
chk() {
    # chk <case name> <log file> <grep -F pattern>
    if grep -qF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1 (log missing: $3)"; fi
}
chk_not() {
    if grep -qF -- "$3" "$2" 2>/dev/null; then bad "$1 (must not appear: $3)"; else ok "$1 (absent: $3)"; fi
}

echo "== 1. Syntax gate =="
for f in \
    distros/dracut/90mwboot/parse-mwboot.sh \
    distros/dracut/90mwboot/mwboot-pre-mount.sh \
    distros/dracut/90mwboot/mwboot-move-host.sh \
    distros/dracut/90mwboot/mwboot-shutdown.sh \
    distros/initramfs-tools/hooks/mwboot \
    distros/initramfs-tools/scripts/local-top/mwboot \
    distros/initramfs-tools/scripts/local-bottom/mwboot \
    distros/initramfs-tools/shutdown \
    setup.sh \
; do
    if dash -n "$REPO_ROOT/$f" 2>"$WORK/syn.err"; then
        ok "dash -n $f"
    else
        bad "dash -n $f: $(cat "$WORK/syn.err")"; SYNTAX_FAIL=1
    fi
done
if busybox ash -n "$REPO_ROOT/distros/mkinitcpio/initcpio/hooks/mwboot" 2>"$WORK/syn.err"; then
    ok "busybox ash -n distros/mkinitcpio/initcpio/hooks/mwboot"
else
    bad "ash -n failed: $(cat "$WORK/syn.err")"; SYNTAX_FAIL=1
fi
for f in \
    distros/dracut/90mwboot/module-setup.sh \
    distros/mkinitcpio/initcpio/install/mwboot \
    distros/mkinitcpio/mkinitcpio.conf \
; do
    if bash -n "$REPO_ROOT/$f" 2>"$WORK/syn.err"; then
        ok "bash -n $f"
    else
        bad "bash -n $f: $(cat "$WORK/syn.err")"; SYNTAX_FAIL=1
    fi
done

echo "== 2. Smoke environment =="
mkdir -p "$WORK/bin" "$WORK/efivars" "$WORK/efivars2" "$WORK/efivars-empty" \
         "$WORK/vds" "$WORK/newroot" "$WORK/logs" "$WORK/state"

# ---- 命令替身（全部记录到 SMOKE_LOG）----
cat > "$WORK/bin/mount" <<'TEOF'
#!/bin/sh
echo "MOUNT[$*]" >> "$SMOKE_LOG"
case " $* " in
    *" -t efivarfs "*) echo "EFIVARS_MOUNT" >> "$SMOKE_LOG"; exit 0 ;;
esac
if [ "${1-}" = "--move" ]; then
    echo "MOVE ${2-} ${3-}" >> "$SMOKE_LOG"; exit 0
fi
if [ "${1-}" = "-t" ] && [ "${2-}" = "ntfs3" ]; then
    echo "NTFS3_TRY" >> "$SMOKE_LOG"
    exit 1                     # 模拟内核无 ntfs3 → 触发 ntfs-3g 回退
fi
exit 0
TEOF

cat > "$WORK/bin/blkid" <<'TEOF'
#!/bin/sh
echo "BLKID[$*]" >> "$SMOKE_LOG"
case "${1-}" in
    -t) echo "/dev/sda2" ;;    # PARTUUID=X -o device
    -s) echo "${SMOKE_HOST_TYPE}" ;;
esac
exit 0
TEOF

cat > "$WORK/bin/ntfs-3g" <<'TEOF'
#!/bin/sh
echo "NTFS3G[$*]" >> "$SMOKE_LOG"
echo "NTFS3G_ARGV0[$0]" >> "$SMOKE_LOG"
exit 0
TEOF

cat > "$WORK/bin/modprobe" <<'TEOF'
#!/bin/sh
echo "MODPROBE[$*]" >> "$SMOKE_LOG"
if [ "${1-}" = "nbd" ]; then
    touch "$SMOKE_NBD_DEV" 2>/dev/null || true   # 模拟驱动创建设备节点
fi
exit 0
TEOF

cat > "$WORK/bin/qemu-nbd" <<'TEOF'
#!/bin/sh
echo "QEMUNBD[$*]" >> "$SMOKE_LOG"
echo "QEMUNBD_ARGV0[$0]" >> "$SMOKE_LOG"
case " $* " in
    *" --connect="*)
        touch "$SMOKE_NBD_DEV" 2>/dev/null || true    # 模拟连接成功后
        touch "${SMOKE_NBD_DEV}p1" 2>/dev/null || true # 分区可见
        ;;
esac
exit 0
TEOF

cat > "$WORK/bin/sleep" <<'TEOF'
#!/bin/sh
exit 0
TEOF

cat > "$WORK/bin/mountpoint" <<'TEOF'
#!/bin/sh
exit 1
TEOF

cat > "$WORK/bin/umount" <<'TEOF'
#!/bin/sh
echo "UMOUNT[$*]" >> "$SMOKE_LOG"
exit 0
TEOF

chmod +x "$WORK"/bin/*

# ---- 夹具 ----
# 夹具 1：仓库真实样本 vdinfo.txt（含 4 字节属性头 + CRLF；ntfs + vdtype=raw + .vhdx 文件）
cp "$REPO_ROOT/vdinfo.txt" \
    "$WORK/efivars/MwVDInfo-d5b8d8f4-3ff0-4b43-81d5-4af802412a84"
# 夹具 2：合成样本（仅 LF；exfat + vdtype=vhd → 断言 vpc 映射与通用挂载链）
printf '\007\000\000\000ver=1\npartguid=11111111-2222-3333-4444-555555555555 fstype=exfat vdisk=\\A\\win.vhd vdtype=vhd' \
    > "$WORK/efivars2/MwVDInfo-d5b8d8f4-3ff0-4b43-81d5-4af802412a84"

# ---- 执行器：统一环境注入 ----
run_in() {
    # run_in <fixture dir> <host fstype> <log name> <command...>
    _fix=$1; _fstype=$2; _log="$WORK/logs/$3"; shift 3
    env MW_EFIVARS_DIR="$_fix" \
        MW_VD_MNT="$WORK/vds" \
        MW_NBD_DEV="$WORK/nbd0" \
        MW_ROOT_MNT="$WORK/newroot" \
        MW_ALIAS_DIR="$WORK/bin" \
        MW_STATE_DIR="$WORK/state" \
        rootmnt="$WORK/newroot" \
        NEWROOT="$WORK/newroot" \
        PATH="$WORK/bin:$PATH" \
        SMOKE_LOG="$_log" \
        SMOKE_NBD_DEV="$WORK/nbd0" \
        SMOKE_HOST_TYPE="$_fstype" \
        "$@"
}

# ---- host.mount 单元内容断言 ----
assert_host_unit() {
    # assert_host_unit <case name> <unit file path>
    _name=$1; _file=$2
    if [ -e "$_file" ] && [ "$(sed -n 's/^What=//p' "$_file" 2>/dev/null | head -1)" = "/dev/sda2" ] \
       && grep -qs '^Where=/host$' "$_file" \
       && grep -qs '^Conflicts=umount.target$' "$_file"; then
        ok "$_name ($_file)"
    else
        bad "$_name ($_file missing or content mismatch: $(cat "$_file" 2>/dev/null | tr '\n' ' '))"
    fi
}

# ---- 挂接阶段通用断言 ----
attach_assert() {
    # attach_assert <log> <expected format> <expected image path> <expected lowercase partguid>
    _log=$1; _fmt=$2; _path=$3; _guid=$4
    chk "contract variable probe (efivarfs mount)" "$_log" "EFIVARS_MOUNT"
    chk "4-byte attribute header stripped, lowercase partguid hits blkid" "$_log" "PARTUUID=$_guid"
    chk "host device probe (blkid TYPE)" "$_log" "BLKID[-s TYPE -o value /dev/sda2]"
    chk "nbd module load (max_part=16)" "$_log" "MODPROBE[nbd max_part=16]"
    chk "qemu-nbd attach (--connect)" "$_log" "--connect=$WORK/nbd0"
    chk "qemu-nbd format mapping (--format=$_fmt)" "$_log" "--format=$_fmt"
    chk "image path (backslashes converted)" "$_log" "$_path"
    chk "qemu-nbd invoked via @ alias (systemd shutdown exemption; argv0 strace-proven)" "$_log" "@qemu-nbd]"
}
# NTFS 回退链断言
ntfs_assert() {
    _log=$1
    chk "ntfs3 kernel mount attempt" "$_log" "NTFS3_TRY"
    chk "ntfs-3g fallback mount" "$_log" "NTFS3G[-o rw,force /dev/sda2 $WORK/vds]"
    chk "ntfs-3g invoked via @ alias (systemd shutdown exemption)" "$_log" "@ntfs-3g]"
}
# 通用挂载链断言（exfat 等）
generic_mount_assert() {
    _log=$1
    chk "host partition plain mount (generic mount)" "$_log" "MOUNT[-o rw /dev/sda2 $WORK/vds]"
    chk_not "no ntfs3 attempt chain" "$_log" "NTFS3_TRY"
}

echo "== 3. dracut 90mwboot =="
run_in "$WORK/efivars" ntfs dracut-ntfs-att.log \
    sh "$REPO_ROOT/distros/dracut/90mwboot/mwboot-pre-mount.sh"
attach_assert "$WORK/logs/dracut-ntfs-att.log" raw \
    "$WORK/vds/Ubuntu2204/Ubuntu-22.04.2-L3.vhdx" \
    "9be5a3cb-d2a6-4f54-bfeb-c1bd3d0497c6"
ntfs_assert "$WORK/logs/dracut-ntfs-att.log"
assert_host_unit "dracut writes host.mount state file" "$WORK/state/mwboot-host.mount"

run_in "$WORK/efivars2" exfat dracut-vhd-att.log \
    sh "$REPO_ROOT/distros/dracut/90mwboot/mwboot-pre-mount.sh"
attach_assert "$WORK/logs/dracut-vhd-att.log" vpc \
    "$WORK/vds/A/win.vhd" "11111111-2222-3333-4444-555555555555"
generic_mount_assert "$WORK/logs/dracut-vhd-att.log"

run_in "$WORK/efivars" ntfs dracut-move.log \
    sh "$REPO_ROOT/distros/dracut/90mwboot/mwboot-move-host.sh"
chk "host partition moved into real root /host" "$WORK/logs/dracut-move.log" "MOVE $WORK/vds $WORK/newroot/host"
assert_host_unit "dracut installs host.mount into real-root systemd dir" \
    "$WORK/newroot/run/systemd/system/host.mount"

run_in "$WORK/efivars" ntfs dracut-shutdown.log \
    sh "$REPO_ROOT/distros/dracut/90mwboot/mwboot-shutdown.sh"
chk "shutdown disconnects nbd (--disconnect)" "$WORK/logs/dracut-shutdown.log" "QEMUNBD[--disconnect $WORK/nbd0]"
chk "shutdown unmounts /host" "$WORK/logs/dracut-shutdown.log" "UMOUNT[$WORK/newroot/host]"

echo "== 4. dracut parse hook (need_shutdown gate) =="
OUT=$(run_in "$WORK/efivars" ntfsparse parse-pos.log \
    sh "$REPO_ROOT/distros/dracut/90mwboot/parse-mwboot.sh")
if [ "$OUT" = "need_shutdown" ]; then
    ok "stdout is exactly need_shutdown when contract var exists"
else
    bad "stdout should be need_shutdown when contract var exists, got: [$OUT]"
fi
OUT=$(run_in "$WORK/efivars-empty" ntfs parse-neg.log \
    sh "$REPO_ROOT/distros/dracut/90mwboot/parse-mwboot.sh")
if [ -z "$OUT" ]; then
    ok "no output when contract var missing (normal boots unaffected)"
else
    bad "stdout should be empty when contract var missing, got: [$OUT]"
fi

echo "== 5. initramfs-tools =="
run_in "$WORK/efivars" ntfs it-ntfs-att.log \
    sh -e "$REPO_ROOT/distros/initramfs-tools/scripts/local-top/mwboot"
attach_assert "$WORK/logs/it-ntfs-att.log" raw \
    "$WORK/vds/Ubuntu2204/Ubuntu-22.04.2-L3.vhdx" \
    "9be5a3cb-d2a6-4f54-bfeb-c1bd3d0497c6"
ntfs_assert "$WORK/logs/it-ntfs-att.log"
assert_host_unit "initramfs-tools writes host.mount state file" "$WORK/state/mwboot-host.mount"

run_in "$WORK/efivars2" exfat it-vhd-att.log \
    sh -e "$REPO_ROOT/distros/initramfs-tools/scripts/local-top/mwboot"
attach_assert "$WORK/logs/it-vhd-att.log" vpc \
    "$WORK/vds/A/win.vhd" "11111111-2222-3333-4444-555555555555"
generic_mount_assert "$WORK/logs/it-vhd-att.log"

run_in "$WORK/efivars" ntfs it-move.log \
    sh -e "$REPO_ROOT/distros/initramfs-tools/scripts/local-bottom/mwboot"
chk "host partition moved into real root /host" "$WORK/logs/it-move.log" "MOVE $WORK/vds $WORK/newroot/host"
assert_host_unit "initramfs-tools installs host.mount into real-root systemd dir" \
    "$WORK/newroot/run/systemd/system/host.mount"

# exitrd/关机脚本静态检查（无 systemd 重入环境，无法动态执行）
IT_SHUTDOWN="$REPO_ROOT/distros/initramfs-tools/shutdown"
if grep -qs 'shutdown(verb=' "$IT_SHUTDOWN" && grep -qs -- '--disconnect' "$IT_SHUTDOWN" \
   && grep -qs 'poweroff -f' "$IT_SHUTDOWN" && grep -qs 'reboot  -f' "$IT_SHUTDOWN"; then
    ok "exitrd /shutdown content (nbd disconnect + final action + verb marker)"
else
    bad "exitrd /shutdown content incomplete (nbd disconnect + final action + verb marker)"
fi

echo "== 6. mkinitcpio =="
run_in "$WORK/efivars" ntfs mkd-ntfs-att.log \
    sh -c '. "$1"; run_hook' sh "$REPO_ROOT/distros/mkinitcpio/initcpio/hooks/mwboot"
attach_assert "$WORK/logs/mkd-ntfs-att.log" raw \
    "$WORK/vds/Ubuntu2204/Ubuntu-22.04.2-L3.vhdx" \
    "9be5a3cb-d2a6-4f54-bfeb-c1bd3d0497c6"
ntfs_assert "$WORK/logs/mkd-ntfs-att.log"
assert_host_unit "mkinitcpio writes host.mount state file" "$WORK/state/mwboot-host.mount"

run_in "$WORK/efivars2" exfat mkd-vhd-att.log \
    sh -c '. "$1"; run_hook' sh "$REPO_ROOT/distros/mkinitcpio/initcpio/hooks/mwboot"
attach_assert "$WORK/logs/mkd-vhd-att.log" vpc \
    "$WORK/vds/A/win.vhd" "11111111-2222-3333-4444-555555555555"
generic_mount_assert "$WORK/logs/mkd-vhd-att.log"

run_in "$WORK/efivars" ntfs mkd-late.log \
    sh -c '. "$1"; run_latehook' sh "$REPO_ROOT/distros/mkinitcpio/initcpio/hooks/mwboot"
chk "run_latehook moves /host" "$WORK/logs/mkd-late.log" "MOVE $WORK/vds $WORK/newroot/host"
assert_host_unit "mkinitcpio installs host.mount into real-root systemd dir" \
    "$WORK/newroot/run/systemd/system/host.mount"

run_in "$WORK/efivars" ntfs mkd-cleanup.log \
    sh -c '. "$1"; run_cleanuphook' sh "$REPO_ROOT/distros/mkinitcpio/initcpio/hooks/mwboot"
chk "run_cleanuphook disconnects nbd" "$WORK/logs/mkd-cleanup.log" "QEMUNBD[--disconnect $WORK/nbd0]"
chk "run_cleanuphook unmounts /host" "$WORK/logs/mkd-cleanup.log" "UMOUNT[$WORK/newroot/host]"

echo "== 7. setup.sh (dry-run, unattended installer) =="
SETUP_OUT=$(sh "$REPO_ROOT/setup.sh" --dry-run 2>&1)
case "$SETUP_OUT" in
    *mkinitcpio*|*initramfs-tools*|*dracut*) ok "setup.sh detects and selects a single system" ;;
    *) bad "setup.sh failed to detect a system (output: $SETUP_OUT)";;
esac
setup_check() {
    # setup_check <system> <expected keyword 1> <expected keyword 2>
    _sys=$1; _kw1=$2; _kw2=$3
    _out=$(MW_INITRAMFS_SYSTEM="$_sys" sh "$REPO_ROOT/setup.sh" --dry-run 2>&1)
    if printf '%s' "$_out" | grep -qF "$_kw1" && printf '%s' "$_out" | grep -qF "$_kw2"; then
        ok "setup.sh --dry-run[$_sys] (has $_kw1 / $_kw2)"
    else
        bad "setup.sh --dry-run[$_sys] missing keywords ($_kw1/$_kw2): $(printf '%s' "$_out" | tail -3)"
    fi
}
setup_check mkinitcpio "mkinitcpio -P" "/usr/lib/initcpio/hooks/mwboot"
setup_check initramfs-tools "update-initramfs -u" "/usr/share/mwboot/shutdown"
setup_check dracut "dracut -f" "modules.d/90mwboot"

echo
echo "== Result: ok=$PASS fail=$FAIL syntax_fail=$SYNTAX_FAIL =="
if [ "$FAIL" -eq 0 ] && [ "$SYNTAX_FAIL" -eq 0 ]; then
    echo "PASS"
    exit 0
fi
echo "SMOKE FAILED (see FAIL lines above; per-run logs in $WORK/logs, auto-cleaned on exit)"
exit 1