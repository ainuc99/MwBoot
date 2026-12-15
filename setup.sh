#!/bin/sh
# mwboot setup.sh：云固件 v1 契约 OS 端支持的一次性无人值守安装（DESIGN.md §6）。
# 自动判断 initramfs 体系（mkinitcpio / initramfs-tools / dracut），安装对应脚本、
# 按需安装依赖包（qemu-nbd / ntfs-3g）并重建 initramfs；全程无需用户干预。
#
# 用法：
#     ./setup.sh             # 按检测结果安装并重建 initramfs（需要 root）
#     ./setup.sh --dry-run   # 只打印将执行的步骤，不落盘、不装包
#     ./setup.sh --help
# 环境变量：
#     MW_INITRAMFS_SYSTEM    # 强制指定体系：mkinitcpio | initramfs-tools | dracut（测试用）

set -u

SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DRYRUN=0

for arg in "$@"; do
    case "$arg" in
        --dry-run|-n) DRYRUN=1 ;;
        --help|-h)
            sed -n '2,16p' "$0"
            exit 0
            ;;
        *)
            echo "mwboot: 未知参数 $arg（仅支持 --dry-run/-n、--help/-h）" >&2
            exit 1
            ;;
    esac
done

if [ "$DRYRUN" -ne 1 ] && [ "$(id -u)" -ne 0 ]; then
    echo "mwboot: setup 需要 root 权限（安装 initramfs 钩子、软件包并重建 initramfs）" >&2
    exit 1
fi

run() { # run <描述> <命令...>；dry-run 时只打印
    _desc=$1; shift
    if [ "$DRYRUN" -eq 1 ]; then
        echo "DRYRUN: $_desc => $*"
        return 0
    fi
    echo "mwboot: $_desc"
    "$@" || { echo "mwboot: 失败：$*" >&2; exit 1; }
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
        echo "mwboot: 无法识别 initramfs 体系（mkinitcpio / initramfs-tools / dracut 均未安装）" >&2
        echo "mwboot: 请手动安装其一后用 MW_INITRAMFS_SYSTEM 指定重试" >&2
        exit 1
    fi
fi
echo "mwboot: 检测到 initramfs 体系 = $SYSTEM"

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
        run "安装 qemu-nbd 依赖包（$PKG_MANAGER: $PKG_QEMU）" \
            "$PKG_MANAGER" $PKG_OPTS "$PKG_QEMU"
    else
        echo "mwboot: 缺少 qemu-nbd 且无已知包管理器，请手动安装 qemu-utils/qemu-img/qemu-tools" >&2
        exit 1
    fi
    command -v qemu-nbd >/dev/null 2>&1 || { echo "mwboot: qemu-nbd 安装后仍不可用" >&2; exit 1; }
else
    echo "mwboot: qemu-nbd 已存在（$(command -v qemu-nbd)）"
fi

if ! command -v ntfs-3g >/dev/null 2>&1; then
    if [ -n "$PKG_MANAGER" ]; then
        run "安装 ntfs-3g 依赖包（$PKG_MANAGER: $PKG_NTFS3G）" \
            "$PKG_MANAGER" $PKG_OPTS "$PKG_NTFS3G"
    else
        echo "mwboot: 缺少 ntfs-3g（内核无 ntfs3 时的 NTFS 回退路径），跳过安装" >&2
    fi
else
    echo "mwboot: ntfs-3g 已存在（$(command -v ntfs-3g)）"
fi

# ---- 按体系安装脚本（幂等：重复执行覆盖同内容）----
case "$SYSTEM" in

mkinitcpio)
    run "安装 hooks/install 脚本到 /usr/lib/initcpio/{hooks,install}" \
        cp "$SELF_DIR"/distros/mkinitcpio/initcpio/hooks/mwboot /usr/lib/initcpio/hooks/mwboot
    run "安装 install 脚本并加执行位" \
        sh -c "cp \"$SELF_DIR\"/distros/mkinitcpio/initcpio/install/mwboot /usr/lib/initcpio/install/mwboot && chmod 0755 /usr/lib/initcpio/install/mwboot"
    # HOOKS 自动注入：mwvd 旧名归并；无 mwboot 时插到 shutdown 之前（保证 root 设备先挂接）
    if ! grep -q '\bmwboot\b' /etc/mkinitcpio.conf 2>/dev/null; then
        run "在 /etc/mkinitcpio.conf 的 HOOKS 中注入 mwboot" sh -c "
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
        echo "mwboot: HOOKS 已含 mwboot，跳过注入"
    fi
    run "重建 initramfs（mkinitcpio -P）" mkinitcpio -P
    if command -v lsinitcpio >/dev/null 2>&1; then
        IMG=$(ls -t /boot/initramfs-*.img 2>/dev/null | head -1)
        [ -n "$IMG" ] && lsinitcpio "$IMG" 2>/dev/null | grep -q 'qemu-nbd' \
            && echo "mwboot: 验证通过：$IMG 内含 qemu-nbd" \
            || echo "mwboot: 提示：未能自动核验 qemu-nbd 已入镜像（不影响安装）"
    fi
    ;;

initramfs-tools)
    run "安装 hook 到 /etc/initramfs-tools/hooks/mwboot" \
        cp "$SELF_DIR"/distros/initramfs-tools/hooks/mwboot /etc/initramfs-tools/hooks/mwboot
    run "安装 local-top/local-bottom 脚本" \
        sh -c "cp \"$SELF_DIR\"/distros/initramfs-tools/scripts/local-top/mwboot /etc/initramfs-tools/scripts/local-top/mwboot && \
               cp \"$SELF_DIR\"/distros/initramfs-tools/scripts/local-bottom/mwboot /etc/initramfs-tools/scripts/local-bottom/mwboot && \
               chmod 0755 /etc/initramfs-tools/hooks/mwboot /etc/initramfs-tools/scripts/local-top/mwboot /etc/initramfs-tools/scripts/local-bottom/mwboot"
    # exitrd 关机重入入口：hook 固定从 /usr/share/mwboot/shutdown 读取并拷入镜像
    run "安装 exitrd 关机脚本 /usr/share/mwboot/shutdown" \
        sh -c "mkdir -p /usr/share/mwboot && cp \"$SELF_DIR\"/distros/initramfs-tools/shutdown /usr/share/mwboot/shutdown && chmod 0755 /usr/share/mwboot/shutdown"
    # modules 追加（幂等）
    if ! grep -q '^nbd max_part=16$' /etc/initramfs-tools/modules 2>/dev/null; then
        run "追加 nbd 等模块到 /etc/initramfs-tools/modules" \
            sh -c "cat \"$SELF_DIR\"/distros/initramfs-tools/modules >> /etc/initramfs-tools/modules"
    else
        echo "mwboot: /etc/initramfs-tools/modules 已含 nbd 条目，跳过追加"
    fi
    run "重建 initramfs（update-initramfs -u）" update-initramfs -u
    if command -v lsinitramfs >/dev/null 2>&1 && [ -e "/boot/initrd.img-$(uname -r)" ]; then
        lsinitramfs "/boot/initrd.img-$(uname -r)" 2>/dev/null | grep -q 'qemu-nbd' \
            && echo "mwboot: 验证通过：initramfs 内含 qemu-nbd" \
            || echo "mwboot: 提示：未能自动核验 qemu-nbd 已入镜像（不影响安装）"
    fi
    ;;

dracut)
    run "安装模块目录到 /usr/lib/dracut/modules.d/90mwboot" \
        sh -c "rm -rf /usr/lib/dracut/modules.d/90mwboot && cp -a \"$SELF_DIR\"/distros/dracut/90mwboot /usr/lib/dracut/modules.d/90mwboot"
    run "安装 dracut 配置到 /etc/dracut.conf.d/mwboot.conf" \
        cp "$SELF_DIR"/distros/dracut/mwboot.conf /etc/dracut.conf.d/mwboot.conf
    run "重建 initramfs（dracut -f）" dracut -f
    if dracut --list-modules 2>/dev/null | grep -q 'mwboot'; then
        echo "mwboot: 验证通过：dracut 模块列表含 mwboot"
    else
        echo "mwboot: 提示：未能自动核验 dracut 模块已启用（不影响安装）"
    fi
    ;;

*)
    echo "mwboot: 未知体系 $SYSTEM（mkinitcpio | initramfs-tools | dracut）" >&2
    exit 1
    ;;
esac

echo "mwboot: setup 完成（体系=$SYSTEM，DRYRUN=$DRYRUN）"
echo "mwboot: 提示：经云固件 v1 条目（minbuild < 26010）启动即生效；校验命令见 DESIGN.md §7"
exit 0