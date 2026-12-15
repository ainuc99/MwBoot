#!/bin/sh
# mwboot setup.sh: unattended install of the OS-side Multiware v1 contract support (DESIGN.md §6).
# Detects the initramfs system (mkinitcpio / initramfs-tools / dracut), installs the matching
# scripts, installs missing dependencies (qemu-nbd / ntfs-3g) and rebuilds the initramfs.
# No user interaction required. Comments below may be Chinese; prompts/errors stay English
# (run-time terminals may lack Chinese support).
#
# Usage:
#     ./setup.sh             # detect, install and rebuild the initramfs (requires root)
#     ./setup.sh --dry-run   # print planned actions only (no changes, no root needed)
#     ./setup.sh --help
# Environment:
#     MW_INITRAMFS_SYSTEM    # force the system: mkinitcpio | initramfs-tools | dracut (for testing)

# ---- 中文工作注释（不参与 --help 输出）----
# 体系判断用命令存在性优先，可被 MW_INITRAMFS_SYSTEM 覆盖；依赖包名随包管理器映射；
# 安装幂等（modules 判重、HOOKS 自动注入、exitrd 固定路径），重建 initramfs 后机会性自检。

set -u

SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DRYRUN=0

for arg in "$@"; do
    case "$arg" in
        --dry-run|-n) DRYRUN=1 ;;
        --help|-h)
            sed -n '2,13p' "$0"
            exit 0
            ;;
        *)
            echo "mwboot: unknown option $arg (supported: --dry-run/-n, --help/-h)" >&2
            exit 1
            ;;
    esac
done

if [ "$DRYRUN" -ne 1 ] && [ "$(id -u)" -ne 0 ]; then
    echo "mwboot: setup requires root (installs initramfs hooks/packages and rebuilds the initramfs)" >&2
    exit 1
fi

run() { # run <description> <command...>；dry-run 时只打印
    _desc=$1; shift
    if [ "$DRYRUN" -eq 1 ]; then
        echo "DRYRUN: $_desc => $*"
        return 0
    fi
    echo "mwboot: $_desc"
    "$@" || { echo "mwboot: failed: $*" >&2; exit 1; }
}

SYSTEM="${MW_INITRAMFS_SYSTEM:-}"

# ---- 体系判断：命令存在性优先（可被 MW_INITRAMFS_SYSTEM 覆盖）----
if [ -z "$SYSTEM" ]; then
    if command -v mkinitcpio >/dev/null 2>&1 && [ -e /etc/mkinitcpio.conf ]; then
        SYSTEM=mkinitcpio
    elif command -v update-initramfs >/dev/null 2>&1; then
        SYSTEM=initramfs-tools
    elif command -v dracut >/dev/null 2>&1; then
        SYSTEM=dracut
    else
        echo "mwboot: cannot detect the initramfs system (mkinitcpio / initramfs-tools / dracut not found)" >&2
        echo "mwboot: install one of them manually, or retry with MW_INITRAMFS_SYSTEM set" >&2
        exit 1
    fi
fi
echo "mwboot: detected initramfs system: $SYSTEM"

# ---- 包管理器与依赖包名映射（各体系宿主发行版）----
PKG_MANAGER=""
if command -v apt-get >/dev/null 2>&1; then
    PKG_MANAGER=apt;    PKG_OPTS="install -y"; PKG_QEMU="qemu-utils"
elif command -v dnf >/dev/null 2>&1; then
    PKG_MANAGER=dnf;    PKG_OPTS="install -y"; PKG_QEMU="qemu-img"
elif command -v yum >/dev/null 2>&1; then
    PKG_MANAGER=yum;    PKG_OPTS="install -y"; PKG_QEMU="qemu-img"
elif command -v pacman >/dev/null 2>&1; then
    PKG_MANAGER=pacman; PKG_OPTS="-S --noconfirm --needed"; PKG_QEMU="qemu-img"
elif command -v zypper >/dev/null 2>&1; then
    PKG_MANAGER=zypper; PKG_OPTS="--non-interactive install"; PKG_QEMU="qemu-tools"
fi
PKG_NTFS3G="ntfs-3g"

# ---- 依赖检查与安装（缺 qemu-nbd / ntfs-3g 才装，全程无交互）----
if ! command -v qemu-nbd >/dev/null 2>&1; then
    if [ -n "$PKG_MANAGER" ]; then
        run "installing qemu-nbd package ($PKG_MANAGER: $PKG_QEMU)" \
            "$PKG_MANAGER" $PKG_OPTS "$PKG_QEMU"
    else
        echo "mwboot: qemu-nbd missing and no known package manager; install qemu-utils/qemu-img/qemu-tools manually" >&2
        exit 1
    fi
    command -v qemu-nbd >/dev/null 2>&1 || { echo "mwboot: qemu-nbd still unavailable after installation" >&2; exit 1; }
else
    echo "mwboot: qemu-nbd already present ($(command -v qemu-nbd))"
fi

if ! command -v ntfs-3g >/dev/null 2>&1; then
    if [ -n "$PKG_MANAGER" ]; then
        run "installing ntfs-3g package ($PKG_MANAGER: $PKG_NTFS3G)" \
            "$PKG_MANAGER" $PKG_OPTS "$PKG_NTFS3G"
    else
        echo "mwboot: ntfs-3g missing (NTFS fallback without kernel ntfs3), skipping package install" >&2
    fi
else
    echo "mwboot: ntfs-3g already present ($(command -v ntfs-3g))"
fi

# ---- 按体系安装脚本（幂等：重复执行覆盖同内容）----
case "$SYSTEM" in

mkinitcpio)
    run "installing hook script to /usr/lib/initcpio/hooks/mwboot" \
        cp "$SELF_DIR"/distros/mkinitcpio/initcpio/hooks/mwboot /usr/lib/initcpio/hooks/mwboot
    run "installing install script with exec bit" \
        sh -c "cp \"$SELF_DIR\"/distros/mkinitcpio/initcpio/install/mwboot /usr/lib/initcpio/install/mwboot && chmod 0755 /usr/lib/initcpio/install/mwboot"
    # HOOKS 自动注入：mwvd 旧名归并；无 mwboot 时插到 shutdown 之前（保证 root 设备先挂接）
    if ! grep -q '\bmwboot\b' /etc/mkinitcpio.conf 2>/dev/null; then
        run "injecting mwboot into HOOKS in /etc/mkinitcpio.conf" sh -c "
            awk '
            /^HOOKS=\\(/ {
                gsub(/mwvd/, \"mwboot\")
                if (\$0 !~ /mwboot/) {
                    if (\$0 ~ /shutdown/) sub(/shutdown/, \"mwboot shutdown\")
                    else sub(/\\)/, \" mwboot)\")
                }
            }
            { print }' /etc/mkinitcpio.conf > /etc/mkinitcpio.conf.mwboot \
            && mv /etc/mkinitcpio.conf.mwboot /etc/mkinitcpio.conf"
    else
        echo "mwboot: HOOKS already contains mwboot, skip injection"
    fi
    run "rebuilding the initramfs (mkinitcpio -P)" mkinitcpio -P
    if command -v lsinitcpio >/dev/null 2>&1; then
        IMG=$(ls -t /boot/initramfs-*.img 2>/dev/null | head -1)
        [ -n "$IMG" ] && lsinitcpio "$IMG" 2>/dev/null | grep -q 'qemu-nbd' \
            && echo "mwboot: verified: qemu-nbd found in $IMG" \
            || echo "mwboot: note: could not verify qemu-nbd in the image (not fatal)"
    fi
    ;;

initramfs-tools)
    run "installing hook to /etc/initramfs-tools/hooks/mwboot" \
        cp "$SELF_DIR"/distros/initramfs-tools/hooks/mwboot /etc/initramfs-tools/hooks/mwboot
    run "installing local-top/local-bottom scripts" \
        sh -c "cp \"$SELF_DIR\"/distros/initramfs-tools/scripts/local-top/mwboot /etc/initramfs-tools/scripts/local-top/mwboot && \
               cp \"$SELF_DIR\"/distros/initramfs-tools/scripts/local-bottom/mwboot /etc/initramfs-tools/scripts/local-bottom/mwboot && \
               chmod 0755 /etc/initramfs-tools/hooks/mwboot /etc/initramfs-tools/scripts/local-top/mwboot /etc/initramfs-tools/scripts/local-bottom/mwboot"
    # exitrd 关机重入入口：hook 固定从 /usr/share/mwboot/shutdown 读取并拷入镜像
    run "installing exitrd shutdown script /usr/share/mwboot/shutdown" \
        sh -c "mkdir -p /usr/share/mwboot && cp \"$SELF_DIR\"/distros/initramfs-tools/shutdown /usr/share/mwboot/shutdown && chmod 0755 /usr/share/mwboot/shutdown"
    # modules 追加（幂等）
    if ! grep -q '^nbd max_part=16$' /etc/initramfs-tools/modules 2>/dev/null; then
        run "appending nbd and related modules to /etc/initramfs-tools/modules" \
            sh -c "cat \"$SELF_DIR\"/distros/initramfs-tools/modules >> /etc/initramfs-tools/modules"
    else
        echo "mwboot: modules already contains nbd entry, skip append"
    fi
    run "rebuilding the initramfs (update-initramfs -u)" update-initramfs -u
    if command -v lsinitramfs >/dev/null 2>&1 && [ -e "/boot/initrd.img-$(uname -r)" ]; then
        lsinitramfs "/boot/initrd.img-$(uname -r)" 2>/dev/null | grep -q 'qemu-nbd' \
            && echo "mwboot: verified: qemu-nbd found in the initramfs" \
            || echo "mwboot: note: could not verify qemu-nbd in the image (not fatal)"
    fi
    ;;

dracut)
    run "installing module to /usr/lib/dracut/modules.d/90mwboot" \
        sh -c "rm -rf /usr/lib/dracut/modules.d/90mwboot && cp -a \"$SELF_DIR\"/distros/dracut/90mwboot /usr/lib/dracut/modules.d/90mwboot"
    run "installing dracut config to /etc/dracut.conf.d/mwboot.conf" \
        cp "$SELF_DIR"/distros/dracut/mwboot.conf /etc/dracut.conf.d/mwboot.conf
    run "rebuilding the initramfs (dracut -f)" dracut -f
    if dracut --list-modules 2>/dev/null | grep -q 'mwboot'; then
        echo "mwboot: verified: dracut module list contains mwboot"
    else
        echo "mwboot: note: could not verify the dracut module is enabled (not fatal)"
    fi
    ;;

*)
    echo "mwboot: unknown system $SYSTEM (mkinitcpio | initramfs-tools | dracut)" >&2
    exit 1
    ;;
esac

echo "mwboot: setup done (system=$SYSTEM, DRYRUN=$DRYRUN)"
echo "mwboot: note: effective when booted via a Multiware v1 entry (minbuild < 26010); verification commands in DESIGN.md §7"
exit 0